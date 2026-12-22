"""Tests for aster_bridge.state: state.json (cloud-bridge P15). Every file goes into a temporary folder."""

from __future__ import annotations

import json
import os
import stat
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest import mock

from aster_bridge import state as state_module
from aster_bridge.state import BridgeState, StateError

from . import wire_fixture

TOKEN = "synthetic-bridge-token-for-tests-only-00000"


def event(number, kind, job="j_3f9a2c7b1d4e5f60"):
    return {"id": str(uuid.UUID(int=number, version=4)), "jobId": job, "type": kind,
            "bridgeAt": "2026-10-24T08:12:09.300Z", "body": {"n": number}}


def mode(path):
    return stat.S_IMODE(os.stat(path).st_mode)


class BridgeStateTests(unittest.TestCase):
    maxDiff = None

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)

    def test_state_atomic_write_0600_and_outbox_cap_500(self):
        path = self.dir / "aster-bridge" / "state.json"
        state = BridgeState.load(path)
        state.token = TOKEN
        state.bridge_id = "b_1a2b3c4d5e6f"
        old = os.umask(0)
        try:
            state.save()
        finally:
            os.umask(old)
        self.assertEqual(mode(path), 0o600, "only the bridge user can read the token")
        self.assertEqual(mode(path.parent), 0o700)
        os.chmod(path, 0o644)
        state.save()
        self.assertEqual(mode(path), 0o600, "a loose file comes back 0600")

        # a write that fails part-way leaves the old file whole and no temp file behind
        before = path.read_bytes()
        state.inbox_cursor = 99
        for target in ("fsync", "replace"):
            with self.subTest(failing=target):
                with mock.patch.object(state_module.os, target, side_effect=OSError("synthetic failure")):
                    with self.assertRaises(OSError):
                        state.save()
                self.assertEqual(path.read_bytes(), before)
                self.assertEqual(os.listdir(path.parent), ["state.json"])
        state.save()
        self.assertEqual(BridgeState.load(path).inbox_cursor, 99, "a later save works")

        # the outbox keeps 500 events and drops the oldest progress first, in order
        self.assertEqual(state_module.OUTBOX_MAX, 500)
        events = [event(1, "started")]
        for number in range(2, 602):
            events.append(event(number, "progress"))
            if number % 60 == 0:
                events.append(event(1000 + number, "log"))
        events.append(event(5000, "result"))
        dropped = []
        for item in events:
            dropped.extend(state.enqueue(item))
        self.assertEqual(len(state.outbox), 500)
        progress = [item for item in events if item["type"] == "progress"]
        self.assertEqual(dropped, progress[:len(events) - 500], "the oldest progress went first")
        self.assertEqual(state.outbox, [item for item in events if item not in dropped], "order is kept")
        self.assertEqual({item["type"] for item in state.outbox}, {"started", "progress", "log", "result"})

        # with no progress left the oldest log goes, and with no log either the oldest event
        logs = BridgeState(self.dir / "logs.json")
        for number in range(500):
            logs.enqueue(event(10000 + number, "log"))
        self.assertEqual(logs.enqueue(event(20000, "result")), [event(10000, "log")])
        self.assertEqual(logs.outbox[-1], event(20000, "result"))
        results = BridgeState(self.dir / "results.json")
        for number in range(500):
            results.enqueue(event(30000 + number, "result"))
        self.assertEqual(results.enqueue(event(40000, "failed")), [event(30000, "result")])

        state.save()
        self.assertEqual(BridgeState.load(path).outbox, state.outbox)

    def test_every_field_survives_a_restart(self):
        path = self.dir / "state.json"
        state = BridgeState.load(path)
        self.assertEqual((state.token, state.bridge_id, state.name, state.inbox_cursor, state.halted,
                          state.halt_paused_cron, state.jobs, state.outbox), (None, None, None, 0, False, [], {}, []))
        state.token = TOKEN
        state.bridge_id = "b_1a2b3c4d5e6f"
        state.name = "aster-machine"
        state.inbox_cursor = 16
        state.halted = True
        state.halt_paused_cron = ["cron-1"]
        state.jobs["j_3f9a2c7b1d4e5f60"] = {"no": 1, "kind": "prices", "label": "Flights WAW"}
        state.enqueue(event(1, "started"))
        state.save()
        again = BridgeState.load(path)
        self.assertEqual(again.to_json(), state.to_json())
        self.assertEqual(again.jobs, {"j_3f9a2c7b1d4e5f60": {"no": 1, "kind": "prices", "label": "Flights WAW"}})
        saved = json.loads(path.read_text(encoding="utf-8"))
        self.assertEqual(saved["version"], state_module.STATE_VERSION)
        self.assertEqual(saved["haltPausedCron"], ["cron-1"])

        # keys this bridge does not know are kept for the bridge that wrote them
        saved["laterKey"] = {"x": 1}
        path.write_text(json.dumps(saved), encoding="utf-8")
        later = BridgeState.load(path)
        later.save()
        self.assertEqual(json.loads(path.read_text(encoding="utf-8"))["laterKey"], {"x": 1})

        # forgetting the pairing keeps the halt and the cron jobs a stop paused (OpenClaw's own state)
        later.forget_pairing()
        self.assertEqual((later.token, later.bridge_id, later.name, later.inbox_cursor, later.jobs, later.outbox),
                         (None, None, None, 0, {}, []))
        self.assertEqual((later.halted, later.halt_paused_cron), (True, ["cron-1"]))

    def test_unreadable_state_is_refused_without_its_contents(self):
        path = self.dir / "state.json"
        for text in ('{"version": 1, "token": "' + TOKEN + '", ', json.dumps({"version": 2}), json.dumps([1, 2]),
                     json.dumps({"version": 1, "inboxCursor": "16"}),
                     json.dumps({"version": 1, "outbox": [{"id": "x"}]}),
                     json.dumps({"version": 1, "token": 5}), json.dumps({"version": 1, "jobs": {"j_1": "x"}})):
            with self.subTest(text=text[:40]):
                path.write_text(text, encoding="utf-8")
                with self.assertRaises(StateError) as raised:
                    BridgeState.load(path)
                self.assertIn(str(path), str(raised.exception))
                self.assertNotIn(TOKEN, str(raised.exception))

    def test_outbox_batches_and_acknowledgements(self):
        state = BridgeState(self.dir / "state.json")
        items = [event(number, "progress") for number in range(1, 46)]
        for item in items:
            state.enqueue(item)
        self.assertEqual(state.outbox_batch(), items[:20])
        self.assertEqual(state.outbox_batch(5), items[:5])
        self.assertEqual(state.acknowledge([items[0]["id"], items[3]["id"], "not-an-event-id"]), 2)
        self.assertEqual(state.outbox_batch(3), [items[1], items[2], items[4]])
        for bad in ({"id": "x"}, dict(event(1, "progress"), id="not-a-uuid"), dict(event(1, "progress"), body=[]),
                    dict(event(1, "progress"), type="")):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                state.enqueue(bad)
        limits = wire_fixture()["limits"]
        self.assertEqual((state_module.OUTBOX_MAX, state_module.OUTBOX_BATCH),
                         (limits["bridge"]["outboxMax"], limits["bodies"]["bridgeEvents"]))


if __name__ == "__main__":
    unittest.main()
