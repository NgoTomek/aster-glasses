"""r2 item C (docs/s1023/r2-renewal.md): ASTER_VOICE_MAX_SESSION_SECONDS sets the voice session length (the answer's
maxSessionSeconds, which the phone renews before, and the server's own hang-up). Unset or invalid keeps today's 900 s,
so the default deploy is unchanged. Fake OpenAI transport and fake timers: no network."""
import json
import os
import unittest
from unittest import mock

from ai_backend import REALTIME_MAX_SESSION_SECONDS
from server import AsterServer, voice_max_session_seconds
import test_voice_session as voice  # the harness only: importing the class would re-run its tests here

SECOND = "rtc_u1_" + "c" * 32
KEY = "ASTER_VOICE_MAX_SESSION_SECONDS"


class VoiceSessionLengthSettingTests(unittest.TestCase):
    def test_unset_keeps_nine_hundred(self):
        self.assertEqual(REALTIME_MAX_SESSION_SECONDS, 900)
        self.assertEqual(voice_max_session_seconds({}), 900)

    def test_values_in_range_are_used(self):
        for raw, expected in (("1800", 1800), (" 1800 ", 1800), ("300", 300), ("3300", 3300)):
            self.assertEqual(voice_max_session_seconds({KEY: raw}), expected, raw)

    def test_anything_else_fails_safe_to_nine_hundred(self):
        for raw in ("299", "3301", "abc", "", "  ", "-900", "1800.5", "1e3", "999999", "١٨٠٠"):
            self.assertEqual(voice_max_session_seconds({KEY: raw}), 900, repr(raw))

    def test_constructor_value_is_checked(self):
        for bad in (299, 3301, "1800", 1800.0, True):
            with self.assertRaises(ValueError):
                AsterServer(port=0, voice_daily_cap_value=200, voice_max_session_seconds_value=bad).server_close()
        server = AsterServer(port=0, voice_daily_cap_value=200, voice_max_session_seconds_value=1800)
        self.assertEqual(server.voice_max_session_seconds, 1800)
        server.server_close()
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop(KEY, None)
            server = AsterServer(port=0, voice_daily_cap_value=200)
            self.assertEqual(server.voice_max_session_seconds, 900)
            server.server_close()


class VoiceSessionLengthHTTPTests(unittest.TestCase):
    # The voice route harness, borrowed without inheriting (and re-running) its tests.
    PATH = voice.VoiceCallHTTPTests.PATH
    tearDown = voice.VoiceCallHTTPTests.tearDown
    pair = voice.VoiceCallHTTPTests.pair
    request = voice.VoiceCallHTTPTests.request
    error_code = voice.VoiceCallHTTPTests.error_code

    def setUp(self):
        with mock.patch.dict(os.environ, {KEY: "1800"}):
            voice.VoiceCallHTTPTests.setUp(self)

    def test_answer_and_hangup_use_the_setting(self):
        status, _, raw = self.request()
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(raw)["maxSessionSeconds"], 1800)
        self.assertEqual([t.seconds for t in self.timers], [1800])

    def test_a_handover_call_gets_the_same_length(self):
        self.assertEqual(self.request()[0], 200)
        self.opener.location = "/v1/realtime/calls/" + SECOND
        self.mono[0] += 5
        status, _, raw = self.request({**self.body, "renewal": "handover"})
        self.assertEqual(status, 200, raw)
        self.assertEqual(json.loads(raw)["maxSessionSeconds"], 1800)
        first_limit, second_limit, overlap = self.timers
        self.assertTrue(first_limit.cancelled)
        self.assertEqual((first_limit.seconds, second_limit.seconds, overlap.seconds), (1800, 1800, 10))


if __name__ == "__main__":
    unittest.main()
