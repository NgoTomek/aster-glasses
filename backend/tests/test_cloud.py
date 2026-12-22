"""Hosted authorization and durable relay tests without cloud/provider calls."""
from copy import deepcopy
from concurrent.futures import ThreadPoolExecutor
import http.client
import io
import hashlib
import json
import secrets
import threading
import time
import unittest
from unittest.mock import Mock, patch

import ai_backend
from ai_backend import BackendError, Config, OpenAIBackend
from cloud_pairing import FirestorePairingRelay
from pairing import PairingError, PairingRelay
from server import AsterServer, CompanionAccess, hosted_origins
from run_cloud import create_server


class Snapshot:
    def __init__(self, data):
        self.data = deepcopy(data)
        self.exists = data is not None

    def to_dict(self):
        return deepcopy(self.data)


class FakeReference:
    def __init__(self, state, key):
        self.state, self.key = state, key

    def get(self, transaction):
        self.state.reads += 1
        return Snapshot(transaction.pending.get(self.key))


class FakeCollection:
    def __init__(self, state, name):
        self.state, self.name = state, name

    def document(self, name):
        return FakeReference(self.state, self.name + "/" + name)


class FakeTransaction:
    def __init__(self, state):
        self.state = state
        self.pending = None

    def set(self, reference, value):
        self.pending[reference.key] = deepcopy(value)


class FakeFirestore:
    def __init__(self):
        self.data = {}
        self.lock = threading.RLock()
        self.writes = 0
        self.reads = 0

    def collection(self, name):
        return FakeCollection(self, name)

    def transaction(self):
        return FakeTransaction(self)

    def transactional(self, callback):
        def execute(transaction):
            with self.lock:
                transaction.pending = deepcopy(self.data)
                result = callback(transaction)
                if transaction.pending != self.data:
                    self.writes += 1
                self.data = transaction.pending
                return result
        return execute


DISPLAY = {"kind": "reading", "title": "Reviewed task", "copy": "Draft controls",
           "selectLabel": "Mark complete", "page": 0, "total": 1}


class DurablePairingTests(unittest.TestCase):
    def setUp(self):
        self.db = FakeFirestore()
        self.now = [1000.0]
        self.owner = secrets.token_urlsafe(32)
        self.first = self.adapter()
        self.second = self.adapter()

    def adapter(self, **kwargs):
        return FirestorePairingRelay(client=self.db, transaction_runner=self.db.transactional,
                                     clock=lambda: self.now[0], **kwargs)

    def pair(self):
        attached = self.first.attach(self.owner)
        self.first.publish(self.owner, DISPLAY, attached["version"])
        pending = self.first.start()
        self.second.claim(self.owner, pending["code"])
        approved = self.first.approve(pending["pairSecret"], True)
        return approved, pending

    def test_restart_preserves_device_and_exact_approval_receipt_without_plaintext_capabilities(self):
        approved, pending = self.pair()
        restarted = self.adapter()
        self.assertEqual(restarted.poll(pending["pairSecret"]), approved)
        state = restarted.read(approved["deviceToken"])
        self.assertEqual(state["display"], DISPLAY)
        payload = next(iter(self.db.data.values()))["payload"].decode()
        for capability in (self.owner, approved["deviceToken"], pending["pairSecret"]):
            self.assertNotIn(capability, payload)
        restarted.revoke(self.owner)
        with self.assertRaises(PairingError) as failure:
            self.first.read(approved["deviceToken"])
        self.assertEqual(failure.exception.code, "device_disconnected")

    def test_two_workers_deliver_and_acknowledge_a_command_once(self):
        approved, _ = self.pair()
        version = self.first.read(approved["deviceToken"])["version"]
        queued = self.second.enqueue(approved["deviceToken"], "select", version, "same-command-001")
        with ThreadPoolExecutor(2) as pool:
            deliveries = list(pool.map(lambda relay: relay.poll_commands(self.owner), [self.first, self.second]))
        self.assertEqual(sum(len(item["commands"]) for item in deliveries), 1)
        updated = {**DISPLAY, "copy": "Complete"}
        ack = self.second.acknowledge(self.owner, "same-command-001", updated, "applied", version)
        self.assertEqual(self.first.acknowledge(self.owner, "same-command-001", DISPLAY, "applied", version), ack)
        self.assertEqual(self.first.read(approved["deviceToken"])["display"], updated)
        self.assertEqual(self.adapter().enqueue(approved["deviceToken"], "select", version, "same-command-001")["status"], "acknowledged")
        self.assertEqual(queued["status"], "queued")

    def test_two_workers_cannot_both_claim_the_same_code_or_publish_stale_version(self):
        owner_b = secrets.token_urlsafe(32)
        a = self.first.attach(self.owner)
        self.second.attach(owner_b)
        pending = self.first.start()
        def claim(pair):
            relay, owner = pair
            try:
                return relay.claim(owner, pending["code"])["status"]
            except PairingError as error:
                return error.code
        with ThreadPoolExecutor(2) as pool:
            results = list(pool.map(claim, [(self.first, self.owner), (self.second, owner_b)]))
        self.assertCountEqual(results, ["claimed", "code_unavailable"])
        self.first.publish(self.owner, DISPLAY, a["version"])
        with self.assertRaises(PairingError) as failure:
            self.second.publish(self.owner, {**DISPLAY, "copy": "Stale"}, a["version"])
        self.assertEqual(failure.exception.code, "stale_display")

    def test_failed_guesses_consume_shared_durable_attempt_budget(self):
        self.first.attach(self.owner)
        for number in range(10):
            with self.assertRaises(PairingError) as failure:
                [self.first, self.second][number % 2].claim(self.owner, "000000")
            self.assertEqual(failure.exception.code, "code_unavailable")
        with self.assertRaises(PairingError) as failure:
            self.adapter().claim(self.owner, "000000")
        self.assertEqual(failure.exception.code, "too_many_attempts")

    def test_expiry_retirement_persists_even_when_operation_returns_error(self):
        approved, _ = self.pair()
        version = self.first.read(approved["deviceToken"])["version"]
        self.first.enqueue(approved["deviceToken"], "select", version, "old-command-001")
        self.first.poll_commands(self.owner)
        self.now[0] += PairingRelay.COMMAND_TTL + 1
        with self.assertRaises(PairingError):
            self.second.acknowledge(self.owner, "old-command-001", DISPLAY, "applied", version)
        state = self.adapter().read(approved["deviceToken"])
        self.assertGreater(state["version"], version)
        self.assertEqual(state["pendingCommand"]["status"], "expired")

    def test_cross_owner_command_id_cannot_ack_another_workspace(self):
        approved, _ = self.pair()
        state = self.first.read(approved["deviceToken"])
        self.first.enqueue(approved["deviceToken"], "select", state["version"], "private-command")
        self.first.poll_commands(self.owner)
        owner_b = secrets.token_urlsafe(32)
        self.second.attach(owner_b)
        self.assertEqual(self.second.poll_commands(owner_b), {"commands": []})
        with self.assertRaises(PairingError) as failure:
            self.second.acknowledge(owner_b, "private-command", DISPLAY)
        self.assertEqual(failure.exception.code, "command_unavailable")

    def test_storage_failure_and_size_limit_never_fall_back_or_partially_commit(self):
        original = deepcopy(self.db.data)
        self.first.MAX_BYTES = 1
        with self.assertRaises(PairingError) as failure:
            self.first.start()
        self.assertEqual(failure.exception.code, "pairing_busy")
        self.assertEqual(self.db.data, original)
        self.first.transaction_runner = lambda callback: lambda transaction: (_ for _ in ()).throw(RuntimeError("private-metadata"))
        with self.assertRaises(PairingError) as failure:
            self.first.start()
        self.assertEqual(failure.exception.code, "connection_unavailable")
        self.assertNotIn("private", str(failure.exception))

    def test_long_poll_observes_changes_from_a_different_adapter(self):
        approved, _ = self.pair()
        version = self.first.read(approved["deviceToken"])["version"]
        self.first.POLL_SECONDS = .01
        with ThreadPoolExecutor(1) as pool:
            future = pool.submit(self.first.wait_state, approved["deviceToken"], version, 1)
            self.second.publish(self.owner, {**DISPLAY, "copy": "New card"}, version)
            self.assertEqual(future.result(2)["display"]["copy"], "New card")

    def test_idle_owner_polls_do_not_write_each_time_and_live_heartbeat_stays_exact(self):
        approved, _ = self.pair()
        before = self.db.writes
        for _ in range(20):
            self.now[0] += .35
            self.first.poll_commands(self.owner)
            self.second.read(approved["deviceToken"])
        self.assertEqual(self.db.writes, before)
        version = self.first.read(approved["deviceToken"])["version"]
        self.second.publish(self.owner, DISPLAY, version)
        snapshot = json.loads(next(iter(self.db.data.values()))["payload"])
        self.assertEqual(next(iter(snapshot["owners"].values()))["published"], self.now[0])
        self.now[0] += 31
        self.first.poll_commands(self.owner)
        self.assertGreater(self.db.writes, before)

    def test_full_preview_capacity_leaves_room_for_pending_codes_and_receipts(self):
        relay = PairingRelay(clock=lambda: self.now[0])
        relay.MAX_OWNERS = FirestorePairingRelay.MAX_OWNERS
        relay.MAX_HISTORY = FirestorePairingRelay.MAX_HISTORY
        limits = {"kind": 32, "label": 100, "title": 160, "copy": 700,
                  "detail": 320, "status": 80, "source": 160, "selectLabel": 100,
                  "context": 80, "detailsLabel": 100, "undoLabel": 100,
                  "panelId": 64, "attention": 16}
        display = {name: "🌳" * limit for name, limit in limits.items()}
        display.update({"page": 0, "total": 1, "selectedIndex": 0,
                        "choices": [{"label": "🌳" * 160, "description": "🌳" * 320} for _ in range(24)]})
        for owner_index in range(FirestorePairingRelay.MAX_OWNERS):
            owner = secrets.token_urlsafe(32)
            attached = relay.attach(owner)
            relay.publish(owner, display, attached["version"])
            for _ in range(relay.MAX_DEVICES):
                pending = relay.start()
                relay.claim(owner, pending["code"])
                device = relay.approve(pending["pairSecret"], True)["deviceToken"]
            for command_index in range(FirestorePairingRelay.MAX_HISTORY):
                self.now[0] += .11
                version = relay.read(device)["version"]
                command_id = (f"command-{owner_index}-{command_index}-" + "x" * 80)[:80]
                relay.enqueue(device, "select", version, command_id)
                relay.poll_commands(owner)
                relay.acknowledge(owner, command_id, display, "applied", version)
        while len(relay._receipts) < relay.MAX_RECEIPTS:
            pending = relay.start()
            relay.approve(pending["pairSecret"], False)
        for _ in range(relay.MAX_PENDING):
            relay.start()
        payload = FirestorePairingRelay._encode(relay)
        self.assertLess(len(payload), FirestorePairingRelay.MAX_BYTES - 100_000)
        self.db.data[self.first.reference.key] = {"schema": 1, "payload": payload}
        restarted = self.adapter()
        with self.assertRaises(PairingError) as failure:
            restarted.attach(secrets.token_urlsafe(32))
        self.assertEqual(failure.exception.code, "pairing_busy")
        self.assertEqual(restarted.read(device)["display"], display)
        version = restarted.read(device)["version"]
        restarted.enqueue(device, "select", version, "still-usable-command")
        self.assertEqual(len(restarted.poll_commands(owner)["commands"]), 1)
        restarted.acknowledge(owner, "still-usable-command", display, "applied", version)
        self.assertEqual(PairingRelay.MAX_OWNERS, 64)
        self.assertEqual(PairingRelay.MAX_HISTORY, 128)

    def test_unchanged_publishes_bucket_writes_and_preserve_live_offline_transition(self):
        approved, _ = self.pair()
        version = self.first.read(approved["deviceToken"])["version"]
        before = self.db.writes
        for tick in range(1, 51):
            self.now[0] = 1000 + tick / 10
            response = self.second.publish(self.owner, DISPLAY, version)
            self.assertEqual(response["version"], version)
            self.assertEqual(self.first.read(approved["deviceToken"])["connection"], "connected")
        self.assertEqual(self.db.writes - before, 1)
        snapshot = json.loads(next(iter(self.db.data.values()))["payload"])
        self.assertEqual(next(iter(snapshot["owners"].values()))["published"], 1005)
        self.now[0] = 1019.999
        self.assertEqual(self.adapter().read(approved["deviceToken"])["connection"], "connected")
        self.now[0] = 1020
        state = self.adapter().read(approved["deviceToken"])
        self.assertEqual(state["connection"], "offline")
        self.assertIsNone(state["display"])

    def test_changed_display_and_forced_ack_publish_immediately_inside_heartbeat_bucket(self):
        approved, _ = self.pair()
        version = self.first.read(approved["deviceToken"])["version"]
        self.now[0] += 1
        updated = {**DISPLAY, "copy": "A new selected task"}
        published = self.second.publish(self.owner, updated, version)
        self.assertEqual(published["version"], version + 1)
        self.assertEqual(self.adapter().read(approved["deviceToken"])["display"], updated)
        self.now[0] += 1
        self.first.enqueue(approved["deviceToken"], "select", published["version"], "force-heartbeat-command")
        self.second.poll_commands(self.owner)
        ack = self.first.acknowledge(self.owner, "force-heartbeat-command", updated, "applied", published["version"])
        self.assertEqual(ack["version"], published["version"] + 1)
        snapshot = json.loads(next(iter(self.db.data.values()))["payload"])
        self.assertEqual(next(iter(snapshot["owners"].values()))["published"], self.now[0])
        self.assertEqual(self.adapter().read(approved["deviceToken"])["pendingCommand"]["status"], "acknowledged")

    def test_local_identical_heartbeats_retain_original_publication_behaviour(self):
        relay = PairingRelay(clock=lambda: self.now[0])
        owner = secrets.token_urlsafe(32)
        attached = relay.attach(owner)
        published = relay.publish(owner, DISPLAY, attached["version"])
        self.now[0] += 1
        relay.publish(owner, DISPLAY, published["version"])
        self.assertEqual(next(iter(relay.snapshot()["owners"].values()))["published"], self.now[0])
        self.now[0] -= 2
        relay.publish(owner, DISPLAY, published["version"])
        self.assertEqual(next(iter(relay.snapshot()["owners"].values()))["published"], self.now[0])

    def test_malformed_capabilities_are_rejected_before_any_firestore_read(self):
        before = self.db.reads
        for operation in (lambda: self.first.poll(None), lambda: self.first.approve("bad", True),
                          lambda: self.first.read("not-a-token"),
                          lambda: self.first.enqueue("bad", "select", 0, "valid-command")):
            with self.assertRaises(PairingError) as failure:
                operation()
            self.assertEqual(failure.exception.code, "invalid_capability")
        self.assertEqual(self.db.reads, before)

    # --- BIG_ROUND_PLAN D5 / section 2 (5) through the Firestore transaction wrapper -----------------------

    def assistant_pair(self, name=None):
        attached = self.first.attach(self.owner)
        self.first.publish(self.owner, DISPLAY, attached["version"])
        pending = self.first.start()
        self.second.claim(self.owner, pending["code"], True)
        return self.first.approve(pending["pairSecret"], True, name)

    def test_persistent_pairing_survives_restart_and_rolls_its_expiry(self):
        approved = self.assistant_pair("Glasses")
        self.now[0] += 2 * 86400  # past the old 24 h rule
        self.adapter().read(approved["deviceToken"])
        (device,) = self.adapter().attach(self.owner)["devices"]
        self.assertEqual((device["name"], device["lastSeen"]), ("Glasses", self.now[0]))
        self.assertEqual(device["expiresAt"], self.now[0] + PairingRelay.DEVICE_IDLE_TTL)
        self.now[0] += PairingRelay.DEVICE_IDLE_TTL + 1
        with self.assertRaises(PairingError) as failure:
            self.second.read(approved["deviceToken"])
        self.assertEqual(failure.exception.code, "device_disconnected")

    def test_last_seen_writes_are_throttled_across_workers(self):
        approved = self.assistant_pair()
        self.now[0] += 301
        self.first.read(approved["deviceToken"])  # one refresh write
        before = self.db.writes
        for _ in range(20):
            self.now[0] += 10  # 200 s: inside the 5 minute throttle
            self.second.read(approved["deviceToken"])
            self.first.read(approved["deviceToken"])
        self.assertEqual(self.db.writes, before)
        self.now[0] += 120
        self.second.read(approved["deviceToken"])
        self.assertEqual(self.db.writes, before + 1)

    def test_owner_notes_rename_and_per_device_revoke_pass_through(self):
        first = self.assistant_pair()
        second = self.assistant_pair()
        identifier = "9f8a3b8e-2c1d-4d5e-9f6a-0b1c2d3e4f50"
        self.second.assistant_save(first["deviceToken"], identifier, "Locker", "4812")
        listed = self.adapter().owner_saved(self.owner)
        self.assertEqual([(note["id"], note["savedAt"]) for note in listed["saved"]], [(identifier, self.now[0])])
        self.assertEqual(self.first.owner_saved_delete(self.owner, identifier)["saved"], [])
        self.assertEqual(len(self.second.owner_saved_restore(self.owner, identifier)["saved"]), 1)
        self.assertEqual(self.first.rename_device(self.owner, second["deviceId"], "Spare")["device"]["name"], "Spare")
        self.assertEqual(self.second.revoke(self.owner, first["deviceId"])["revoked"], 1)
        devices = self.adapter().attach(self.owner)["devices"]
        self.assertEqual([(item["id"], item.get("name")) for item in devices], [(second["deviceId"], "Spare")])
        self.assertEqual(len(self.first.owner_saved(self.owner)["saved"]), 1)  # notes stay
        before = self.db.reads
        for operation in (lambda: self.first.owner_saved("bad"), lambda: self.first.owner_saved_delete(self.owner, "x"),
                          lambda: self.first.revoke(self.owner, "../"), lambda: self.first.rename_device(self.owner, second["deviceId"], "x" * 41),
                          lambda: self.first.approve("a" * 43, True, 7)):
            with self.assertRaises(PairingError):
                operation()
        self.assertEqual(self.db.reads, before)  # refused before any Firestore read

    def test_device_unpair_and_revoked_keys_pass_through(self):
        # Review fix: a device forgets itself (POST /api/device/unpair); revokes report the removed
        # devices' hashed tokens to the server (to hang up their calls), never to a client.
        first, _ = self.pair()
        second, _ = self.pair()
        keys = []
        self.assertEqual(self.second.unpair(first["deviceToken"], revoked_keys=keys), {"revoked": 1})
        self.assertEqual(keys, [hashlib.sha256(first["deviceToken"].encode()).hexdigest()])
        with self.assertRaises(PairingError) as raised:
            self.first.read(first["deviceToken"])
        self.assertEqual(raised.exception.code, "device_disconnected")
        self.assertEqual([item["id"] for item in self.adapter().attach(self.owner)["devices"]], [second["deviceId"]])
        keys = []
        self.assertEqual(self.first.revoke(self.owner, revoked_keys=keys)["revoked"], 1)
        self.assertEqual(keys, [hashlib.sha256(second["deviceToken"].encode()).hexdigest()])
        before = self.db.reads
        with self.assertRaises(PairingError):
            self.first.unpair("bad")
        self.assertEqual(self.db.reads, before)

    def test_old_firestore_snapshot_without_new_fields_restores(self):
        approved = self.assistant_pair()
        identifier = "af8a3b8e-2c1d-4d5e-9f6a-0b1c2d3e4f50"
        self.first.assistant_save(approved["deviceToken"], identifier, "Old", "note")
        key = next(iter(self.db.data))
        snapshot = json.loads(self.db.data[key]["payload"])
        for device in snapshot["devices"].values():
            device.pop("lastSeen"); device.pop("name")
            device["expires"] = device["pairedAt"] + 86400
        for owner in snapshot["owners"].values():
            for note in owner["saved"].values():
                note.pop("savedAt", None)
        self.db.data[key] = {"schema": 1, "payload": json.dumps(snapshot, separators=(",", ":"), sort_keys=True).encode()}
        self.assertEqual(self.adapter().owner_saved(self.owner)["saved"][0]["savedAt"], None)
        self.now[0] += 600
        self.second.read(approved["deviceToken"])
        (device,) = self.first.attach(self.owner)["devices"]
        self.assertEqual(device["expiresAt"], self.now[0] + PairingRelay.DEVICE_IDLE_TTL)


class HostedHTTPTests(unittest.TestCase):
    def setUp(self):
        self.backend = Mock()
        self.backend.config = Config()
        self.now = [1000.0]
        self.code = "test-access-code-" + "a" * 32
        self.owner = secrets.token_urlsafe(32)
        self.server = AsterServer(port=0, backend=self.backend, hosted=True,
                                  allowed_origins=["https://aster.test", "https://aster-fixture.web.app", "https://aster-fixture.firebaseapp.com"],
                                  allowed_hosts=["backend.run.app", "aster-api-fixture-nw.a.run.app"], owner_setup_code=self.code,
                                  pairing=PairingRelay(), clock=lambda: self.now[0])
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.headers = {"Host": "backend.run.app", "Origin": "https://aster.test", "Content-Type": "application/json"}

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(2)

    def request(self, method, path, payload=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
        connection.request(method, path, body=json.dumps(payload) if payload is not None else None,
                           headers=self.headers if headers is None else headers)
        response = connection.getresponse()
        status, raw = response.status, response.read()
        connection.close()
        return status, json.loads(raw)

    def unlock(self, owner=None):
        status, data = self.request("POST", "/api/auth/session", {"code": self.code, "owner": owner or self.owner})
        self.assertEqual(status, 200)
        self.assertEqual(data["expiresIn"], CompanionAccess.TTL)
        return {**self.headers, "X-Aster-Token": data["token"], "X-Aster-Owner": owner or self.owner}

    def test_public_status_never_bootstraps_authority_and_does_not_echo_secrets(self):
        status, data = self.request("GET", "/api/status")
        self.assertEqual(status, 200)
        self.assertTrue(data["authorizationRequired"])
        self.assertFalse(data["authorized"])
        self.assertNotIn("token", data)
        for secret in (self.server.token, self.code, self.owner):
            self.assertNotIn(secret, json.dumps(data))
        authorized = self.unlock()
        self.assertTrue(self.request("GET", "/api/status", headers=authorized)[1]["authorized"])
        self.assertNotIn("token", self.request("GET", "/api/status", headers=authorized)[1])

    def test_every_companion_endpoint_denies_missing_auth_before_backend_call(self):
        for path in ("/api/ask", "/api/ask/stream", "/api/transcribe", "/api/transcribe/segment",
                     "/api/meeting-brief", "/api/tool/calculate", "/api/pair/owner",
                     "/api/pair/publish", "/api/pair/claim", "/api/pair/ack", "/api/pair/revoke"):
            status, error = self.request("POST", path, {}, self.headers)
            self.assertEqual(status, 401, path)
            self.assertEqual(error["error"]["code"], "auth_required")
        self.assertEqual(self.request("GET", "/api/pair/commands")[0], 401)
        # The owner saved-note and device routes (BIG_ROUND_PLAN section 2 (5)) need the same session.
        for path, body in (("/api/pair/saved/delete", {"id": "9f8a3b8e-2c1d-4d5e-9f6a-0b1c2d3e4f50"}),
                           ("/api/pair/saved/restore", {"id": "9f8a3b8e-2c1d-4d5e-9f6a-0b1c2d3e4f50"}),
                           ("/api/pair/device/name", {"id": "abcdefgh12345678", "name": "x"}),
                           ("/api/pair/revoke", {"id": "abcdefgh12345678"})):
            status, error = self.request("POST", path, body, self.headers)
            self.assertEqual((status, error["error"]["code"]), (401, "auth_required"), path)
        self.assertEqual(self.request("GET", "/api/pair/saved")[1]["error"]["code"], "auth_required")
        authorized = self.unlock()
        self.assertEqual(self.request("GET", "/api/pair/saved", headers={**authorized, "X-Aster-Owner": secrets.token_urlsafe(32)})[0], 401)
        self.assertEqual(self.request("GET", "/api/pair/saved", headers={**authorized, "X-Aster-Device": "d" * 43})[1]["error"]["code"], "owner_scope")
        self.request("POST", "/api/pair/owner", {"display": {}}, authorized)
        status, listed = self.request("GET", "/api/pair/saved", headers=authorized)
        self.assertEqual((status, listed), (200, {"saved": [], "limit": 5, "version": 0}))
        self.backend.ask.assert_not_called()
        self.backend.stream_ask.assert_not_called()
        self.backend.transcribe.assert_not_called()
        self.backend.meeting_brief.assert_not_called()

    def test_workspace_scope_device_scope_and_altered_expired_tokens(self):
        authorized = self.unlock()
        mismatch = {**authorized, "X-Aster-Owner": secrets.token_urlsafe(32)}
        for path in ("/api/pair/owner", "/api/ask", "/api/tool/calculate"):
            self.assertEqual(self.request("POST", path, {}, mismatch)[0], 401, path)
            self.assertEqual(self.request("POST", path, {}, {**authorized, "X-Aster-Device": "d" * 43})[0], 403, path)
        self.assertEqual(self.request("POST", "/api/auth/session", {"code": self.code, "owner": self.owner}, {**authorized, "X-Aster-Device": "d" * 43})[0], 403)
        status, calculated = self.request("POST", "/api/tool/calculate", {"expression": "2+3"}, authorized)
        self.assertEqual(status, 200)
        self.assertEqual(calculated["result"], 5)
        for token in (authorized["X-Aster-Token"] + ".extra", "x" + authorized["X-Aster-Token"], self.server.token):
            self.assertEqual(self.request("POST", "/api/ask", {}, {**authorized, "X-Aster-Token": token})[0], 401)
        self.now[0] += CompanionAccess.TTL
        self.assertEqual(self.request("POST", "/api/ask", {}, authorized)[0], 401)
        self.assertFalse(self.request("GET", "/api/status", headers=authorized)[1]["authorized"])

    def test_host_origin_and_forwarded_spoofing_and_readiness(self):
        for changed in ({"Host": "evil.test", "X-Forwarded-Host": "backend.run.app"},
                        {"Origin": "https://evil.test"}, {"Origin": "http://aster.test", "X-Forwarded-Proto": "https"},
                        {"Sec-Fetch-Site": "cross-site"}):
            self.assertEqual(self.request("POST", "/api/pair/start", {}, {**self.headers, **changed})[0], 403)
        self.assertEqual(self.request("POST", "/api/pair/start", {}, {**self.headers, "Host": "aster.test"})[0], 200)
        self.assertEqual(self.request("GET", "/healthz", headers={"Host": "readiness-internal"}), (200, {"status": "ready"}))

    def test_firebase_release_alias_requires_exact_tag_shape_and_configured_service(self):
        alias = "fh-ebbbd021f10d9472---aster-api-fixture-nw.a.run.app"
        for host in (alias, alias.upper()):  # DNS Host names are case-insensitive.
            self.assertEqual(self.request("GET", "/api/status", headers={**self.headers, "Host": host})[0], 200)
        bad_hosts = ("fh-ebbbd021f10d947---aster-api-fixture-nw.a.run.app",
                     "fh-ebbbd021f10d94720---aster-api-fixture-nw.a.run.app",
                     "fh-qbbbd021f10d9472---aster-api-fixture-nw.a.run.app",
                     "tag-ebbbd021f10d9472---aster-api-fixture-nw.a.run.app",
                     "fh-ebbbd021f10d9472--aster-api-fixture-nw.a.run.app",
                     "fh-ebbbd021f10d9472---another-api-fixture-nw.a.run.app",
                     "fh-ebbbd021f10d9472---sub.aster-api-fixture-nw.a.run.app",
                     alias + ".evil.test", alias + ":443", alias + ":8080",
                     "fh-ebbbd021f10d9472---backend.run.app", alias + "\n")
        for host in bad_hosts:
            self.assertFalse(self.server.accepts_hosted_host(host), host)
            if "\n" not in host:
                self.assertEqual(self.request("GET", "/api/status", headers={**self.headers, "Host": host})[0], 403, host)
        self.assertEqual(self.request("POST", "/api/pair/start", {}, {**self.headers, "Host": alias, "Origin": "https://evil.test"})[0], 403)
        self.assertEqual(self.request("GET", "/api/status", headers={**self.headers, "Host": "evil.test", "X-Forwarded-Host": alias})[0], 403)
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
        connection.putrequest("GET", "/api/status", skip_host=True)
        connection.putheader("Host", alias)
        connection.putheader("Host", alias)
        connection.endheaders()
        response = connection.getresponse()
        self.assertEqual(response.status, 403)
        response.read(); connection.close()

    def test_auth_errors_are_safe_bounded_and_rate_limited(self):
        status, error = self.request("POST", "/api/auth/session", {"code": "wrong-private-code", "owner": self.owner})
        self.assertEqual(status, 401)
        self.assertNotIn("wrong-private-code", json.dumps(error))
        self.assertNotIn(self.code, json.dumps(error))
        for _ in range(11):
            self.assertEqual(self.request("POST", "/api/auth/session", {"code": "wrong", "owner": self.owner})[0], 401)
        self.assertEqual(self.request("POST", "/api/auth/session", {"code": self.code, "owner": self.owner})[0], 429)

    def test_duplicate_auth_host_or_origin_headers_are_rejected(self):
        authorized = self.unlock()
        for duplicate in ("Host", "Origin", "X-Aster-Token", "X-Aster-Owner"):
            connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
            connection.putrequest("POST", "/api/ask", skip_host=True)
            for name, value in authorized.items():
                connection.putheader(name, value)
                if name == duplicate:
                    connection.putheader(name, value)
            connection.putheader("Content-Length", "2")
            connection.endheaders(b"{}")
            response = connection.getresponse()
            self.assertIn(response.status, (401, 403), duplicate)
            response.read(); connection.close()

    def test_public_relay_budget_stops_requests_before_storage_access(self):
        relay = Mock()
        self.server.pairing = relay
        self.server._public_pair_times.extend([time.monotonic()] * 360)
        for method, path, payload in (("POST", "/api/pair/poll", {"secret": "s" * 43}),
                                      ("POST", "/api/pair/approve", {"secret": "s" * 43, "approved": True}),
                                      ("POST", "/api/device/command", {"command": "select", "version": 0, "commandId": "normal-command"}),
                                      ("GET", "/api/device/state", None)):
            status, error = self.request(method, path, payload, {**self.headers, "X-Aster-Device": "d" * 43})
            self.assertEqual(status, 429)
            self.assertEqual(error["error"]["code"], "pair_rate_limited")
        self.assertFalse(relay.mock_calls)

    def test_stream_preflight_allows_only_exact_firebase_origin_post_and_scoped_headers(self):
        def preflight(changed=None, path="/api/ask/stream"):
            headers = {**self.headers, "Origin": "https://aster-fixture.web.app", "Sec-Fetch-Site": "cross-site",
                       "Access-Control-Request-Method": "POST",
                       "Access-Control-Request-Headers": "content-type, x-aster-token, x-aster-owner"}
            headers.update(changed or {})
            connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
            connection.request("OPTIONS", path, headers=headers)
            response = connection.getresponse()
            result = response.status, dict(response.getheaders()), response.read()
            connection.close()
            return result
        for origin in ("https://aster-fixture.web.app", "https://aster-fixture.firebaseapp.com"):
            status, headers, body = preflight({"Origin": origin})
            self.assertEqual(status, 204)
            self.assertEqual(body, b"")
            self.assertEqual(headers["Access-Control-Allow-Origin"], origin)
            self.assertEqual(headers["Access-Control-Allow-Methods"], "POST")
            self.assertEqual(set(headers["Access-Control-Allow-Headers"].lower().split(", ")),
                             {"content-type", "x-aster-token", "x-aster-owner"})
            self.assertEqual(headers["Access-Control-Max-Age"], "600")
            self.assertIn("Origin", headers["Vary"])
            self.assertNotIn("Access-Control-Allow-Credentials", headers)
        for changed in ({"Origin": "https://evil.web.app"}, {"Origin": "https://aster.test"},
                        {"Origin": "http://aster-fixture.web.app"}, {"Access-Control-Request-Method": "GET"},
                        {"Access-Control-Request-Method": "post"}, {"Access-Control-Request-Headers": "x-aster-device"},
                        {"Access-Control-Request-Headers": "authorization"}, {"Access-Control-Request-Headers": "cookie"},
                        {"Access-Control-Request-Headers": "content-type,content-type"},
                        {"Access-Control-Request-Headers": "x-unknown-" + "x" * 150}):
            self.assertEqual(preflight(changed)[0], 403, changed)
        self.assertNotIn("Access-Control-Allow-Origin", preflight({"Origin": "https://evil.web.app"})[1])
        status, headers, _ = preflight(path="/api/ask")
        self.assertEqual(status, 405)
        self.assertNotIn("Access-Control-Allow-Origin", headers)
        self.backend.stream_ask.assert_not_called()

    def test_cross_site_stream_keeps_auth_device_scope_and_every_other_api_closed(self):
        origin = "https://aster-fixture.web.app"
        authorized = self.unlock()
        headers = {**authorized, "Origin": origin, "Sec-Fetch-Site": "cross-site"}
        self.backend.stream_ask.return_value = iter([{"type": "status", "stage": "thinking"},
                                                   {"type": "done", "answer": "Fictional test answer"}])
        def stream_request(request_headers, method="POST", path="/api/ask/stream"):
            connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
            connection.request(method, path, body="{}" if method == "POST" else None, headers=request_headers)
            response = connection.getresponse()
            result = response.status, dict(response.getheaders()), response.read()
            connection.close()
            return result
        status, response_headers, raw = stream_request(headers)
        self.assertEqual(status, 200)
        self.assertIn(b"event: done", raw)
        self.assertEqual(response_headers["Access-Control-Allow-Origin"], origin)
        self.assertIn("Origin", response_headers["Vary"])
        self.assertNotIn("Access-Control-Allow-Credentials", response_headers)
        status, response_headers, raw = stream_request({**self.headers, "Origin": origin, "Sec-Fetch-Site": "cross-site"})
        self.assertEqual(status, 401)
        self.assertEqual(json.loads(raw)["error"]["code"], "auth_required")
        self.assertEqual(response_headers["Access-Control-Allow-Origin"], origin)
        self.assertEqual(set(response_headers["Vary"].split(", ")), {"Accept-Encoding", "Origin"})
        self.assertEqual(stream_request({**headers, "X-Aster-Device": "d" * 43})[0], 403)
        self.assertEqual(stream_request({**headers, "X-Aster-Owner": secrets.token_urlsafe(32)})[0], 401)
        for changed in ({"Origin": "https://evil.web.app"}, {"Origin": "https://aster.test"}, {"Sec-Fetch-Site": "same-site"}):
            status, response_headers, _ = stream_request({**headers, **changed})
            self.assertEqual(status, 403)
            if changed.get("Origin"):
                self.assertNotIn("Access-Control-Allow-Origin", response_headers)
        for method, path in (("GET", "/api/ask/stream"), ("POST", "/api/ask"), ("POST", "/api/pair/start"), ("GET", "/api/status")):
            status, response_headers, _ = stream_request(headers, method, path)
            self.assertEqual(status, 403, path)
            self.assertNotIn("Access-Control-Allow-Origin", response_headers)
        self.assertEqual(self.backend.stream_ask.call_count, 1)

    def test_stream_preflight_rejects_missing_and_duplicate_origin_or_preflight_fields(self):
        common = {"Host": "backend.run.app", "Origin": "https://aster-fixture.web.app", "Sec-Fetch-Site": "cross-site",
                  "Access-Control-Request-Method": "POST", "Access-Control-Request-Headers": "content-type,x-aster-token"}
        for field in ("Origin", "Access-Control-Request-Method", "Access-Control-Request-Headers"):
            connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
            connection.putrequest("OPTIONS", "/api/ask/stream", skip_host=True)
            for name, value in common.items():
                connection.putheader(name, value)
                if name == field:
                    connection.putheader(name, value)
            connection.endheaders()
            response = connection.getresponse()
            self.assertEqual(response.status, 403, field)
            response.read(); connection.close()
        missing = {name: value for name, value in common.items() if name != "Origin"}
        self.assertEqual(self.request("OPTIONS", "/api/ask/stream", headers=missing)[0], 403)

    def test_stream_json_errors_keep_gzip_and_origin_variation_together(self):
        authorized = self.unlock()
        self.backend.stream_ask.side_effect = BackendError("fictional_error", "Fictional test failure. " * 40, 503)
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
        connection.request("POST", "/api/ask/stream", body="{}", headers={**authorized, "Origin": "https://aster-fixture.web.app",
                           "Sec-Fetch-Site": "cross-site", "Accept-Encoding": "gzip"})
        response = connection.getresponse()
        self.assertEqual(response.status, 503)
        self.assertEqual(response.getheader("Content-Encoding"), "gzip")
        self.assertEqual(set(response.getheader("Vary").split(", ")), {"Accept-Encoding", "Origin"})
        self.assertEqual(response.getheader("Access-Control-Allow-Origin"), "https://aster-fixture.web.app")
        response.read(); connection.close()


class HostedConfigurationTests(unittest.TestCase):
    def test_session_survives_restart_and_setup_code_rotation_revokes_it(self):
        owner = secrets.token_urlsafe(32)
        access = CompanionAccess("a" * 43, clock=lambda: 1000)
        token = access.issue("a" * 43, owner)["token"]
        self.assertTrue(CompanionAccess("a" * 43, clock=lambda: 1001).verify(token, owner))
        self.assertFalse(CompanionAccess("b" * 43, clock=lambda: 1001).verify(token, owner))
        self.assertFalse(access.verify(token, secrets.token_urlsafe(32)))

    def test_hosted_configuration_requires_https_secret_and_durable_store(self):
        for origins in ([], ["http://aster.test"], ["https://aster.test/path"], ["https://user:password@aster.test"], ["https://aster.test?key=private"]):
            with self.assertRaises(ValueError):
                hosted_origins(origins)
        with self.assertRaises(ValueError):
            AsterServer(port=0, host="0.0.0.0")
        with self.assertRaises(ValueError):
            AsterServer(port=0, hosted=True, allowed_origins=["https://aster.test"], owner_setup_code="a" * 43)
        relay_factory = Mock()
        with self.assertRaises(ValueError):
            create_server({"ASTER_FIRESTORE_PROJECT": "aster-project", "ASTER_ALLOWED_ORIGINS": "https://aster.test"}, relay_factory)
        relay_factory.assert_not_called()

    def test_cloud_runtime_sets_fifty_second_total_ai_budget(self):
        environment = {"ASTER_FIRESTORE_PROJECT": "aster-project", "ASTER_ALLOWED_ORIGINS": "https://aster.test",
                       "ASTER_OWNER_SETUP_CODE": "a" * 43}
        with patch("run_cloud.load_config", return_value=Config()), patch("run_cloud.AsterServer") as constructor:
            create_server(environment, relay_factory=Mock())
        self.assertEqual(constructor.call_args.args[2].max_total_seconds, 50)


def completed_answer(text="Complete answer"):
    return {"status": "completed", "output": [{"type": "message", "content": [{"type": "output_text", "text": text}]}]}


class BackendClock:
    """Stands in for ai_backend's `time` module (patch.object(ai_backend, "time", clock)): a monotonic clock that only
    the test moves, so a deadline test never depends on how busy the machine is. Everything else is the real module."""

    def __init__(self, start=1000.0):
        self._now = start
        self._lock = threading.Lock()

    def monotonic(self):
        with self._lock:
            return self._now

    def advance(self, seconds):
        with self._lock:
            self._now += seconds

    def __getattr__(self, name):
        return getattr(time, name)


class StalledBody:
    def __init__(self, raw):
        self.raw = raw
        self.closed = threading.Event()

    def read(self, limit):
        self.closed.wait(1)
        return self.raw

    def close(self):
        self.closed.set()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


class HostedDeadlineTests(unittest.TestCase):
    def test_hosted_and_local_total_budgets_and_invalid_values(self):
        local = OpenAIBackend(Config("fake"))
        hosted = OpenAIBackend(Config("fake"), max_total_seconds=50)
        for budget in (90, 150, 95):
            self.assertEqual(local._deadline(100, budget), 100 + budget)
            self.assertEqual(hosted._deadline(100, budget), 150)
        self.assertEqual(hosted._deadline(100, 30), 130)
        for value in (0, -1, True, float("nan"), float("inf"), "50"):
            with self.assertRaises(ValueError):
                OpenAIBackend(Config("fake"), max_total_seconds=value)

    def test_total_deadline_covers_tool_rounds_and_json_response_path(self):
        # Each upstream round takes 45 ms on the backend's clock, a hand-moved one: with real sleeps a busy machine let
        # the first round alone overrun the 75 ms budget, so the tool round was never reached.
        clock = BackendClock()

        class DelayedOpener:
            def __init__(self):
                self.calls = []
                self.responses = []

            def open(self, request, timeout):
                self.calls.append(timeout)
                clock.advance(.045)
                response = ({"status": "completed", "output": [{"type": "function_call", "name": "calculate", "call_id": "one",
                             "arguments": '{"expression":"2+3"}'}]} if len(self.calls) == 1 else completed_answer())
                self.responses.append(io.BytesIO(json.dumps(response).encode()))
                return self.responses[-1]
        opener = DelayedOpener()
        backend = OpenAIBackend(Config("fake"), opener, max_total_seconds=.075)
        with patch.object(ai_backend, "time", clock):
            with self.assertRaises(BackendError) as failure:
                backend.ask({"question": "What is two plus three?", "speed": "thorough"})
        self.assertEqual(failure.exception.code, "upstream_timeout")
        self.assertEqual(len(opener.calls), 2)
        self.assertLess(opener.calls[1], .05)
        # The late second response is closed: at once, or by the open thread when it finds its request abandoned.
        late, deadline = opener.responses[1], time.monotonic() + 10
        while not late.closed and time.monotonic() < deadline:
            time.sleep(.005)
        self.assertTrue(late.closed)

    def test_stalled_network_open_is_bounded_and_late_response_closes(self):
        released = threading.Event()
        returned = threading.Event()
        response = io.BytesIO(json.dumps(completed_answer()).encode())
        def open_response(*args, **kwargs):
            released.wait(1)
            returned.set()
            return response
        backend = OpenAIBackend(Config("fake"), Mock(open=open_response), max_total_seconds=.05)
        started = time.monotonic()
        try:
            with self.assertRaises(BackendError) as failure:
                backend.ask({"question": "A bounded request"})
            self.assertEqual(failure.exception.code, "upstream_timeout")
            self.assertLess(time.monotonic() - started, .25)
        finally:
            released.set()
        self.assertTrue(returned.wait(.5))
        for _ in range(20):
            if response.closed:
                break
            time.sleep(.005)
        self.assertTrue(response.closed)

    def test_meeting_and_both_audio_paths_interrupt_stalled_bodies_without_success(self):
        for operation, raw in ((lambda backend: backend.meeting_brief({"context": "We agreed to draft the controls."}),
                                 json.dumps(completed_answer('{"items":[]}')).encode()),
                                (lambda backend: backend.transcribe(b"fake-audio", "audio/webm"), b'{"text":"late transcript"}'),
                                (lambda backend: backend.transcribe_segment(b"fake-audio", "audio/webm", "segment-1"), b'{"text":"late segment"}')):
            response = StalledBody(raw)
            backend = OpenAIBackend(Config("fake"), Mock(open=Mock(return_value=response)), max_total_seconds=.05)
            with self.assertRaises(BackendError) as failure:
                operation(backend)
            self.assertEqual(failure.exception.code, "upstream_timeout")
            self.assertTrue(response.closed.is_set())

    def test_stream_timeout_never_emits_done_for_partial_answer(self):
        class PartialStream(StalledBody):
            def __init__(self):
                super().__init__(b"")
                self.prefix = io.BytesIO(b'data: {"type":"response.output_text.delta","delta":"Partial text"}\n\n')

            def readline(self, limit):
                line = self.prefix.readline(limit)
                if line:
                    return line
                self.closed.wait(1)
                return b""
        response = PartialStream()
        backend = OpenAIBackend(Config("fake"), Mock(open=Mock(return_value=response)), max_total_seconds=.05)
        events = backend.stream_ask({"question": "A bounded stream", "speed": "thorough"})
        received = []
        with self.assertRaises(BackendError) as failure:
            for event in events:
                received.append(event)
        self.assertEqual(failure.exception.code, "upstream_timeout")
        self.assertTrue(any(event["type"] == "delta" for event in received))
        self.assertFalse(any(event["type"] == "done" for event in received))
        self.assertTrue(response.closed.is_set())


if __name__ == "__main__":
    unittest.main()
