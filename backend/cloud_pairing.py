"""Server-only Firestore pairing relay, with transactional restart recovery.

Browser content remains in IndexedDB. This small private document contains only
the active bounded wearer projection, hashed capabilities, pairing/command
receipts and the private approval issuance key. It is never a client database.
Memory v2 backups and the hands lane keep their own collections beside it.
"""
from __future__ import annotations

from copy import deepcopy
import json
import threading
import time

from pairing import (HandsError, MemoryLimits, MemoryRoutes, PairingError, PairingRelay, _capability,
                     _check_put, _clip_view, _command_id, _page_response, _page_rows, _summary, _version,
                     rfc3339_ms)


def _where(query, field, op, value):
    """Keyword filter on the real SDK (positional where() warns); positional on the test fake."""
    try:
        from google.cloud.firestore_v1.base_query import FieldFilter
    except ImportError:
        return query.where(field, op, value)
    return query.where(filter=FieldFilter(field, op, value))


class FirestoreMemoryStore:
    """Memory v2 backup and saved-answer shelf in Firestore (BUILD_PLAN section 3.4):

        <namespace>-memory/{wsHash}            {count, last, backup?, lastChange?, wipedAt?, migratedAt?, purgedAt?}
            items/{doc}                        {blob, v, updatedAt}  or  {deletedAt, updatedAt}  (tombstone)
            clips/{id}                         {id, title, text, savedAt}

    Outside the relay's 750 KB document. Doc ids are the phone's random ids, never item ids. Times are
    integer epoch ms, strictly increasing per workspace (so `since` paging never skips a write). Every cloud
    error becomes 503 connection_unavailable without its metadata. Field indexing: exempt `blob` by hand
    (VOICE_ROUTE.md section 13); `updatedAt` and `deletedAt` use the automatic single-field indexes."""

    WIPE_BATCH = 400

    def __init__(self, client, collection, transaction_runner, clock):
        self.client = client
        self.root = client.collection(collection)
        self.transaction_runner = transaction_runner
        self.clock = clock

    def _now_ms(self):
        return int(round(self.clock() * 1000))

    def _guard(self, operation):
        try:
            return operation()
        except PairingError:
            raise
        except Exception:
            raise PairingError(503, "connection_unavailable",
                               "The connection is temporarily unavailable. Try again shortly.") from None

    def _transact(self, callback):
        return self._guard(lambda: self.transaction_runner(callback)(self.client.transaction()))

    @staticmethod
    def _data(snapshot):
        return snapshot.to_dict() if snapshot.exists else None

    def _stamp(self, state):
        stamp = max(self._now_ms(), int(state.get("last", 0)) + 1)
        state["last"] = stamp
        return stamp

    def page(self, ws, after):
        def run():
            reference = self.root.document(ws)
            state = self._data(reference.get())
            if state is None:
                raise PairingError(404, "memory_backup_off", "No memory backup exists for this workspace yet.")
            now = self._now_ms()
            if now - int(state.get("purgedAt", 0)) >= MemoryLimits.PURGE_INTERVAL_MS:
                self._purge_tombstones(reference, now)
            query = _where(reference.collection("items"), "updatedAt", ">", after)
            rows = [(snap.id, snap.to_dict()) for snap in
                    query.order_by("updatedAt").limit(MemoryLimits.PAGE + 1).stream()]
            items, cursor = _page_rows(rows, after, now)
            return _page_response(state, items, cursor)
        return self._guard(run)

    def _purge_tombstones(self, reference, now):
        cutoff = now - MemoryLimits.TOMBSTONE_TTL_MS
        old = list(_where(reference.collection("items"), "deletedAt", "<", cutoff).limit(self.WIPE_BATCH).stream())
        if old:
            batch = self.client.batch()
            for snap in old:
                batch.delete(snap.reference)
            batch.commit()
        reference.set({"purgedAt": now}, merge=True)

    def put(self, ws, doc, blob, version, if_version):
        reference = self.root.document(ws)
        item = reference.collection("items").document(doc)

        def commit(transaction):
            state = self._data(reference.get(transaction=transaction)) or {"count": 0, "last": 0}
            existing = self._data(item.get(transaction=transaction))
            _check_put(existing, version, if_version, int(state.get("count", 0)))
            stamp = self._stamp(state)
            transaction.set(item, {"blob": blob, "v": version, "updatedAt": stamp})
            if existing is None:
                state["count"] = int(state.get("count", 0)) + 1
            state["backup"] = True
            state["lastChange"] = stamp
            transaction.set(reference, state)
            return {"doc": doc, "v": version, "updatedAt": rfc3339_ms(stamp)}
        return self._transact(commit)

    def delete(self, ws, doc):
        reference = self.root.document(ws)
        item = reference.collection("items").document(doc)

        def commit(transaction):
            state = self._data(reference.get(transaction=transaction))
            existing = self._data(item.get(transaction=transaction))
            if state is None or existing is None:
                return {"doc": doc, "deletedAt": rfc3339_ms(self._now_ms())}
            if "deletedAt" in existing:
                return {"doc": doc, "deletedAt": rfc3339_ms(existing["deletedAt"])}
            stamp = self._stamp(state)
            transaction.set(item, {"deletedAt": stamp, "updatedAt": stamp})
            state["count"] = max(0, int(state.get("count", 0)) - 1)
            state["lastChange"] = stamp
            transaction.set(reference, state)
            return {"doc": doc, "deletedAt": rfc3339_ms(stamp)}
        return self._transact(commit)

    def _sweep(self, reference, names=("items", "clips")):
        for name in names:
            while True:
                snaps = list(reference.collection(name).limit(self.WIPE_BATCH).stream())
                if not snaps:
                    break
                batch = self.client.batch()
                for snap in snaps:
                    batch.delete(snap.reference)
                batch.commit()

    def wipe(self, ws):
        """Deletes every item, tombstone and saved answer, then writes wipedAt; a second sweep removes
        anything a racing put wrote meanwhile. More than 500 docs cannot be one transaction."""
        reference = self.root.document(ws)

        def run():
            self._sweep(reference)

            def commit(transaction):
                state = self._data(reference.get(transaction=transaction)) or {"last": 0}
                stamp = self._stamp(state)
                state.update(count=0, clips=0, backup=False, wipedAt=stamp, lastChange=stamp)
                transaction.set(reference, state)
                return stamp
            stamp = self.transaction_runner(commit)(self.client.transaction())
            self._sweep(reference)
            return {"wipedAt": rfc3339_ms(stamp)}
        return self._guard(run)

    def clear_backup(self, ws):
        """Backup turned off on the phone: deletes every item and tombstone, keeps the saved-answer
        shelf and writes no wipedAt (that is Forget everything only)."""
        reference = self.root.document(ws)

        def run():
            if self._data(reference.get()) is None:
                return {"backup": False}
            self._sweep(reference, ("items",))

            def commit(transaction):
                state = self._data(reference.get(transaction=transaction)) or {"last": 0}
                stamp = self._stamp(state)
                state.update(count=0, backup=False, lastChange=stamp)
                transaction.set(reference, state)
            self.transaction_runner(commit)(self.client.transaction())
            self._sweep(reference, ("items",))
            return {"backup": False}
        return self._guard(run)

    def mark_migrated(self, ws):
        reference = self.root.document(ws)

        def commit(transaction):
            state = self._data(reference.get(transaction=transaction)) or {"count": 0, "last": 0}
            if not state.get("migratedAt"):
                state["migratedAt"] = self._now_ms()
                transaction.set(reference, state)
        self._transact(commit)

    def summary(self, ws, memory_moved):
        return self._guard(lambda: _summary(self._data(self.root.document(ws).get()), memory_moved))

    def clips(self, ws):
        def run():
            rows = [snap.to_dict() for snap in self.root.document(ws).collection("clips").limit(MemoryLimits.CLIPS + 10).stream()]
            rows.sort(key=lambda clip: (clip.get("savedAt") or 0, clip["id"]))
            return [_clip_view(clip) for clip in rows]
        return self._guard(run)

    def clip_save(self, ws, clip_id, title, text, saved_at=..., allow_over=False):
        reference = self.root.document(ws)
        clip_ref = reference.collection("clips").document(clip_id)

        def commit(transaction):
            state = self._data(reference.get(transaction=transaction)) or {"count": 0, "last": 0}
            existing = self._data(clip_ref.get(transaction=transaction))
            if existing:
                if (existing["title"], existing["text"]) != (title, text):
                    raise PairingError(409, "save_request_reused", "Use a new request identifier for a different note.")
                return _clip_view(existing)
            clips = int(state.get("clips", 0))
            if clips >= MemoryLimits.CLIPS and not allow_over:
                raise PairingError(409, "saved_answers_full", "Delete a saved answer before saving another one.")
            clip = {"id": clip_id, "title": title, "text": text,
                    "savedAt": self.clock() if saved_at is ... else saved_at}
            transaction.set(clip_ref, clip)
            state["clips"] = clips + 1
            transaction.set(reference, state)
            return _clip_view(clip)
        return self._transact(commit)

    def clip_delete(self, ws, clip_id):
        reference = self.root.document(ws)
        clip_ref = reference.collection("clips").document(clip_id)

        def commit(transaction):
            state = self._data(reference.get(transaction=transaction))
            existing = self._data(clip_ref.get(transaction=transaction))
            if state is None or existing is None:
                return
            transaction.delete(clip_ref)
            state["clips"] = max(0, int(state.get("clips", 0)) - 1)
            transaction.set(reference, state)
        self._transact(commit)
        return self.clips(ws)


class _HandsReadAfterWrite(AssertionError):
    """A hands transaction read a document after writing one. A programming error, refused here before Firestore
    refuses it (the SDK's ReadAfterWriteError), so it is not reported as a cloud error."""


def _snapshot_data(snapshot):
    return snapshot.to_dict() if snapshot.exists else None


class _FirestoreHandsTx:
    """One attempt of a hands transaction, with the local backend's interface (pairing._LocalHandsTx). Reads go
    through the Firestore transaction. Writes are held, one per document, until the store's callback returns, and then
    handed to the transaction as plain sets and deletes; a read after a write is refused, as Firestore does."""

    def __init__(self, backend, transaction):
        self._backend, self._transaction = backend, transaction
        self.writes = {}

    def _read(self, reference):
        if self.writes:
            raise _HandsReadAfterWrite("A hands transaction read a document after writing one.")
        return _snapshot_data(reference.get(transaction=self._transaction))

    def head(self, ws):
        return self._read(self._backend._head(ws))

    def job(self, ws, job_id):
        return self._read(self._backend._job(ws, job_id))

    def up(self, ws, seq):
        return self._read(self._backend._event(ws, "up", seq))

    def down(self, ws, seq):
        return self._read(self._backend._event(ws, "down", seq))

    def bridge(self, token_hash):
        return self._read(self._backend._bridge(token_hash))

    def pairing(self, code):
        return self._read(self._backend._pairing(code))

    def _write(self, key, reference, doc):
        self.writes[key] = (reference, None if doc is None else deepcopy(doc))

    def set_head(self, ws, doc):
        self._write(("head", ws), self._backend._head(ws), doc)

    def set_job(self, ws, doc):
        self._write(("jobs", ws, doc["jobId"]), self._backend._job(ws, doc["jobId"]), doc)

    def set_up(self, ws, doc):
        self._write(("up", ws, doc["seq"]), self._backend._event(ws, "up", doc["seq"]), doc)

    def set_down(self, ws, doc):
        self._write(("down", ws, doc["seq"]), self._backend._event(ws, "down", doc["seq"]), doc)

    def set_bridge(self, token_hash, doc):
        self._write(("bridges", token_hash), self._backend._bridge(token_hash), doc)

    def set_pairing(self, code, doc):
        self._write(("pairings", code), self._backend._pairing(code), doc)

    def delete_pairing(self, code):
        self._write(("pairings", code), self._backend._pairing(code), None)

    def hand_over(self):
        for reference, doc in self.writes.values():
            if doc is None:
                self._transaction.delete(reference)
            else:
                self._transaction.set(reference, doc)


class FirestoreHandsBackend:
    """The hands lane's documents in Firestore (cloud-bridge WIRE.md section 13), the hosted twin of
    pairing.LocalHandsBackend, beside the memory store:

        <collection>/{ws}                      head
            jobs/{jobId}                       a job (never his words as heard)
            up/{seq:010d}, down/{seq:010d}     events, named by zero-padded seq
        <collection>-bridges/{tokenHash}       paired bridges (only the token's sha256)
        <collection>-pairing/{code}            pairing codes

    The collection is the relay's namespace + "-hands", never inside pairing-v1. HandsStore holds every rule; this
    class only moves documents. Each store change is one transaction: reads first, then at most 25 writes, as plain sets
    and deletes. Firestore may run a transaction function again on contention, so every attempt starts afresh. Event
    pages read seq > after ordered by seq, and retention reads at/expiresAt, each on its automatic single-field index:
    no composite index, no new IAM. Every cloud error becomes 503 connection_unavailable without its metadata."""

    DELETE_BATCH = 400   # below Firestore's 500 writes in one commit; a sweep deletes up to 600 documents

    def __init__(self, client, collection, transaction_runner):
        self.client = client
        self.root = client.collection(collection)
        self.bridges = client.collection(collection + "-bridges")
        self.pairings = client.collection(collection + "-pairing")
        self.transaction_runner = transaction_runner

    @staticmethod
    def _guard(operation):
        try:
            return operation()
        except (PairingError, _HandsReadAfterWrite):
            raise
        except Exception as error:
            # Cloud exceptions can carry the project and request metadata: never pass them on. Only the class name is
            # kept, never the message, so the log line tells a store bug inside a transaction from an outage.
            unavailable = HandsError(503, "connection_unavailable")
            unavailable.cause = type(error).__name__
            raise unavailable from None

    def _head(self, ws):
        return self.root.document(ws)

    def _job(self, ws, job_id):
        return self.root.document(ws).collection("jobs").document(job_id)

    def _event(self, ws, name, seq):
        return self.root.document(ws).collection(name).document("%010d" % seq)

    def _bridge(self, token_hash):
        return self.bridges.document(token_hash)

    def _pairing(self, code):
        return self.pairings.document(code)

    def transact(self, callback):
        def attempt(transaction):
            tx = _FirestoreHandsTx(self, transaction)
            result = callback(tx)
            tx.hand_over()
            return result
        return self._guard(lambda: self.transaction_runner(attempt)(self.client.transaction()))

    def _get(self, reference):
        return self._guard(lambda: _snapshot_data(reference.get()))

    def _stream(self, query):
        return self._guard(lambda: [snapshot.to_dict() for snapshot in query.stream()])

    def head(self, ws):
        return self._get(self._head(ws))

    def job(self, ws, job_id):
        return self._get(self._job(ws, job_id))

    def jobs(self, ws):
        return self._stream(self.root.document(ws).collection("jobs"))

    def _page(self, ws, name, after, limit):
        events = self.root.document(ws).collection(name)
        return self._stream(_where(events, "seq", ">", after).order_by("seq").limit(limit))

    def up_page(self, ws, after, limit):
        return self._page(ws, "up", after, limit)

    def down_page(self, ws, after, limit):
        return self._page(ws, "down", after, limit)

    def events_before(self, ws, name, before_ms, limit):
        """Up or down events written before before_ms, oldest first (the sweep's candidates)."""
        events = self.root.document(ws).collection(name)
        return self._stream(_where(events, "at", "<", before_ms).order_by("at").limit(limit))

    def bridge(self, token_hash):
        return self._get(self._bridge(token_hash))

    def pairings_before(self, before_ms, limit):
        """Codes of pairing documents that expired before before_ms."""
        query = _where(self.pairings, "expiresAt", "<", before_ms).order_by("expiresAt").limit(limit)
        return self._guard(lambda: sorted(snapshot.id for snapshot in query.stream()))

    def _delete_all(self, references):
        def run():
            for start in range(0, len(references), self.DELETE_BATCH):
                batch = self.client.batch()
                for reference in references[start:start + self.DELETE_BATCH]:
                    batch.delete(reference)
                batch.commit()
        self._guard(run)

    def delete(self, ws, jobs=(), up=(), down=()):
        self._delete_all([self._job(ws, job_id) for job_id in jobs] + [self._event(ws, "up", seq) for seq in up]
                         + [self._event(ws, "down", seq) for seq in down])

    def delete_pairings(self, codes):
        self._delete_all([self._pairing(code) for code in codes])


class FirestorePairingRelay(MemoryRoutes):
    MAX_BYTES = 750_000  # Below Firestore's 1 MiB document limit, including metadata.
    POLL_SECONDS = 0.35
    OWNER_TOUCH_SECONDS = 30
    HEARTBEAT_SECONDS = 5
    MAX_OWNERS = 8
    MAX_HISTORY = 32

    def __init__(self, project=None, database="(default)", namespace="aster-runtime",
                 client=None, transaction_runner=None, clock=None):
        if client is None or transaction_runner is None:
            from google.cloud import firestore
            client = client or firestore.Client(project=project, database=database)
            transaction_runner = transaction_runner or firestore.transactional
        self.client = client
        self.namespace = namespace
        self.reference = client.collection(namespace).document("pairing-v1")
        self.transaction_runner = transaction_runner
        self.clock = clock or time.time
        self._wake = threading.Condition()
        # Memory v2: a separate collection on the same client, never inside the relay document.
        self.memory_store = FirestoreMemoryStore(client, namespace + "-memory", transaction_runner, self.clock)
        # Fail deployment readiness if durable storage is not accessible. Never
        # silently fall back to per-instance RAM on a hosted service.
        self._run("initialise")

    def make_hands_backend(self):
        """The hands lane's documents on this relay's client, in <namespace>-hands (never inside pairing-v1).
        pairing.make_hands_store asks for it only while ASTER_HANDS_LANE is exactly "on"."""
        return FirestoreHandsBackend(self.client, self.namespace + "-hands", self.transaction_runner)

    @staticmethod
    def _encode(relay):
        return json.dumps(relay.snapshot(), ensure_ascii=False, separators=(",", ":"),
                          sort_keys=True, allow_nan=False).encode("utf-8")

    def _run(self, method, *args, **kwargs):
        def commit(transaction):
            existing = self.reference.get(transaction=transaction)
            previous = existing.to_dict().get("payload") if existing.exists else None
            relay_options = {"clock": self.clock, "owner_touch_interval": self.OWNER_TOUCH_SECONDS,
                             "heartbeat_interval": self.HEARTBEAT_SECONDS}
            relay = (PairingRelay.restore(json.loads(previous), **relay_options)
                     if previous is not None else PairingRelay(**relay_options))
            # This first hosted preview is intentionally small. These bounds
            # leave room for every live display, receipt and pending command
            # even with maximum-length Unicode text; existing devices and ACKs
            # remain usable when additional workspace creation is rejected.
            relay.MAX_OWNERS = self.MAX_OWNERS
            relay.MAX_HISTORY = self.MAX_HISTORY
            failure = None
            try:
                result = None if method == "initialise" else getattr(relay, method)(*args, **kwargs)
            except PairingError as error:
                # Failed guesses still consume the relay's durable attempt
                # budget. Expiry pruning must also survive an error response.
                result = None
                failure = (error.status, error.code, error.message)
            payload = self._encode(relay)
            if len(payload) > self.MAX_BYTES:
                raise PairingError(429, "pairing_busy", "The connection is busy. Disconnect unused devices and try again.")
            if payload != previous:
                transaction.set(self.reference, {"schema": 1, "payload": payload})
            return result, payload != previous, failure

        try:
            result, changed, failure = self.transaction_runner(commit)(self.client.transaction())
        except PairingError:
            raise
        except Exception:
            # Cloud exceptions can contain request metadata; never expose/log it.
            raise PairingError(503, "connection_unavailable", "The connection is temporarily unavailable. Try again shortly.") from None
        if changed:
            with self._wake:
                self._wake.notify_all()
        if failure:
            raise PairingError(*failure)
        return result

    def attach(self, owner):
        _capability(owner, "workspace")
        return self._run("attach", owner)

    def start(self):
        return self._run("start")

    def claim(self, owner, code, assistant=False):
        _capability(owner, "workspace")
        return self._run("claim", owner, code, assistant)

    def assistant(self, device):
        _capability(device, "device")
        return self._run("assistant", device)

    def assistant_save(self, device, request_id, title, text):
        _capability(device, "device")
        return self._run("assistant_save", device, request_id, title, text)

    def assistant_delete(self, device, record_id):
        _capability(device, "device")
        return self._run("assistant_delete", device, record_id)

    def assistant_restore(self, device, record_id):
        _capability(device, "device")
        return self._run("assistant_restore", device, record_id)

    def poll(self, secret):
        _capability(secret, "pairing")
        return self._run("poll", secret)

    def approve(self, secret, approved, name=None):
        _capability(secret, "pairing")
        if type(approved) is not bool:
            raise PairingError(400, "invalid_approval", "Choose Approve or Reject on the display.")
        PairingRelay._device_name(name)
        return self._run("approve", secret, approved, name)

    def publish(self, owner, display, version):
        _capability(owner, "workspace")
        _version(version)
        return self._run("publish", owner, display, version)

    def read(self, device):
        _capability(device, "device")
        return self._run("read", device)

    def enqueue(self, device, command, version, command_id):
        _capability(device, "device")
        _version(version)
        _command_id(command_id)
        return self._run("enqueue", device, command, version, command_id)

    def poll_commands(self, owner):
        _capability(owner, "workspace")
        return self._run("poll_commands", owner)

    def acknowledge(self, owner, command_id, display, result="applied", expected_version=None):
        _capability(owner, "workspace")
        _command_id(command_id)
        return self._run("acknowledge", owner, command_id, display, result, expected_version)

    def revoke(self, owner, device_id=None, revoked_keys=None):
        _capability(owner, "workspace")
        if device_id is not None:
            PairingRelay._device_id(device_id)
        # A transaction may run more than once: collect from the attempt that committed only.
        collected = []
        result = self._run("_revoke_collect", owner, device_id, collected)
        if revoked_keys is not None:
            revoked_keys.extend(collected[-1] if collected else [])
        return result

    def unpair(self, device, revoked_keys=None):
        """Device self-revoke (POST /api/device/unpair)."""
        _capability(device, "device")
        collected = []
        result = self._run("_unpair_collect", device, collected)
        if revoked_keys is not None:
            revoked_keys.extend(collected[-1] if collected else [])
        return result

    def rename_device(self, owner, device_id, name):
        _capability(owner, "workspace")
        PairingRelay._device_id(device_id)
        PairingRelay._device_name(name)
        return self._run("rename_device", owner, device_id, name)

    # Owner-scoped saved notes (BIG_ROUND_PLAN section 2 (5)): one transaction each, like every route here.
    def owner_saved(self, owner):
        _capability(owner, "workspace")
        return self._run("owner_saved", owner)

    def owner_saved_delete(self, owner, record_id):
        _capability(owner, "workspace")
        PairingRelay._saved_id(record_id)
        return self._run("owner_saved_delete", owner, record_id)

    def owner_saved_restore(self, owner, record_id):
        _capability(owner, "workspace")
        PairingRelay._saved_id(record_id)
        return self._run("owner_saved_restore", owner, record_id)

    # Memory v2 (BUILD_PLAN section 3.4): authorisation and the migrate-out change each run as one relay
    # transaction; the backup store calls run in their own transactions on the memory collection.
    def _memory_scope(self, device, notes=False):
        _capability(device, "device")
        return self._run("_memory_scope", device, notes)

    def _memory_scope_owner(self, owner):
        _capability(owner, "workspace")
        return self._run("_memory_scope_owner", owner)

    def _migrate_out_commit(self, device, note_ids):
        _capability(device, "device")
        return self._run("_migrate_out_commit", device, note_ids)

    def _pause(self, deadline):
        remaining = deadline - time.monotonic()
        if remaining > 0:
            with self._wake:
                self._wake.wait(min(self.POLL_SECONDS, remaining))

    def wait_commands(self, owner, timeout=8):
        deadline = time.monotonic() + PairingRelay._timeout(timeout)
        while True:
            response = self.poll_commands(owner)
            if response["commands"] or time.monotonic() >= deadline:
                return response
            self._pause(deadline)

    def wait_state(self, device, known_version, timeout=8):
        deadline = time.monotonic() + PairingRelay._timeout(timeout)
        # Preserve the in-memory relay's strict version validation.
        if type(known_version) is not int or not 0 <= known_version <= 9007199254740991:
            raise PairingError(400, "invalid_version", "A valid display version is required.")
        while True:
            response = self.read(device)
            if response["version"] != known_version or response["connection"] != "connected" or time.monotonic() >= deadline:
                return response
            self._pause(deadline)
