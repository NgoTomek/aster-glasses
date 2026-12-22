"""Build B make-before-break renewal on POST /api/device/voice/call (docs/BUILD_B_PLAN.md B-D5, section 3.3.2).
Fake OpenAI transport and fake timers: no network."""
import hashlib
import json
import unittest

from test_voice_session import CALL_ID, VoiceCallHTTPTests

SECOND = "rtc_u1_" + "b" * 32
THIRD = "rtc_u1_" + "d" * 32


class VoiceHandoverTests(unittest.TestCase):
    # The voice route harness, borrowed without inheriting (and re-running) its tests.
    PATH = VoiceCallHTTPTests.PATH
    setUp = VoiceCallHTTPTests.setUp
    tearDown = VoiceCallHTTPTests.tearDown
    pair = VoiceCallHTTPTests.pair
    request = VoiceCallHTTPTests.request
    error_code = VoiceCallHTTPTests.error_code
    assert_refused = VoiceCallHTTPTests.assert_refused
    post = VoiceCallHTTPTests.post
    owner_headers = VoiceCallHTTPTests.owner_headers

    def hangup_ids(self):
        return [request.full_url.rsplit("/", 2)[-2] for request, _ in self.opener.calls if request.full_url.endswith("/hangup")]

    def renew(self, call_id, seconds=5, **extra):
        self.opener.location = "/v1/realtime/calls/" + call_id
        self.mono[0] += seconds
        return self.request({**self.body, "renewal": "handover", **extra})

    def test_handover_keeps_the_previous_call_up_for_ten_seconds(self):
        self.assertEqual(self.request()[0], 200)
        status, _, raw = self.renew(SECOND)  # 5 s later: inside the 20 s interval, exempt
        self.assertEqual(status, 200, raw)
        answer = json.loads(raw)
        self.assertEqual(answer["handoverOverlapSeconds"], 10)
        self.assertEqual(answer["callId"], SECOND)
        first_limit, second_limit, overlap = self.timers
        self.assertTrue(first_limit.cancelled)
        self.assertEqual((second_limit.seconds, overlap.seconds), (900, 10))
        self.assertEqual(self.hangup_ids(), [])          # not hung up at once
        overlap.fire()
        self.assertEqual(self.hangup_ids(), [CALL_ID])   # handover_expired after the overlap
        self.assertEqual(list(self.server._voice_open_calls.values())[0][0], SECOND)
        self.assertEqual(self.server._voice_overlap_calls, {})
        self.assertRegex(self.logs[-1], r"\Avoice_call status=200 code=ok upstream_ms=\d+ total_ms=\d+ "
                                        r"instructions_sha=[0-9a-f]{12} renewal=handover overlap=1\Z")

    def test_without_the_key_the_previous_call_is_hung_up_at_once(self):
        self.assertEqual(self.request()[0], 200)
        self.opener.location = "/v1/realtime/calls/" + SECOND
        self.mono[0] += 20
        status, _, raw = self.request()
        self.assertEqual(status, 200)
        self.assertNotIn("handoverOverlapSeconds", json.loads(raw))
        _, _, replace = self.timers
        self.assertEqual(replace.seconds, 0)
        self.assertNotIn("renewal", self.logs[-1])

    def test_voice_too_soon_still_applies_without_handover(self):
        self.assertEqual(self.request()[0], 200)
        self.mono[0] += 5
        status, _, raw = self.request()
        self.assertEqual((status, self.error_code(raw)), (429, "voice_too_soon"))

    def test_handover_without_an_open_call_is_accepted_and_ignored(self):
        status, _, raw = self.request({**self.body, "renewal": "handover"})
        self.assertEqual(status, 200)
        self.assertNotIn("handoverOverlapSeconds", json.loads(raw))
        self.assertEqual([t.seconds for t in self.timers], [900])
        self.assertRegex(self.logs[-1], r" renewal=handover overlap=0\Z")
        # No open call any more cannot be used to skip the interval for a fresh call.
        self.server._voice_open_calls.clear()
        self.mono[0] += 5
        status, _, raw = self.request({**self.body, "renewal": "handover"})
        self.assertEqual((status, self.error_code(raw)), (429, "voice_too_soon"))

    def test_hourly_and_daily_caps_still_count_a_handover(self):
        self.assertEqual(self.request()[0], 200)
        self.assertEqual(self.renew(SECOND)[0], 200)
        self.assertEqual(self.server._voice_day_count, 2)
        self.server.voice_daily_cap = 2
        status, _, raw = self.renew(THIRD)
        self.assertEqual((status, self.error_code(raw)), (429, "voice_daily_limit"))

    def test_unknown_renewal_values_are_invalid_requests(self):
        for value in ("Handover", "swap", "", None, True, 1, ["handover"], {"handover": 1}):
            self.assert_refused(400, "invalid_request", {**self.body, "renewal": value})

    def test_a_second_handover_hangs_up_a_call_still_in_its_overlap(self):
        self.assertEqual(self.request()[0], 200)
        self.assertEqual(self.renew(SECOND)[0], 200)
        self.assertEqual(self.renew(THIRD, seconds=2)[0], 200)
        # The first call (still overlapping) goes at once; the second now overlaps.
        immediate = [t for t in self.timers if t.seconds == 0]
        self.assertEqual(len(immediate), 1)
        immediate[0].fire()
        self.assertEqual(self.hangup_ids(), [CALL_ID])
        self.assertEqual(self.server._voice_overlap_calls[next(iter(self.server._voice_overlap_calls))][0], SECOND)

    def test_revoke_hangs_up_both_the_new_call_and_the_overlapping_one(self):
        self.assertEqual(self.request()[0], 200)
        self.assertEqual(self.renew(SECOND)[0], 200)
        device_id = self.relay._devices[hashlib.sha256(self.devices[1].encode()).hexdigest()]["id"]
        status, raw = self.post("/api/pair/revoke", {"id": device_id}, self.owner_headers())
        self.assertEqual(status, 200, raw)
        self.assertEqual(sorted(self.hangup_ids()), sorted([CALL_ID, SECOND]))
        self.assertEqual(self.server._voice_open_calls, {})
        self.assertEqual(self.server._voice_overlap_calls, {})
        # The overlap timer firing later does nothing more.
        overlap = [t for t in self.timers if t.seconds == 10][0]
        overlap.fire()
        self.assertEqual(len(self.hangup_ids()), 2)

    def test_unpair_hangs_up_the_overlapping_call_too(self):
        self.assertEqual(self.request()[0], 200)
        self.assertEqual(self.renew(SECOND)[0], 200)
        status, raw = self.post("/api/device/unpair", {}, self.device)
        self.assertEqual(status, 200, raw)
        self.assertEqual(sorted(self.hangup_ids()), sorted([CALL_ID, SECOND]))


if __name__ == "__main__":
    unittest.main()
