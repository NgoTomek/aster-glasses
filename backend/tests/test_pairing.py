import concurrent.futures
import json
import pathlib
import sys
import threading
import time
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from pairing import PairingError, PairingRelay, sanitize_display


OWNER_A = "workspace_A_" + "a" * 32
OWNER_B = "workspace_B_" + "b" * 32
CARD = {"kind": "reading", "label": "Next step", "copy": "Jordan will sketch the controls.",
        "detail": "Jordan · Friday", "source": "Fictional meeting", "page": 0, "total": 2,
        "selectLabel": "Actions", "selectDisabled": False, "previousDisabled": True,
        "nextDisabled": False}


class PairingTests(unittest.TestCase):
    def setUp(self):
        self.now = 1000
        self.relay = PairingRelay(clock=lambda: self.now)
        self.relay.attach(OWNER_A)
        self.relay.attach(OWNER_B)

    def error(self, code, callback):
        with self.assertRaises(PairingError) as caught:
            callback()
        self.assertEqual(caught.exception.code, code)
        self.assertNotIn(OWNER_A, json.dumps(caught.exception.to_dict()))
        return caught.exception

    def pair(self, owner=OWNER_A):
        pending = self.relay.start()
        self.relay.claim(owner, pending["code"])
        return self.relay.approve(pending["pairSecret"], True)

    def ready(self, owner=OWNER_A):
        device = self.pair(owner)
        self.relay.publish(owner, CARD, 0)
        return device["deviceToken"]

    def enqueue(self, token, command="select", version=1, identifier="command_0001"):
        return self.relay.enqueue(token, command, version, identifier)

    def test_account_free_pairing_is_single_use_and_scoped(self):
        pending = self.relay.start()
        self.assertRegex(pending["code"], r"^[0-9]{6}$")
        self.assertEqual(self.relay.poll(pending["pairSecret"])["status"], "waiting")
        self.relay.claim(OWNER_A, pending["code"])
        self.error("code_unavailable", lambda: self.relay.claim(OWNER_B, pending["code"]))
        self.assertEqual(self.relay.poll(pending["pairSecret"])["status"], "awaitingApproval")
        paired = self.relay.approve(pending["pairSecret"], True)
        self.assertEqual(paired["sessionId"], self.relay.attach(OWNER_A)["sessionId"])
        self.assertNotEqual(paired["sessionId"], self.relay.attach(OWNER_B)["sessionId"])
        self.assertEqual(self.relay.poll(pending["pairSecret"]), paired)
        self.assertEqual(len(self.relay.attach(OWNER_A)["devices"]), 1)
        self.assertEqual(self.relay.attach(OWNER_B)["devices"], [])

    def test_pair_secret_and_credentials_are_hashed_not_kept(self):
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])
        token = self.relay.approve(pending["pairSecret"], True)["deviceToken"]
        internals = repr((self.relay._owners, self.relay._pending, self.relay._devices, self.relay._receipts))
        for credential in (OWNER_A, OWNER_B, pending["pairSecret"], token):
            self.assertNotIn(credential, internals)

    def test_code_claim_race_has_one_winner(self):
        pending = self.relay.start()
        barrier = threading.Barrier(2)
        def claim(owner):
            barrier.wait()
            try:
                return owner, self.relay.claim(owner, pending["code"])
            except PairingError as error:
                return owner, error.code
        with concurrent.futures.ThreadPoolExecutor(2) as executor:
            results = list(executor.map(claim, (OWNER_A, OWNER_B)))
        successful = [owner for owner, result in results if isinstance(result, dict)]
        self.assertEqual(len(successful), 1)
        paired = self.relay.approve(pending["pairSecret"], True)
        self.assertEqual(paired["sessionId"], self.relay.attach(successful[0])["sessionId"])

    def test_approval_race_issues_one_token_with_idempotent_receipts(self):
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])
        def approve(_):
            try:
                return self.relay.approve(pending["pairSecret"], True)
            except PairingError as error:
                return error.code
        with concurrent.futures.ThreadPoolExecutor(8) as executor:
            results = list(executor.map(approve, range(8)))
        self.assertEqual(sum(isinstance(item, dict) for item in results), 8)
        self.assertEqual(len({item["deviceToken"] for item in results}), 1)
        self.assertEqual(len(self.relay.attach(OWNER_A)["devices"]), 1)

    def test_claim_never_issues_device_access_and_exposes_no_owner_details(self):
        pending = self.relay.start()
        self.assertEqual(pending["expiresIn"], 60)
        self.relay.claim(OWNER_A, pending["code"])
        for _ in range(3):
            state = self.relay.poll(pending["pairSecret"])
            self.assertEqual(state, {"status": "awaitingApproval", "assistant": False, "expiresIn": 60})
            self.assertNotIn("deviceToken", state)
            self.assertNotIn("sessionId", state)
            self.assertNotIn(OWNER_A, json.dumps(state))
        self.assertEqual(self.relay.attach(OWNER_A)["devices"], [])
        self.assertEqual(self.relay._devices, {})

    def test_unclaimed_attempt_requires_phone_claim_before_approval(self):
        pending = self.relay.start()
        self.error("approval_unavailable", lambda: self.relay.approve(pending["pairSecret"], True))
        self.assertEqual(self.relay.poll(pending["pairSecret"])["status"], "waiting")
        self.assertEqual(self.relay._devices, {})

    def test_rejection_cancels_claim_and_is_idempotent_without_access(self):
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])
        rejected = self.relay.approve(pending["pairSecret"], False)
        self.assertEqual(rejected, {"status": "rejected", "requiresNewCode": True})
        self.assertEqual(self.relay.approve(pending["pairSecret"], False), rejected)
        self.assertEqual(self.relay.poll(pending["pairSecret"]), rejected)
        self.error("pairing_finished", lambda: self.relay.approve(pending["pairSecret"], True))
        self.error("code_unavailable", lambda: self.relay.claim(OWNER_B, pending["code"]))
        self.assertEqual(self.relay.attach(OWNER_A)["devices"], [])

    def test_rejection_also_safely_retires_an_unclaimed_code(self):
        pending = self.relay.start()
        self.relay.approve(pending["pairSecret"], False)
        self.error("code_unavailable", lambda: self.relay.claim(OWNER_A, pending["code"]))
        self.assertEqual(self.relay._devices, {})

    def test_expired_claim_cannot_be_approved_or_rejected(self):
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])
        self.now += 59.5
        self.assertEqual(self.relay.poll(pending["pairSecret"])["expiresIn"], 1)
        self.now += 0.5
        for approved in (True, False):
            self.error("pairing_expired", lambda approved=approved: self.relay.approve(pending["pairSecret"], approved))
        self.error("pairing_expired", lambda: self.relay.poll(pending["pairSecret"]))
        self.assertEqual(self.relay._devices, {})

    def test_approval_receipt_recovers_lost_response_with_one_capability(self):
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])
        self.now += 59
        issued = self.relay.approve(pending["pairSecret"], True)
        self.now += 2
        # The code itself has expired, but the decision receipt is recoverable.
        self.assertEqual(self.relay.poll(pending["pairSecret"]), issued)
        self.assertEqual(self.relay.approve(pending["pairSecret"], True), issued)
        self.error("pairing_finished", lambda: self.relay.approve(pending["pairSecret"], False))
        self.assertEqual(len(self.relay.attach(OWNER_A)["devices"]), 1)
        self.now += 58
        self.error("pairing_expired", lambda: self.relay.poll(pending["pairSecret"]))
        self.error("pairing_expired", lambda: self.relay.approve(pending["pairSecret"], True))
        self.assertEqual(len(self.relay.attach(OWNER_A)["devices"]), 1)
        self.assertEqual(self.relay.read(issued["deviceToken"])["connection"], "offline")

    def test_poll_race_while_claimed_does_not_issue_any_device(self):
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])
        with concurrent.futures.ThreadPoolExecutor(8) as executor:
            results = list(executor.map(lambda _: self.relay.poll(pending["pairSecret"]), range(8)))
        self.assertTrue(all(item == {"status": "awaitingApproval", "assistant": False, "expiresIn": 60} for item in results))
        self.assertEqual(self.relay._devices, {})

    def test_approve_reject_race_has_one_immutable_decision(self):
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])
        barrier = threading.Barrier(2)
        def decide(approved):
            barrier.wait()
            try:
                return approved, self.relay.approve(pending["pairSecret"], approved)
            except PairingError as error:
                return approved, error.code
        with concurrent.futures.ThreadPoolExecutor(2) as executor:
            results = list(executor.map(decide, (True, False)))
        winners = [(approved, result) for approved, result in results if isinstance(result, dict)]
        self.assertEqual(len(winners), 1)
        approved, result = winners[0]
        self.assertEqual(len(self.relay.attach(OWNER_A)["devices"]), int(approved))
        self.assertEqual(self.relay.approve(pending["pairSecret"], approved), result)
        self.error("pairing_finished", lambda: self.relay.approve(pending["pairSecret"], not approved))

    def test_invalid_approval_is_rejected_without_consuming_claim(self):
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])
        for value in (None, 0, 1, "true", {}, []):
            self.error("invalid_approval", lambda value=value: self.relay.approve(pending["pairSecret"], value))
        self.assertEqual(self.relay.poll(pending["pairSecret"])["status"], "awaitingApproval")
        self.assertEqual(self.relay._devices, {})

    def test_revoke_invalidates_pending_approval_and_completed_receipt(self):
        waiting = self.relay.start()
        self.relay.claim(OWNER_A, waiting["code"])
        approved = self.relay.start()
        self.relay.claim(OWNER_A, approved["code"])
        issued = self.relay.approve(approved["pairSecret"], True)
        self.relay.revoke(OWNER_A)
        for secret in (waiting["pairSecret"], approved["pairSecret"]):
            self.error("pairing_expired", lambda secret=secret: self.relay.poll(secret))
            self.error("pairing_expired", lambda secret=secret: self.relay.approve(secret, True))
        self.error("device_disconnected", lambda: self.relay.read(issued["deviceToken"]))

    def test_decision_receipts_are_bounded_and_never_reissue_after_eviction(self):
        entries = []
        for _ in range(self.relay.MAX_RECEIPTS + 20):
            pending = self.relay.start()
            self.relay.approve(pending["pairSecret"], False)
            entries.append(pending)
        self.assertEqual(len(self.relay._receipts), self.relay.MAX_RECEIPTS)
        self.assertEqual(self.relay._pending, {})
        self.error("pairing_expired", lambda: self.relay.approve(entries[0]["pairSecret"], True))
        self.assertEqual(self.relay.poll(entries[-1]["pairSecret"])["status"], "rejected")
        self.assertEqual(self.relay._devices, {})

    def test_other_attempt_secret_cannot_approve_claimed_phone(self):
        claimed = self.relay.start()
        other = self.relay.start()
        self.relay.claim(OWNER_A, claimed["code"])
        self.error("approval_unavailable", lambda: self.relay.approve(other["pairSecret"], True))
        self.assertEqual(self.relay.poll(claimed["pairSecret"])["status"], "awaitingApproval")
        self.assertEqual(self.relay._devices, {})

    def test_expired_code_and_secret_never_pair(self):
        pending = self.relay.start()
        self.now += 60
        self.error("code_unavailable", lambda: self.relay.claim(OWNER_A, pending["code"]))
        self.error("pairing_expired", lambda: self.relay.poll(pending["pairSecret"]))

    def test_claimed_code_also_expires_before_token_issue(self):
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])
        self.now += 60
        self.error("pairing_expired", lambda: self.relay.poll(pending["pairSecret"]))
        self.assertEqual(self.relay.attach(OWNER_A)["devices"], [])

    def test_pending_codes_have_a_global_bound_and_can_expire(self):
        for _ in range(20):
            self.relay.start()
        self.error("pairing_busy", self.relay.start)
        self.now += 60
        self.assertEqual(self.relay.start()["expiresIn"], 60)

    def test_owner_count_is_bounded(self):
        for index in range(self.relay.MAX_OWNERS - 2):
            self.relay.attach(f"owner_{index:03d}_" + "x" * 32)
        self.error("pairing_busy", lambda: self.relay.attach("another_owner_" + "x" * 32))
        self.assertEqual(self.relay.attach(OWNER_A)["version"], 0)

    def test_device_limit_counts_claims_not_only_finished_devices(self):
        pending = [self.relay.start() for _ in range(6)]
        for entry in pending[:5]:
            self.relay.claim(OWNER_A, entry["code"])
        self.error("device_limit", lambda: self.relay.claim(OWNER_A, pending[5]["code"]))
        self.relay.claim(OWNER_B, pending[5]["code"])

    def test_invalid_capability_code_and_numeric_versions(self):
        for key in (None, "short", "a" * 200, "a " * 32, 34):
            self.error("invalid_capability", lambda key=key: self.relay.attach(key))
        for code in (123456, "１２３４５６", "12345", " 123456", "123456\n"):
            self.error("invalid_code", lambda code=code: self.relay.claim(OWNER_A, code))
        for version in (True, 1.0, -1, None, 9007199254740992):
            self.error("invalid_version", lambda version=version: self.relay.publish(OWNER_A, CARD, version))

    def test_claim_bruteforce_is_rate_limited(self):
        for _ in range(10):
            self.error("code_unavailable", lambda: self.relay.claim(OWNER_A, "999999"))
        self.error("too_many_attempts", lambda: self.relay.claim(OWNER_A, "999999"))
        self.now += 60
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])

    def test_snapshot_strips_hidden_context_and_uses_detached_copies(self):
        token = self.pair()["deviceToken"]
        card = dict(CARD, apiKey="secret", capturedContext="a full meeting", choices=[
            {"id": "internal", "label": "Open step", "description": "Jordan · Friday",
             "step": {"evidence": "not the visible card"}, "disabled": False}])
        self.relay.publish(OWNER_A, card, 0)
        card["choices"][0]["label"] = "Changed outside relay"
        state = self.relay.read(token)
        self.assertNotIn("apiKey", state["display"])
        self.assertNotIn("capturedContext", state["display"])
        self.assertEqual(state["display"]["choices"], [{"label": "Open step", "description": "Jordan · Friday", "disabled": False}])
        state["display"]["copy"] = "Changed read result"
        self.assertEqual(self.relay.read(token)["display"]["copy"], CARD["copy"])

    def test_literal_reviewed_Unicode_wording_is_preserved(self):
        text = "  Jordan: Due ‘Friday’?\r\nNo date inferred. 👋  "
        self.assertEqual(sanitize_display({"copy": text})["copy"], text)

    def test_invalid_display_schema_is_rejected_before_mutation(self):
        examples = [{"copy": "x" * 701}, {"choices": [{}] * 25}, {"copy": "x\0y"},
                    {"copy": "\ud800"}, {"selectDisabled": 1}, {"page": 1, "total": 1},
                    {"choices": [{"disabled": "yes"}]}, {"choices": ["bad"]},
                    {"choices": [{}], "selectedIndex": 1}, {"total": 0}]
        for display in examples:
            self.error("invalid_display", lambda display=display: self.relay.publish(OWNER_A, display, 0))
        self.assertEqual(self.relay.attach(OWNER_A)["version"], 0)

    def test_owner_device_workspace_isolation(self):
        a = self.ready(OWNER_A)
        b = self.ready(OWNER_B)
        self.relay.publish(OWNER_B, dict(CARD, copy="Other workspace"), 1)
        self.assertEqual(self.relay.read(a)["display"]["copy"], CARD["copy"])
        self.assertEqual(self.relay.read(b)["display"]["copy"], "Other workspace")
        self.enqueue(a)
        self.assertEqual(self.relay.poll_commands(OWNER_B), {"commands": []})
        self.error("command_unavailable", lambda: self.relay.acknowledge(OWNER_B, "command_0001", CARD))
        self.assertEqual(len(self.relay.poll_commands(OWNER_A)["commands"]), 1)

    def test_device_capability_has_no_owner_ai_authority(self):
        token = self.ready()
        self.error("workspace_unavailable", lambda: self.relay.publish(token, CARD, 1))
        self.error("workspace_unavailable", lambda: self.relay.poll_commands(token))
        self.error("invalid_command", lambda: self.enqueue(token, command="start-recording"))

    def test_heartbeat_preserves_version_and_updated_card_retires_version(self):
        token = self.ready()
        self.now += 10
        self.assertEqual(self.relay.publish(OWNER_A, CARD, 1)["version"], 1)
        self.now += 10
        self.assertEqual(self.relay.read(token)["connection"], "connected")
        self.assertEqual(self.relay.publish(OWNER_A, dict(CARD, copy="Updated"), 1)["version"], 2)
        self.error("stale_display", lambda: self.relay.publish(OWNER_A, CARD, 1))
        self.error("stale_display", lambda: self.enqueue(token, version=1))

    def test_companion_waits_until_device_capability_is_issued(self):
        self.assertEqual(self.relay.publish(OWNER_A, CARD, 0)["connection"], "waiting")
        self.assertEqual(self.relay.attach(OWNER_A)["connection"], "waiting")
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])
        self.assertEqual(self.relay.attach(OWNER_A)["connection"], "waiting")
        self.relay.approve(pending["pairSecret"], True)
        self.assertEqual(self.relay.attach(OWNER_A)["connection"], "connected")
        self.now += 15
        self.assertEqual(self.relay.attach(OWNER_A)["connection"], "offline")

    def test_expiring_device_cannot_leave_a_queued_control(self):
        token = self.ready()
        # Use the device without refreshing its rolling expiry, so it really expires next second.
        self.relay.LAST_SEEN_INTERVAL = self.relay.DEVICE_IDLE_TTL * 2
        self.now += self.relay.DEVICE_TTL - 1
        # Keep the workspace alive even though this device is approaching expiry.
        self.relay.publish(OWNER_A, CARD, 1)
        self.enqueue(token)
        self.now += 1
        self.assertEqual(self.relay.poll_commands(OWNER_A), {"commands": []})
        self.assertEqual(self.relay.attach(OWNER_A)["version"], 2)
        self.error("device_disconnected", lambda: self.relay.read(token))

    def test_offline_companion_hides_old_snapshot_and_cannot_accept_controls(self):
        token = self.ready()
        self.now += 15
        state = self.relay.read(token)
        self.assertEqual(state["connection"], "offline")
        self.assertIsNone(state["display"])
        self.error("companion_offline", lambda: self.enqueue(token))
        self.relay.publish(OWNER_A, CARD, 1)
        self.assertEqual(self.relay.read(token)["connection"], "connected")

    def test_one_pending_command_and_idempotent_matching_retries(self):
        token = self.ready()
        first = self.enqueue(token)
        self.assertEqual(first["status"], "queued")
        self.assertEqual(self.enqueue(token), first)
        self.error("command_reused", lambda: self.enqueue(token, command="back"))
        self.error("command_pending", lambda: self.enqueue(token, identifier="command_0002"))
        delivered = self.relay.poll_commands(OWNER_A)["commands"]
        self.assertEqual(len(delivered), 1)
        self.assertEqual(self.relay.poll_commands(OWNER_A), {"commands": []})
        self.assertEqual(self.enqueue(token)["status"], "delivered")

    def test_simultaneous_enqueue_only_has_one_pending_command(self):
        token = self.ready()
        def enqueue(index):
            try:
                return self.enqueue(token, identifier=f"command_{index:04d}")
            except PairingError as error:
                return error.code
        with concurrent.futures.ThreadPoolExecutor(8) as executor:
            results = list(executor.map(enqueue, range(8)))
        self.assertEqual(sum(isinstance(item, dict) for item in results), 1)
        self.assertEqual(len(self.relay.poll_commands(OWNER_A)["commands"]), 1)

    def test_simultaneous_owner_polls_deliver_once(self):
        token = self.ready()
        self.enqueue(token)
        with concurrent.futures.ThreadPoolExecutor(8) as executor:
            results = list(executor.map(lambda _: self.relay.poll_commands(OWNER_A), range(8)))
        self.assertEqual(sum(len(result["commands"]) for result in results), 1)

    def test_acknowledgement_commits_updated_display_once_and_is_visible_to_device(self):
        token = self.ready()
        self.enqueue(token)
        self.relay.poll_commands(OWNER_A)
        updated = dict(CARD, copy="Saved with confirmation")
        ack = self.relay.acknowledge(OWNER_A, "command_0001", updated, "applied", 1)
        self.assertEqual(ack["version"], 2)
        self.assertEqual(self.relay.acknowledge(OWNER_A, "command_0001", CARD, "failed", 1), ack)
        state = self.relay.read(token)
        self.assertEqual(state["display"]["copy"], updated["copy"])
        self.assertEqual(state["pendingCommand"], {"id": "command_0001", "status": "acknowledged", "result": "applied"})
        self.assertEqual(self.enqueue(token)["status"], "acknowledged")

    def test_rejected_command_result_is_retained_without_false_completion(self):
        token = self.ready()
        self.enqueue(token)
        self.relay.poll_commands(OWNER_A)
        self.relay.acknowledge(OWNER_A, "command_0001", CARD, "stale", 1)
        self.assertEqual(self.relay.read(token)["pendingCommand"]["result"], "stale")

    def test_other_devices_do_not_see_each_others_command_identifiers(self):
        one = self.ready()
        two = self.pair()["deviceToken"]
        self.enqueue(one)
        self.assertIsNone(self.relay.read(two)["pendingCommand"])
        self.error("command_reused", lambda: self.enqueue(two))

    def test_undelivered_or_changed_version_cannot_ack(self):
        token = self.ready()
        self.enqueue(token)
        self.error("command_unavailable", lambda: self.relay.acknowledge(OWNER_A, "command_0001", CARD))
        self.relay.poll_commands(OWNER_A)
        self.error("stale_display", lambda: self.relay.acknowledge(OWNER_A, "command_0001", CARD, "applied", 0))
        self.relay.publish(OWNER_A, dict(CARD, copy="Changed on companion"), 1)
        self.error("command_unavailable", lambda: self.relay.acknowledge(OWNER_A, "command_0001", CARD))
        self.assertEqual(self.relay.read(token)["pendingCommand"]["status"], "stale")

    def test_timed_out_command_cannot_replay_even_after_history_eviction(self):
        token = self.ready()
        self.enqueue(token)
        self.relay.poll_commands(OWNER_A)
        self.now += 15
        self.assertEqual(self.relay.read(token)["pendingCommand"]["status"], "expired")
        self.assertEqual(self.relay.attach(OWNER_A)["version"], 2)
        self.error("command_unavailable", lambda: self.relay.acknowledge(OWNER_A, "command_0001", CARD))
        self.now += 300
        self.relay.publish(OWNER_A, CARD, 2)
        self.error("stale_display", lambda: self.enqueue(token, version=1))

    def test_command_history_is_bounded(self):
        token = self.ready()
        version = 1
        for index in range(160):
            self.now += 1
            identifier = f"command_{index:04d}"
            self.enqueue(token, version=version, identifier=identifier)
            self.relay.poll_commands(OWNER_A)
            version = self.relay.acknowledge(OWNER_A, identifier, CARD, "applied", version)["version"]
        owner = next(value for value in self.relay._owners.values() if value["version"] == version)
        self.assertEqual(len(owner["history"]), self.relay.MAX_HISTORY)
        self.error("stale_display", lambda: self.enqueue(token, version=1, identifier="command_0000"))

    def test_revoke_wipes_all_device_authority_claimed_codes_cards_and_commands(self):
        a = self.ready()
        b = self.ready(OWNER_B)
        claimed = self.relay.start()
        self.relay.claim(OWNER_A, claimed["code"])
        self.enqueue(a)
        response = self.relay.revoke(OWNER_A)
        self.assertEqual(response["revoked"], 1)
        self.error("device_disconnected", lambda: self.relay.read(a))
        self.error("device_disconnected", lambda: self.enqueue(a))
        self.error("pairing_expired", lambda: self.relay.poll(claimed["pairSecret"]))
        self.assertEqual(self.relay.poll_commands(OWNER_A), {"commands": []})
        self.assertEqual(self.relay.read(b)["connection"], "connected")
        new = self.pair()["deviceToken"]
        self.assertIsNone(self.relay.read(new)["display"])

    def test_devices_and_workspaces_eventually_expire(self):
        token = self.ready()
        # Persistent pairing (D5): a day later the device still works; 30 idle days end it.
        self.now += 86400
        self.relay.read(token)
        self.now += self.relay.DEVICE_IDLE_TTL
        self.error("device_disconnected", lambda: self.relay.read(token))
        self.now += self.relay.OWNER_TTL
        self.error("workspace_unavailable", lambda: self.relay.poll_commands(OWNER_A))

    # --- Persistent pairing, last seen, names, per-device revoke, owner notes (BIG_ROUND_PLAN D5, 2 (5)) ---

    def devices(self, owner=OWNER_A):
        return self.relay.attach(owner)["devices"]

    def test_pairing_has_no_24_hour_expiry_and_a_rolling_30_day_idle_expiry(self):
        self.assertEqual(self.relay.DEVICE_IDLE_TTL, 30 * 86400)
        token = self.pair()["deviceToken"]
        (device,) = self.devices()
        self.assertEqual((device["pairedAt"], device["lastSeen"], device["expiresAt"]), (1000, 1000, 1000 + 30 * 86400))
        # A call every 29 days keeps it for good.
        for _ in range(5):
            self.now += 29 * 86400
            self.relay.read(token)
        (device,) = self.devices()
        self.assertEqual(device["lastSeen"], self.now)
        self.assertEqual(device["expiresAt"], self.now + 30 * 86400)
        # 31 idle days end it.
        self.now += 31 * 86400
        self.error("device_disconnected", lambda: self.relay.read(token))
        self.assertEqual(self.devices(), [])

    def test_last_seen_writes_are_throttled_to_one_per_5_minutes(self):
        token = self.pair()["deviceToken"]
        self.now += 400
        self.relay.read(token)
        first = self.relay.snapshot()
        self.now += 10
        self.relay.read(token)
        self.assertEqual(self.relay.snapshot()["devices"], first["devices"])  # two calls 10 s apart: one change
        self.now += 300
        self.relay.read(token)
        self.assertEqual(self.devices()[0]["lastSeen"], self.now)

    def test_every_device_authenticated_call_refreshes_last_seen(self):
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"], True)
        token = self.relay.approve(pending["pairSecret"], True)["deviceToken"]
        self.relay.publish(OWNER_A, CARD, self.relay.attach(OWNER_A)["version"])
        for call in (lambda: self.relay.read(token), lambda: self.relay.assistant(token),
                     lambda: self.relay.wait_state(token, 0, timeout=0)):
            self.now += 301
            call()
            self.assertEqual(self.devices()[0]["lastSeen"], self.now)
        # Owner calls never move a device's last seen.
        before = self.devices()[0]["lastSeen"]
        self.now += 400
        self.relay.attach(OWNER_A)
        self.relay.revoke(OWNER_B)
        self.assertEqual(self.devices()[0]["lastSeen"], before)

    def test_owner_ttl_never_drops_a_workspace_with_a_live_device(self):
        token = self.pair()["deviceToken"]
        for _ in range(3):
            self.now += 20 * 86400  # the owner never comes back; the glasses keep using it
            self.relay.read(token)
        self.assertEqual(len(self.devices()), 1)

    def test_device_names_are_optional_sanitised_and_bounded(self):
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])
        paired = self.relay.approve(pending["pairSecret"], True, "  Mina's   glasses ")
        (device,) = self.devices()
        self.assertEqual(device["name"], "Mina's glasses")
        self.assertEqual(self.relay.rename_device(OWNER_A, paired["deviceId"], "Ray-Ban Display")["device"]["name"],
                         "Ray-Ban Display")
        self.assertEqual(self.devices()[0]["name"], "Ray-Ban Display")
        self.relay.rename_device(OWNER_A, paired["deviceId"], None)
        self.assertNotIn("name", self.devices()[0])
        self.relay.rename_device(OWNER_A, paired["deviceId"], "   ")
        self.assertNotIn("name", self.devices()[0])
        for bad in ("x" * 41, "a\nb", "a\u202eb", "a\x00", 7, ["x"]):
            self.error("invalid_device_name", lambda bad=bad: self.relay.rename_device(OWNER_A, paired["deviceId"], bad))
        self.error("device_unknown", lambda: self.relay.rename_device(OWNER_B, paired["deviceId"], "Mine"))
        self.error("invalid_device_id", lambda: self.relay.rename_device(OWNER_A, "../x", "Mine"))
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])
        self.error("invalid_device_name", lambda: self.relay.approve(pending["pairSecret"], True, "x" * 41))
        self.assertEqual(len(self.devices()), 1)  # the refused approval paired nothing

    def test_revoke_one_device_keeps_the_others_and_the_notes(self):
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"], True)
        first = self.relay.approve(pending["pairSecret"], True)
        second = self.pair()
        other = self.pair(OWNER_B)
        note = self.relay.assistant_save(first["deviceToken"], "4f8a3b8e-2c1d-4d5e-9f6a-0b1c2d3e4f5a", "Locker", "Code 4812")
        self.assertEqual(self.relay.revoke(OWNER_A, first["deviceId"])["revoked"], 1)
        self.error("device_disconnected", lambda: self.relay.read(first["deviceToken"]))
        self.relay.read(second["deviceToken"])
        self.relay.read(other["deviceToken"])
        self.assertEqual([item["id"] for item in self.devices()], [second["deviceId"]])
        self.assertEqual(self.relay.owner_saved(OWNER_A)["saved"][0]["id"], note["id"])
        # The approval receipt cannot hand the revoked token out again.
        self.error("pairing_expired", lambda: self.relay.poll(pending["pairSecret"]))
        self.error("device_unknown", lambda: self.relay.revoke(OWNER_A, first["deviceId"]))
        self.error("device_unknown", lambda: self.relay.revoke(OWNER_B, second["deviceId"]))
        self.error("invalid_device_id", lambda: self.relay.revoke(OWNER_A, ""))
        # Revoke-all is unchanged.
        self.assertEqual(self.relay.revoke(OWNER_A)["revoked"], 1)

    def test_revoking_a_device_stales_its_pending_control(self):
        token = self.ready()
        device_id = self.relay.read(token)["deviceId"]
        self.enqueue(token)
        self.relay.revoke(OWNER_A, device_id)
        self.assertEqual(self.relay.poll_commands(OWNER_A), {"commands": []})

    def assistant_device(self, owner=OWNER_A):
        pending = self.relay.start()
        self.relay.claim(owner, pending["code"], True)
        return self.relay.approve(pending["pairSecret"], True)["deviceToken"]

    def test_owner_saved_notes_list_delete_and_restore(self):
        token = self.assistant_device()
        ids = ["4f8a3b8e-2c1d-4d5e-9f6a-0b1c2d3e4f5" + str(n) for n in range(3)]
        for n, identifier in enumerate(ids):
            self.now += 1
            self.relay.assistant_save(token, identifier, f"Note {n}", f"Text {n}")
        listed = self.relay.owner_saved(OWNER_A)
        self.assertEqual(listed["limit"], 5)
        self.assertEqual([(note["id"], note["savedAt"]) for note in listed["saved"]], [(ids[0], 1001), (ids[1], 1002), (ids[2], 1003)])
        self.assertEqual(set(listed["saved"][0]), {"id", "title", "text", "savedAt"})
        self.assertEqual(self.relay.owner_saved(OWNER_B)["saved"], [])
        deleted = self.relay.owner_saved_delete(OWNER_A, ids[1])
        self.assertEqual([note["id"] for note in deleted["saved"]], [ids[0], ids[2]])
        self.assertEqual(deleted["version"], listed["version"] + 1)
        # The glasses see the same notes.
        self.assertEqual([note["id"] for note in self.relay.assistant(token)["saved"]], [ids[0], ids[2]])
        restored = self.relay.owner_saved_restore(OWNER_A, ids[1])
        self.assertIn(ids[1], [note["id"] for note in restored["saved"]])
        self.assertEqual(restored["saved"][-1]["savedAt"], 1002)
        # Idempotent restore, then the latest-deletion rule.
        self.assertEqual(self.relay.owner_saved_restore(OWNER_A, ids[1])["saved"], restored["saved"])
        self.relay.owner_saved_delete(OWNER_A, ids[0])
        self.relay.owner_saved_delete(OWNER_A, ids[2])
        self.error("undo_unavailable", lambda: self.relay.owner_saved_restore(OWNER_A, ids[0]))
        self.relay.owner_saved_restore(OWNER_A, ids[2])
        # Another workspace can neither see nor restore it.
        self.error("undo_unavailable", lambda: self.relay.owner_saved_restore(OWNER_B, ids[2]))
        self.error("invalid_saved_id", lambda: self.relay.owner_saved_delete(OWNER_A, "nope"))
        self.error("workspace_unavailable", lambda: self.relay.owner_saved("workspace_C_" + "c" * 32))

    def test_owner_restore_refuses_when_full(self):
        token = self.assistant_device()
        ids = ["5f8a3b8e-2c1d-4d5e-9f6a-0b1c2d3e4f5" + str(n) for n in range(6)]
        for identifier in ids[:5]:
            self.relay.assistant_save(token, identifier, "T", "x")
        self.relay.owner_saved_delete(OWNER_A, ids[0])
        self.relay.assistant_save(token, ids[5], "T", "x")
        self.error("undo_unavailable", lambda: self.relay.owner_saved_restore(OWNER_A, ids[0]))

    def test_notes_saved_before_saved_at_report_null(self):
        token = self.assistant_device()
        identifier = "6f8a3b8e-2c1d-4d5e-9f6a-0b1c2d3e4f50"
        self.relay.assistant_save(token, identifier, "Old", "Before dates")
        snapshot = self.relay.snapshot()
        for owner in snapshot["owners"].values():
            for note in owner["saved"].values():
                note.pop("savedAt")
        restored = PairingRelay.restore(json.loads(json.dumps(snapshot)), clock=lambda: self.now)
        self.assertEqual(restored.owner_saved(OWNER_A)["saved"], [{"id": identifier, "title": "Old", "text": "Before dates",
                                                                   "savedAt": None}])

    def test_snapshot_round_trip_keeps_last_seen_name_and_expiry(self):
        pending = self.relay.start()
        self.relay.claim(OWNER_A, pending["code"])
        paired = self.relay.approve(pending["pairSecret"], True, "Glasses")
        self.now += 600
        self.relay.read(paired["deviceToken"])
        before = self.devices()
        restored = PairingRelay.restore(json.loads(json.dumps(self.relay.snapshot())), clock=lambda: self.now)
        self.assertEqual(restored.attach(OWNER_A)["devices"], before)

    def test_old_snapshot_without_last_seen_migrates_on_first_use(self):
        token = self.pair()["deviceToken"]
        snapshot = self.relay.snapshot()
        for device in snapshot["devices"].values():
            device.pop("lastSeen")
            device.pop("name")
            device["expires"] = device["pairedAt"] + 86400  # the deployed 24 h rule
        restored = PairingRelay.restore(json.loads(json.dumps(snapshot)), clock=lambda: self.now)
        (device,) = restored.attach(OWNER_A)["devices"]
        self.assertEqual((device["lastSeen"], device["expiresAt"]), (1000, 1000 + 86400))
        self.assertNotIn("name", device)
        self.now += 3600
        restored.read(token)
        (device,) = restored.attach(OWNER_A)["devices"]
        self.assertEqual((device["lastSeen"], device["expiresAt"]), (self.now, self.now + 30 * 86400))

    def test_supported_controls_are_allowed_and_nothing_else(self):
        token = self.ready()
        version = 1
        for index, command in enumerate(("up", "down", "select", "back", "quiet", "resume", "details", "undo")):
            identifier = f"allowed_{index:04d}"
            self.enqueue(token, command, version, identifier)
            self.relay.poll_commands(OWNER_A)
            version = self.relay.acknowledge(OWNER_A, identifier, CARD, "applied", version)["version"]
        for command in ("research", "record", "publish", "", None, {}):
            self.error("invalid_command", lambda command=command: self.enqueue(token, command, version))

    def test_bounded_details_and_undo_projection_is_preserved(self):
        token = self.pair()["deviceToken"]
        panel = {"panelOpen": True, "detailsAvailable": True, "undoAvailable": True,
                 "detailsLabel": "Details", "undoLabel": "Undo completion",
                 "panelId": "a3e3fd31-4f9c-49e7-ac03-dda1fe7ff6db"}
        self.relay.publish(OWNER_A, dict(CARD, **panel), 0)
        self.assertEqual({key: self.relay.read(token)["display"][key] for key in panel}, panel)
        for invalid in ({"panelOpen": 1}, {"undoAvailable": "true"}, {"detailsAvailable": None},
                        {"panelId": "x" * 65}, {"detailsLabel": "x" * 101}, {"undoLabel": "x" * 101}):
            self.error("invalid_display", lambda invalid=invalid: self.relay.publish(OWNER_A, dict(CARD, **invalid), 1))

    def test_invalid_command_identifiers_and_results_are_rejected(self):
        token = self.ready()
        for identifier in ("short", "a" * 81, "1234567 ", None, 1):
            self.error("invalid_command", lambda identifier=identifier: self.enqueue(token, identifier=identifier))
        self.enqueue(token)
        self.relay.poll_commands(OWNER_A)
        self.error("invalid_result", lambda: self.relay.acknowledge(OWNER_A, "command_0001", CARD, "maybe"))

    def test_attention_marker_reaches_device_without_private_metadata(self):
        token = self.pair()["deviceToken"]
        self.relay.publish(OWNER_A, dict(CARD, attention="ready", privateAudio="secret"), 0)
        display = self.relay.read(token)["display"]
        self.assertEqual(display["attention"], "ready")
        self.assertNotIn("privateAudio", display)
        for marker in ("x" * 17, True, None, {"audio": "secret"}):
            self.error("invalid_display", lambda marker=marker: self.relay.publish(
                OWNER_A, dict(CARD, attention=marker), 1))

    def test_longpoll_wakes_promptly_for_command_and_delivers_once(self):
        token = self.ready()
        entered = threading.Event()
        def wait():
            entered.set()
            return self.relay.wait_commands(OWNER_A, 1)
        with concurrent.futures.ThreadPoolExecutor(1) as executor:
            future = executor.submit(wait)
            entered.wait(1)
            self.enqueue(token)
            response = future.result(timeout=0.5)
        self.assertEqual(len(response["commands"]), 1)
        self.assertEqual(self.relay.poll_commands(OWNER_A), {"commands": []})

    def test_state_longpoll_wakes_for_updated_card_and_revocation(self):
        token = self.ready()
        entered = threading.Event()
        def wait():
            entered.set()
            return self.relay.wait_state(token, 1, 1)
        with concurrent.futures.ThreadPoolExecutor(1) as executor:
            future = executor.submit(wait)
            entered.wait(1)
            self.relay.publish(OWNER_A, dict(CARD, copy="New card"), 1)
            self.assertEqual(future.result(timeout=0.5)["version"], 2)
            future = executor.submit(lambda: self.relay.wait_state(token, 2, 1))
            self.relay.revoke(OWNER_A)
            with self.assertRaises(PairingError) as caught:
                future.result(timeout=0.5)
            self.assertEqual(caught.exception.code, "device_disconnected")

    def test_longpoll_has_bounded_timeout_and_rejects_invalid_durations(self):
        token = self.ready()
        for timeout in (True, -1, 9, float("nan"), None):
            self.error("invalid_wait", lambda timeout=timeout: self.relay.wait_commands(OWNER_A, timeout))
            self.error("invalid_wait", lambda timeout=timeout: self.relay.wait_state(token, 1, timeout))
        before = time.monotonic()
        self.assertEqual(self.relay.wait_commands(OWNER_A, 0.01), {"commands": []})
        self.assertLess(time.monotonic() - before, 0.2)
        self.assertEqual(self.relay.wait_state(token, 1, 0)["version"], 1)


if __name__ == "__main__":
    unittest.main()
