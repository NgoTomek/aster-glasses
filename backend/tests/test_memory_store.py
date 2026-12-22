"""Memory v2 server store and relay (MEMORY_SPEC sections 3.4-3.6, 10.4, 11.1 Server row, 12; BUILD_PLAN M3).

Runs every backup/clip rule against both the local store and the Firestore store (through an in-process fake
with subcollections, queries, batches and transactions). No cloud or provider calls.
"""
import base64
from copy import deepcopy
import hashlib
import json
import secrets
import threading
import unittest
import uuid
from unittest.mock import patch

import pairing
from cloud_pairing import FirestoreMemoryStore, FirestorePairingRelay
from pairing import (CLIP_PREFIX, LocalMemoryStore, MemoryLimits, PairingError, PairingRelay, parse_cursor,
                     parse_since, rfc3339_ms)


# --- A Firestore fake with just the SDK surface the relay and the memory store use -----------------------

class _Snap:
    def __init__(self, db, path, data):
        self._db, self.path = db, path
        self.id = path.rsplit("/", 1)[1]
        self.exists = data is not None
        self._data = deepcopy(data)
        self.reference = _Doc(db, path)

    def to_dict(self):
        return deepcopy(self._data)


class _Query:
    def __init__(self, db, path, filters=(), order=None, count=None):
        self._db, self._path, self._filters, self._order, self._count = db, path, tuple(filters), order, count

    def where(self, field, op, value):
        return _Query(self._db, self._path, self._filters + ((field, op, value),), self._order, self._count)

    def order_by(self, field):
        return _Query(self._db, self._path, self._filters, field, self._count)

    def limit(self, count):
        return _Query(self._db, self._path, self._filters, self._order, count)

    def stream(self, transaction=None):
        self._db.check("stream")
        prefix = self._path + "/"
        rows = []
        with self._db.lock:
            for path, data in self._db.data.items():
                if not path.startswith(prefix) or "/" in path[len(prefix):]:
                    continue
                ok = True
                for field, op, value in self._filters:
                    if field not in data:
                        ok = False
                    elif op == ">":
                        ok = ok and data[field] > value
                    elif op == "<":
                        ok = ok and data[field] < value
                    else:
                        raise AssertionError(op)
                if ok:
                    rows.append((path, data))
        if self._order:
            rows = [row for row in rows if self._order in row[1]]
            rows.sort(key=lambda row: row[1][self._order])
        else:
            rows.sort()
        if self._count is not None:
            rows = rows[:self._count]
        self._db.reads += max(1, len(rows))
        return iter([_Snap(self._db, path, data) for path, data in rows])


class _Col(_Query):
    def __init__(self, db, path):
        super().__init__(db, path)

    def document(self, name):
        return _Doc(self._db, self._path + "/" + name)


class _Doc:
    def __init__(self, db, path):
        self._db, self.key = db, path

    def collection(self, name):
        return _Col(self._db, self.key + "/" + name)

    def get(self, transaction=None):
        self._db.check("get")
        self._db.reads += 1
        source = transaction.pending if transaction is not None else self._db.data
        return _Snap(self._db, self.key, source.get(self.key))

    def set(self, value, merge=False):
        self._db.check("set")
        with self._db.lock:
            if merge and self.key in self._db.data:
                self._db.data[self.key] = {**self._db.data[self.key], **deepcopy(value)}
            else:
                self._db.data[self.key] = deepcopy(value)
            self._db.writes += 1


class _Tx:
    def __init__(self, db):
        self.db, self.pending = db, None

    def set(self, reference, value):
        self.pending[reference.key] = deepcopy(value)

    def delete(self, reference):
        self.pending.pop(reference.key, None)


class _Batch:
    def __init__(self, db):
        self.db, self.ops = db, []

    def delete(self, reference):
        self.ops.append(reference.key)

    def commit(self):
        self.db.check("commit")
        with self.db.lock:
            for key in self.ops:
                self.db.data.pop(key, None)
            self.db.writes += len(self.ops)


class MemFirestore:
    """Path-keyed documents ("col/doc/sub/doc"). `fail` names operations that raise a cloud-like error."""

    def __init__(self):
        self.data = {}
        self.lock = threading.RLock()
        self.reads = self.writes = 0
        self.fail = set()
        self.transactions = 0

    def check(self, operation):
        if operation in self.fail:
            raise RuntimeError("projects/secret-project/databases/(default) metadata x-goog-request-params")

    def collection(self, name):
        return _Col(self, name)

    def transaction(self):
        return _Tx(self)

    def batch(self):
        return _Batch(self)

    def transactional(self, callback):
        def execute(transaction):
            with self.lock:
                self.check("transaction")
                transaction.pending = deepcopy(self.data)
                result = callback(transaction)
                if transaction.pending != self.data:
                    self.writes += 1
                self.data = transaction.pending
                self.transactions += 1
                return result
        return execute

    def dump_text(self):
        return json.dumps({key: (value if not isinstance(value.get("payload"), bytes) else
                                 {**value, "payload": value["payload"].decode()})
                           for key, value in self.data.items()}, ensure_ascii=False, default=str)


def blob(size=48, seed=b"x"):
    return base64.b64encode((seed * size)[:size]).decode("ascii")


def doc_id():
    return secrets.token_urlsafe(18)


# --- Store rules, run against both implementations -------------------------------------------------------

class StoreRules:
    """Mixin: subclasses set self.store, self.now (seconds, list) in setUp."""
    WS = "a" * 64
    OTHER = "b" * 64

    def tick(self, seconds=1):
        self.now[0] += seconds

    def test_no_collection_is_memory_backup_off(self):
        with self.assertRaises(PairingError) as failure:
            self.store.page(self.WS, 0)
        self.assertEqual((failure.exception.status, failure.exception.code), (404, "memory_backup_off"))

    def test_put_page_since_and_versions(self):
        first, second = doc_id(), doc_id()
        put = self.store.put(self.WS, first, blob(), 1, None)
        self.assertEqual((put["doc"], put["v"]), (first, 1))
        self.assertTrue(put["updatedAt"].endswith("Z"))
        self.tick()
        self.store.put(self.WS, second, blob(seed=b"y"), 1, None)
        page = self.store.page(self.WS, 0)
        self.assertEqual([item["doc"] for item in page["items"]], [first, second])
        self.assertEqual(set(page["items"][0]), {"doc", "blob", "v", "updatedAt"})
        self.assertNotIn("next", page)
        since = parse_since(page["items"][0]["updatedAt"])
        self.assertEqual([item["doc"] for item in self.store.page(self.WS, since)["items"]], [second])
        # Versions only move forward; ifVersion must match the stored version.
        for version, if_version in ((1, None), (2, 0), (3, 2)):
            with self.assertRaises(PairingError) as failure:
                self.store.put(self.WS, first, blob(), version, if_version)
            self.assertEqual((failure.exception.status, failure.exception.code), (409, "stale_version"))
        self.assertEqual(self.store.put(self.WS, first, blob(), 2, 1)["v"], 2)
        self.assertEqual(self.store.put(self.WS, first, blob(), 5, None)["v"], 5)
        # A new doc with ifVersion 0 is a create.
        self.assertEqual(self.store.put(self.WS, doc_id(), blob(), 1, 0)["v"], 1)

    def test_same_millisecond_writes_get_distinct_increasing_times(self):
        docs = [doc_id() for _ in range(5)]
        stamps = [parse_since(self.store.put(self.WS, doc, blob(), 1, None)["updatedAt"]) for doc in docs]
        self.assertEqual(stamps, sorted(set(stamps)))
        page = self.store.page(self.WS, stamps[2])
        self.assertEqual([item["doc"] for item in page["items"]], docs[3:])

    def test_cursor_pages_of_200(self):
        docs = [doc_id() for _ in range(450)]
        for doc in docs:
            self.store.put(self.WS, doc, blob(), 1, None)
        seen, after, pages = [], 0, 0
        while True:
            page = self.store.page(self.WS, after)
            pages += 1
            self.assertLessEqual(len(page["items"]), 200)
            seen += [item["doc"] for item in page["items"]]
            if "next" not in page:
                break
            after = parse_cursor(page["next"])
        self.assertEqual((pages, seen), (3, docs))

    def test_delete_writes_tombstone_that_beats_older_edits_and_is_purged_after_30_days(self):
        doc = doc_id()
        self.store.put(self.WS, doc, blob(), 3, None)
        self.tick()
        deleted = self.store.delete(self.WS, doc)
        self.assertEqual(deleted["doc"], doc)
        self.assertEqual(self.store.delete(self.WS, doc), deleted)
        page = self.store.page(self.WS, 0)
        self.assertEqual(page["items"], [{"doc": doc, "deletedAt": deleted["deletedAt"]}])
        with self.assertRaises(PairingError) as failure:
            self.store.put(self.WS, doc, blob(), 9, None)
        self.assertEqual(failure.exception.code, "stale_version")
        self.assertEqual(self.store.summary(self.WS, False)["items"], 0)
        # Never-stored docs leave nothing behind.
        unknown = doc_id()
        self.assertEqual(self.store.delete(self.WS, unknown)["doc"], unknown)
        self.tick(30 * 86400 + 1)
        self.assertEqual(self.store.page(self.WS, 0)["items"], [])
        self.assertNotIn(doc, json.dumps(self.dump()))

    def test_memory_full_counts_live_docs_only(self):
        with patch.object(MemoryLimits, "MAX_DOCS", 3):
            docs = [doc_id() for _ in range(3)]
            for doc in docs:
                self.store.put(self.WS, doc, blob(), 1, None)
            with self.assertRaises(PairingError) as failure:
                self.store.put(self.WS, doc_id(), blob(), 1, None)
            self.assertEqual((failure.exception.status, failure.exception.code), (409, "memory_full"))
            self.store.put(self.WS, docs[0], blob(), 2, None)  # an edit is never refused as full
            self.store.delete(self.WS, docs[1])
            self.store.put(self.WS, doc_id(), blob(), 1, None)
            self.assertEqual(self.store.summary(self.WS, False)["items"], 3)

    def test_wipe_deletes_every_doc_and_clip_then_writes_wiped_at(self):
        for _ in range(3):
            self.store.put(self.WS, doc_id(), blob(), 1, None)
        gone = doc_id()
        self.store.put(self.WS, gone, blob(), 1, None)
        self.store.delete(self.WS, gone)
        self.store.clip_save(self.WS, str(uuid.uuid4()), "Answer", CLIP_PREFIX + "\n\nText")
        self.store.put(self.OTHER, doc_id(), blob(), 1, None)
        self.tick()
        wiped = self.store.wipe(self.WS)
        page = self.store.page(self.WS, 0)
        self.assertEqual((page["items"], page["wipedAt"]), ([], wiped["wipedAt"]))
        self.assertEqual(self.store.clips(self.WS), [])
        summary = self.store.summary(self.WS, False)
        self.assertEqual((summary["backup"], summary["items"], summary["wipedAt"]), (False, 0, wiped["wipedAt"]))
        self.assertEqual(len(self.store.page(self.OTHER, 0)["items"]), 1)
        # A put after the wipe starts a new backup.
        self.store.put(self.WS, doc_id(), blob(), 1, None)
        self.assertEqual(self.store.summary(self.WS, False)["items"], 1)

    def test_backup_off_clears_items_and_tombstones_but_keeps_clips_and_no_wiped_at(self):
        for _ in range(2):
            self.store.put(self.WS, doc_id(), blob(), 1, None)
        gone = doc_id()
        self.store.put(self.WS, gone, blob(), 1, None)
        self.store.delete(self.WS, gone)
        clip = str(uuid.uuid4())
        self.store.clip_save(self.WS, clip, "Answer", CLIP_PREFIX + "\n\nText")
        self.store.put(self.OTHER, doc_id(), blob(), 1, None)
        self.tick()
        self.assertEqual(self.store.clear_backup(self.WS), {"backup": False})
        page = self.store.page(self.WS, 0)
        self.assertEqual(page["items"], [])
        self.assertNotIn("wipedAt", page)
        self.assertEqual([c["id"] for c in self.store.clips(self.WS)], [clip])
        summary = self.store.summary(self.WS, False)
        self.assertEqual((summary["backup"], summary["items"]), (False, 0))
        self.assertNotIn("wipedAt", summary)
        self.assertEqual(len(self.store.page(self.OTHER, 0)["items"]), 1)
        # A workspace that never had a backup: nothing to clear, nothing created.
        self.assertEqual(self.store.clear_backup("f" * 64), {"backup": False})

    def test_summary_has_counts_only(self):
        self.assertEqual(self.store.summary(self.WS, False), {"backup": False, "items": 0, "memoryMoved": False})
        put = self.store.put(self.WS, doc_id(), blob(), 1, None)
        summary = self.store.summary(self.WS, True)
        self.assertEqual(summary, {"backup": True, "items": 1, "memoryMoved": True, "lastChange": put["updatedAt"]})

    def test_clips_cap_idempotence_and_delete(self):
        ids = [str(uuid.uuid4()) for _ in range(MemoryLimits.CLIPS)]
        for index, clip_id in enumerate(ids):
            self.tick()
            self.store.clip_save(self.WS, clip_id, f"Answer {index}", CLIP_PREFIX + f" {index}")
        self.assertEqual(self.store.clip_save(self.WS, ids[0], "Answer 0", CLIP_PREFIX + " 0")["id"], ids[0])
        with self.assertRaises(PairingError) as failure:
            self.store.clip_save(self.WS, ids[0], "Answer 0", "different")
        self.assertEqual(failure.exception.code, "save_request_reused")
        with self.assertRaises(PairingError) as failure:
            self.store.clip_save(self.WS, str(uuid.uuid4()), "One more", CLIP_PREFIX)
        self.assertEqual((failure.exception.status, failure.exception.code), (409, "saved_answers_full"))
        listed = self.store.clips(self.WS)
        self.assertEqual([clip["id"] for clip in listed], ids)
        self.assertEqual(set(listed[0]), {"id", "title", "text", "savedAt"})
        self.assertIsInstance(listed[0]["savedAt"], (int, float))
        remaining = self.store.clip_delete(self.WS, ids[0])
        self.assertEqual(len(remaining), MemoryLimits.CLIPS - 1)
        self.store.clip_save(self.WS, str(uuid.uuid4()), "Fits again", CLIP_PREFIX)
        self.assertEqual(self.store.clips(self.OTHER), [])


class LocalStoreTests(StoreRules, unittest.TestCase):
    def setUp(self):
        self.now = [1_000_000.0]
        self.store = LocalMemoryStore(clock=lambda: self.now[0])

    def dump(self):
        return self.store.dump()


class FirestoreStoreTests(StoreRules, unittest.TestCase):
    def setUp(self):
        self.now = [1_000_000.0]
        self.db = MemFirestore()
        self.store = FirestoreMemoryStore(self.db, "aster-runtime-memory", self.db.transactional, lambda: self.now[0])

    def dump(self):
        return self.db.data

    def test_layout_is_one_document_per_item_under_the_workspace_hash(self):
        doc = doc_id()
        self.store.put(self.WS, doc, blob(), 1, None)
        self.assertEqual(set(self.db.data), {f"aster-runtime-memory/{self.WS}", f"aster-runtime-memory/{self.WS}/items/{doc}"})
        self.assertEqual(set(self.db.data[f"aster-runtime-memory/{self.WS}/items/{doc}"]), {"blob", "v", "updatedAt"})

    def test_cloud_errors_never_leak_metadata(self):
        self.store.put(self.WS, doc_id(), blob(), 1, None)
        for operation in ("transaction", "get", "stream", "commit"):
            self.db.fail = {operation}
            calls = {"transaction": lambda: self.store.put(self.WS, doc_id(), blob(), 1, None),
                     "get": lambda: self.store.page(self.WS, 0),
                     "stream": lambda: self.store.clips(self.WS),
                     "commit": lambda: self.store.wipe(self.WS)}
            with self.assertRaises(PairingError) as failure:
                calls[operation]()
            self.assertEqual((failure.exception.status, failure.exception.code), (503, "connection_unavailable"))
            self.assertNotIn("secret-project", failure.exception.message)
            self.assertIsNone(failure.exception.__cause__)
        self.db.fail = set()

    def test_tombstone_purge_runs_at_most_daily(self):
        doc = doc_id()
        self.store.put(self.WS, doc, blob(), 1, None)
        self.store.delete(self.WS, doc)
        self.store.page(self.WS, 0)
        purged = self.db.data[f"aster-runtime-memory/{self.WS}"]["purgedAt"]
        self.tick(3600)
        self.store.page(self.WS, 0)
        self.assertEqual(self.db.data[f"aster-runtime-memory/{self.WS}"]["purgedAt"], purged)
        self.tick(30 * 86400)
        self.store.page(self.WS, 0)
        self.assertNotIn(f"aster-runtime-memory/{self.WS}/items/{doc}", self.db.data)


class WireFormatTests(unittest.TestCase):
    def test_rfc3339_round_trip_and_refusals(self):
        self.assertEqual(rfc3339_ms(1_759_311_000_123), "2025-10-01T09:30:00.123Z")
        self.assertEqual(parse_since("2025-10-01T09:30:00.123Z"), 1_759_311_000_123)
        self.assertEqual(parse_since("2025-10-01T11:30:00.123456+02:00"), 1_759_311_000_123)
        self.assertEqual(parse_since("2025-10-01T09:30:00Z"), 1_759_311_000_000)
        self.assertIsNone(parse_since(None))
        for bad in ("2025-10-01", "yesterday", "2025-13-01T00:00:00Z", "2025-10-01T09:30:00", 7, "x" * 50):
            with self.assertRaises(PairingError) as failure:
                parse_since(bad)
            self.assertEqual(failure.exception.code, "invalid_since")
        self.assertEqual(parse_cursor("u42"), 42)
        for bad in ("42", "u", "u-1", "ux", 42):
            with self.assertRaises(PairingError):
                parse_cursor(bad)


# --- Relay: scopes, migrate-out, clip redirect, S0, MG1 -------------------------------------------------

NOTE_TEXT = "Gym locker 108, code 4471"
NOTE_TITLE = "Locker"


class RelayRules:
    """Mixin over the local relay and the hosted adapter. Subclasses set self.relay, self.now, self.owner."""

    def pair(self, owner=None, assistant=True):
        owner = owner or self.owner
        self.relay.attach(owner)
        pending = self.relay.start()
        self.relay.claim(owner, pending["code"], assistant)
        return self.relay.approve(pending["pairSecret"], True)["deviceToken"]

    def save(self, token, text=NOTE_TEXT, title=NOTE_TITLE, request_id=None):
        return self.relay.assistant_save(token, request_id or str(uuid.uuid4()), title, text)

    def code(self, call):
        with self.assertRaises(PairingError) as failure:
            call()
        return failure.exception.status, failure.exception.code

    def test_device_scope_needs_assistant_device_and_workspaces_are_isolated(self):
        token = self.pair()
        legacy = self.pair(assistant=False)
        self.assertEqual(self.code(lambda: self.relay.memory_put(legacy, doc_id(), blob(), 1)), (403, "assistant_pair_required"))
        self.assertEqual(self.code(lambda: self.relay.memory_page("x" * 43)), (401, "device_disconnected"))
        doc = doc_id()
        self.relay.memory_put(token, doc, blob(), 1)
        other_owner = secrets.token_urlsafe(32)
        other = self.pair(other_owner)
        self.assertEqual(self.code(lambda: self.relay.memory_page(other)), (404, "memory_backup_off"))
        self.assertEqual([item["doc"] for item in self.relay.memory_page(token)["items"]], [doc])
        # A second device in the same workspace sees the same backup.
        self.assertEqual([item["doc"] for item in self.relay.memory_page(self.pair())["items"]], [doc])
        # Input is checked before storage is touched.
        for bad, code in (({"doc": "short"}, "invalid_doc"), ({"blob": "***"}, "invalid_blob"),
                          ({"blob": blob(8193)}, "blob_too_large"), ({"version": 0}, "invalid_version"),
                          ({"version": True}, "invalid_version")):
            args = {"doc": doc_id(), "blob": blob(), "version": 1, **bad}
            status, actual = self.code(lambda: self.relay.memory_put(token, args["doc"], args["blob"], args["version"]))
            self.assertEqual(actual, code)
            self.assertEqual(status, 413 if code == "blob_too_large" else 400)
        self.assertEqual(self.relay.memory_put(token, doc_id(), blob(8192), 1)["v"], 1)
        self.assertEqual(self.code(lambda: self.relay.memory_wipe(token, "yes")), (400, "confirm_required"))

    def test_workspace_hash_is_keyed_stable_and_not_a_capability(self):
        token = self.pair()
        scope = self.relay._memory_scope(token)
        self.assertRegex(scope["ws"], r"^[0-9a-f]{64}$")
        self.assertNotEqual(scope["ws"], hashlib.sha256(self.owner.encode()).hexdigest())
        self.assertNotIn(self.owner, scope["ws"])
        self.assertEqual(self.relay._memory_scope_owner(self.owner)["ws"], scope["ws"])

    def test_migrate_out_is_exact_and_clears_leftovers(self):
        token = self.pair()
        ids = [self.save(token, f"Note {n}")["id"] for n in range(3)]
        self.relay.assistant_delete(token, ids[2])
        ids = ids[:2]
        self.assertEqual(self.code(lambda: self.relay.migrate_out(token, ids[:1])), (409, "notes_changed"))
        self.assertEqual(self.code(lambda: self.relay.migrate_out(token, ids + [str(uuid.uuid4())])), (409, "notes_changed"))
        self.assertEqual(len(self.relay.assistant(token)["saved"]), 2)  # nothing deleted on refusal
        for bad in ("ids", [ids[0], ids[0]], ["not-a-uuid"], [str(uuid.uuid4()) for _ in range(6)]):
            self.assertEqual(self.code(lambda: self.relay.migrate_out(token, bad))[0], 400)
        self.assertEqual(self.relay.migrate_out(token, list(reversed(ids))), {"memoryMoved": True})
        state = self.relay.assistant(token)
        self.assertEqual((state["saved"], state["memoryMoved"]), ([], True))
        self.assertEqual(self.relay.migrate_out(token, ids), {"memoryMoved": True})  # lost-response retry
        self.assertEqual(self.code(lambda: self.relay.assistant_restore(token, ids[0])), (409, "undo_unavailable"))
        snapshot = self.snapshot()
        owner = next(iter(snapshot["owners"].values()))
        self.assertEqual((owner["saved"], owner["deletedNote"], owner["saveReceipts"], owner["memoryMoved"]),
                         ({}, None, {}, True))
        self.assertIsNotNone(self.relay.memory_page(token).get("migratedAt"))
        self.assertTrue(self.relay.owner_memory(self.owner)["memoryMoved"])
        self.assertTrue(self.relay.owner_saved(self.owner)["memoryMoved"])

    def test_after_the_move_saves_are_refused_except_glasses_answers_which_become_clips(self):
        token = self.pair()
        self.relay.migrate_out(token, [])
        self.assertEqual(self.code(lambda: self.relay.assistant_save_routed(token, str(uuid.uuid4()), "T", "Plain note")),
                         (409, "memory_moved"))
        request_id = str(uuid.uuid4())
        text = CLIP_PREFIX + "\n\nTrains every 10 minutes."
        response = self.relay.assistant_save_routed(token, request_id, "Trains", text)
        self.assertEqual((response["id"], response["saved"]), (request_id, []))
        self.assertIn("version", response)
        self.assertEqual(self.relay.assistant_save_routed(token, request_id, "Trains", text)["id"], request_id)
        clips = self.relay.clips(token)
        self.assertEqual((clips["limit"], [clip["text"] for clip in clips["clips"]]), (50, [text]))
        self.assertEqual(self.relay.owner_clips(self.owner), clips)
        self.assertEqual(self.relay.clip_delete(token, request_id)["clips"], [])
        self.assertEqual(self.code(lambda: self.relay.clip_delete(token, "nope")), (400, "invalid_saved_id"))
        # Before a move, the same prefix is still an ordinary server note.
        other = self.pair(secrets.token_urlsafe(32))
        self.assertEqual(len(self.relay.assistant_save_routed(other, str(uuid.uuid4()), "Trains", text)["saved"]), 1)

    def test_migration_moves_glasses_answers_to_the_clip_shelf_with_their_dates(self):
        token = self.pair()
        plain = self.save(token, "Wifi is cobalt42")["id"]
        self.now[0] += 5
        answer = self.save(token, CLIP_PREFIX + "\n\nThe museum opens at 10.", "Museum")["id"]
        saved_at = {note["id"]: note["savedAt"] for note in self.relay.assistant(token)["saved"]}
        self.now[0] += 100
        self.relay.migrate_out(token, [plain, answer])
        clips = self.relay.clips(token)["clips"]
        self.assertEqual([(clip["id"], clip["savedAt"]) for clip in clips], [(answer, saved_at[answer])])
        self.assertNotIn("cobalt42", json.dumps(clips))

    def test_owner_wipe_and_summary(self):
        token = self.pair()
        for _ in range(2):
            self.relay.memory_put(token, doc_id(), blob(), 1)
        summary = self.relay.owner_memory(self.owner)
        self.assertEqual((summary["backup"], summary["items"], summary["memoryMoved"]), (True, 2, False))
        self.assertEqual(set(summary), {"backup", "items", "memoryMoved", "lastChange"})
        self.assertEqual(self.code(lambda: self.relay.owner_memory_wipe(self.owner, "please")), (400, "confirm_required"))
        wiped = self.relay.owner_memory_wipe(self.owner, "wipe")
        page = self.relay.memory_page(token)
        self.assertEqual((page["items"], page["wipedAt"]), ([], wiped["wipedAt"]))
        self.assertEqual(self.code(lambda: self.relay.owner_memory("x" * 43)), (401, "workspace_unavailable"))

    def test_device_backup_off_keeps_saved_answers(self):
        token = self.pair()
        self.relay.migrate_out(token, [])
        self.relay.assistant_save_routed(token, str(uuid.uuid4()), "Answer", CLIP_PREFIX + "\n\nText")
        self.relay.memory_put(token, doc_id(), blob(), 1)
        before = self.relay.clips(token)["clips"]
        self.assertEqual(len(before), 1)
        self.assertEqual(self.relay.memory_wipe(token, "backup_off"), {"backup": False})
        page = self.relay.memory_page(token)
        self.assertEqual(page["items"], [])
        self.assertNotIn("wipedAt", page)
        self.assertEqual(self.relay.clips(token)["clips"], before)
        self.assertEqual(self.code(lambda: self.relay.memory_wipe(token, "off")), (400, "confirm_required"))

    def test_s0_deleted_note_kept_60_seconds_only(self):
        token = self.pair()
        note = self.save(token)["id"]
        self.relay.assistant_delete(token, note)
        self.assertIn("deletedNote", json.dumps(self.snapshot()))
        self.now[0] += 30
        self.relay.assistant_restore(token, note)  # today's longest Undo (30 s) still works
        self.relay.assistant_delete(token, note)
        self.now[0] += 60
        self.relay.assistant(token)  # the next touch purges it
        owner = next(iter(self.snapshot()["owners"].values()))
        self.assertIsNone(owner["deletedNote"])
        self.assertNotIn(NOTE_TEXT, json.dumps(self.snapshot()))
        self.assertEqual(self.code(lambda: self.relay.assistant_restore(token, note)), (409, "undo_unavailable"))

    def test_s0_save_receipts_are_keyed_and_expire_after_10_minutes(self):
        token = self.pair()
        request_id = str(uuid.uuid4())
        self.save(token, request_id=request_id)
        self.relay.assistant_delete(token, request_id)
        plain_sha = hashlib.sha256(json.dumps([NOTE_TITLE, NOTE_TEXT], ensure_ascii=False).encode()).hexdigest()
        text = json.dumps(self.snapshot())
        self.assertNotIn(plain_sha, text)
        owner = next(iter(self.snapshot()["owners"].values()))
        self.assertEqual(set(owner["saveReceipts"][request_id]), {"h", "at"})
        # Within 10 minutes a retried save of the deleted note does not resurrect it.
        self.now[0] += 599
        self.assertEqual(self.save(token, request_id=request_id)["saved"], [])
        self.assertEqual(self.code(lambda: self.save(token, "Other", request_id=request_id)), (409, "save_request_reused"))
        self.now[0] += 1
        self.relay.assistant(token)
        owner = next(iter(self.snapshot()["owners"].values()))
        self.assertEqual(owner["saveReceipts"], {})


class LocalRelayTests(RelayRules, unittest.TestCase):
    def setUp(self):
        self.now = [1_000_000.0]
        self.relay = PairingRelay(clock=lambda: self.now[0])
        self.owner = secrets.token_urlsafe(32)

    def snapshot(self):
        return self.relay.snapshot()

    def test_snapshot_keeps_the_workspace_key_and_upgrades_old_snapshots(self):
        token = self.pair()
        ws = self.relay._memory_scope(token)["ws"]
        snapshot = self.relay.snapshot()
        restored = PairingRelay.restore(snapshot, clock=lambda: self.now[0])
        self.assertEqual(restored._memory_scope(token)["ws"], ws)
        # A pre-v2 snapshot: no memoryKey, sha256 receipts, a deletedNote without a time.
        request_id = str(uuid.uuid4())
        self.save(token, request_id=request_id)
        self.relay.assistant_delete(token, request_id)
        old = self.relay.snapshot()
        for owner in old["owners"].values():
            for field in ("receiptKey", "memoryKey", "memoryMoved", "migratedAt"):
                owner.pop(field)
            owner["saveReceipts"] = {request_id: "ab" * 32}
            owner["deletedNote"].pop("at")
        upgraded = PairingRelay.restore(old, clock=lambda: self.now[0])
        owner = next(iter(upgraded.snapshot()["owners"].values()))
        self.assertEqual((owner["saveReceipts"], owner["memoryMoved"]), ({}, False))
        self.assertTrue(owner["receiptKey"])
        upgraded.assistant(token)
        self.assertIsNone(next(iter(upgraded.snapshot()["owners"].values()))["deletedNote"])
        upgraded_owner = next(iter(upgraded.snapshot()["owners"].values()))
        self.assertEqual(len(base64.b64decode(upgraded_owner["memoryKey"])), 32)
        # The key persists across later restores, so the workspace hash is stable.
        again = PairingRelay.restore(upgraded.snapshot(), clock=lambda: self.now[0])
        self.assertEqual(again._memory_scope(token)["ws"], upgraded._memory_scope(token)["ws"])

    def test_an_older_revision_rewriting_the_snapshot_keeps_the_workspace_hash(self):
        token = self.pair()
        ws = self.relay._memory_scope(token)["ws"]
        snapshot = self.relay.snapshot()
        # An older revision round-trips owner records untouched and knows only its own top-level keys.
        older = {key: snapshot[key] for key in ("schema", "owners", "pending", "receipts", "codes", "devices",
                                               "claims", "issuanceKey")}
        self.assertEqual(PairingRelay.restore(older, clock=lambda: self.now[0])._memory_scope(token)["ws"], ws)

    def test_moved_workspace_is_kept_after_its_devices_expire(self):
        token = self.pair()
        self.relay.migrate_out(token, [])
        self.now[0] += PairingRelay.DEVICE_IDLE_TTL + PairingRelay.OWNER_TTL + 10
        self.relay.attach(secrets.token_urlsafe(32))  # any call prunes
        self.assertTrue(self.relay._memory_scope_owner(self.owner)["memoryMoved"])

    def test_note_shape_is_unchanged_for_old_phones(self):
        # M8: S0 adds no field to notes (savedAt already shipped in the big round), so old decoders see
        # exactly what they decode today.
        token = self.pair()
        self.save(token)
        self.assertEqual(set(self.relay.assistant(token)["saved"][0]), {"id", "title", "text", "savedAt"})
        self.assertEqual(set(self.relay.assistant(token)), {"enabled", "saved", "limit", "version"})


class HostedRelayTests(RelayRules, unittest.TestCase):
    def setUp(self):
        self.now = [1_000_000.0]
        self.db = MemFirestore()
        self.relay = FirestorePairingRelay(client=self.db, transaction_runner=self.db.transactional,
                                           clock=lambda: self.now[0])
        self.owner = secrets.token_urlsafe(32)

    def snapshot(self):
        return json.loads(self.db.data["aster-runtime/pairing-v1"]["payload"])

    def test_migrate_out_is_one_relay_transaction(self):
        token = self.pair()
        ids = [self.save(token, f"Note {n}")["id"] for n in range(2)]
        calls = []
        original = self.relay._run

        def counting(method, *args, **kwargs):
            calls.append(method)
            return original(method, *args, **kwargs)
        with patch.object(self.relay, "_run", side_effect=counting):
            self.relay.migrate_out(token, ids)
        self.assertEqual(calls.count("_migrate_out_commit"), 1)
        mutating = [call for call in calls if call != "_memory_scope"]
        self.assertEqual(mutating, ["_migrate_out_commit"])

    def test_memory_lives_outside_the_relay_document(self):
        token = self.pair()
        self.relay.memory_put(token, doc_id(), blob(4000), 1)
        relay_doc = self.db.data["aster-runtime/pairing-v1"]["payload"]
        self.assertLess(len(relay_doc), 10_000)
        self.assertTrue(any(key.startswith("aster-runtime-memory/") for key in self.db.data))


class MG1Tests(unittest.TestCase):
    """MG1: after a scripted save -> forget -> migrate -> wipe, the relay snapshot, the memory store and the
    captured logs hold no note plaintext and no content fingerprint."""

    def test_mg1_hosted(self):
        now = [1_000_000.0]
        db = MemFirestore()
        relay = FirestorePairingRelay(client=db, transaction_runner=db.transactional, clock=lambda: now[0])
        owner = secrets.token_urlsafe(32)
        relay.attach(owner)
        pending = relay.start()
        relay.claim(owner, pending["code"], True)
        token = relay.approve(pending["pairSecret"], True)["deviceToken"]
        secret_text, title = "Bike lock combination 7319", "Bike"
        forgotten = relay.assistant_save(token, str(uuid.uuid4()), title, secret_text)["id"]
        relay.assistant_delete(token, forgotten)
        kept = relay.assistant_save(token, str(uuid.uuid4()), "Wifi", "Office wifi is heron-88")["id"]
        relay.memory_put(token, doc_id(), blob(200, b"\x01\x02"), 1)
        relay.migrate_out(token, [kept])
        relay.memory_wipe(token, "wipe")
        dump = db.dump_text()
        fingerprints = [hashlib.sha256(json.dumps([t, x], ensure_ascii=False).encode()).hexdigest()
                        for t, x in ((title, secret_text), ("Wifi", "Office wifi is heron-88"))]
        for needle in (secret_text, "heron-88", owner, token, *fingerprints):
            self.assertNotIn(needle, dump)
        self.assertEqual([key for key in db.data if "/items/" in key or "/clips/" in key], [])


if __name__ == "__main__":
    unittest.main()
