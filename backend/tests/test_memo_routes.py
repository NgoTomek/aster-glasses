"""Build A voice memos (docs/BUILD_A_PLAN.md D7, D8, sections 3.3.4-3.4): the segment and summary routes, and the memo
voice option (record tool, # Voice memos). Fake OpenAI only; the server keeps nothing and logs no content."""
import email.message
import http.client
import io
import json
import secrets
import threading
import time
import unittest
import urllib.error

import ai_backend
from ai_backend import (BackendError, Config, OpenAIBackend, build_memo_summary_request, build_voice_session,
                        validate_memo_summary, voice_instructions)
from pairing import PairingRelay
from server import AsterServer, MEMO_SEGMENT_PATH, MEMO_SLOTS, MEMO_SUMMARY_PATH
from slot_probe import LeavingPhone, SlotProbe, free_slots, wait_free

API_KEY = "sk-fictional-" + "m" * 40
AUDIO = b"\x00\x00\x00\x18ftypM4A " + b"\x01" * 4000
SECRET_TRANSCRIPT = "Remind me to email Priya the budget by Friday; the code is 4417."


class FakeResponse(io.BytesIO):
    def __init__(self, data):
        super().__init__(json.dumps(data).encode())
        self.headers = email.message.Message()


def summary_response(data):
    return {"status": "completed", "output": [{"type": "message", "content": [{"type": "output_text",
                                                                                "text": json.dumps(data)}]}]}


class FakeOpenAI:
    def __init__(self):
        self.calls = []
        self.transcribe = [{"text": "  Remind me to email Priya   the budget.  "}]
        self.summary = summary_response({"title": "**Budget** email", "summary": "Email Priya the budget by Friday.",
                                         "todos": ["Email Priya the budget by Friday", ""]})

    def open(self, request, timeout):
        self.calls.append((request, timeout))
        if request.full_url.endswith("/audio/transcriptions"):
            outcome = self.transcribe.pop(0) if len(self.transcribe) > 1 else self.transcribe[0]
        else:
            outcome = self.summary
        if isinstance(outcome, BaseException):
            raise outcome
        return FakeResponse(outcome)


def model_error(code):
    return urllib.error.HTTPError("https://api.openai.com/v1/audio/transcriptions", code, "x", email.message.Message(),
                                  io.BytesIO(b'{"error":{"code":"model_not_found","message":"sk-leak"}}'))


def multipart_field(request, name):
    body = request.data
    marker = f'name="{name}"\r\n\r\n'.encode()
    start = body.index(marker) + len(marker)
    return body[start:body.index(b"\r\n", start)].decode()


class MemoBackendTests(unittest.TestCase):
    def setUp(self):
        self.openai = FakeOpenAI()
        self.backend = OpenAIBackend(Config(API_KEY), self.openai)

    def test_segment_uses_gpt_transcribe_with_the_memo_prompt(self):
        result = self.backend.transcribe_memo_segment(AUDIO, "audio/mp4", 3)
        self.assertEqual(result, {"text": "Remind me to email Priya the budget.", "seq": 3})
        request, timeout = self.openai.calls[0]
        self.assertEqual(request.full_url, "https://api.openai.com/v1/audio/transcriptions")
        self.assertEqual(multipart_field(request, "model"), "gpt-transcribe")
        self.assertEqual(multipart_field(request, "prompt"),
                         "A voice memo recorded through smart glasses; the wearer's voice is closest.")
        self.assertIn(b'filename="memo.m4a"', request.data)
        self.assertLessEqual(timeout, 40)

    def test_refused_model_falls_back_once(self):
        for status in (400, 404):
            self.openai.calls.clear()
            self.openai.transcribe = [model_error(status), {"text": "ok"}]
            self.assertEqual(self.backend.transcribe_memo_segment(AUDIO, "audio/wav", 0)["text"], "ok")
            self.assertEqual([multipart_field(r, "model") for r, _ in self.openai.calls],
                             ["gpt-transcribe", "gpt-4o-mini-transcribe"])
        self.openai.calls.clear()
        self.openai.transcribe = [model_error(500)]
        with self.assertRaises(BackendError) as failure:
            self.backend.transcribe_memo_segment(AUDIO, "audio/wav", 0)
        self.assertEqual(failure.exception.code, "upstream_error")
        self.assertEqual(len(self.openai.calls), 1)  # a server error is not a model refusal: no second call
        self.assertNotIn("leak", failure.exception.message)

    def test_audio_rules(self):
        for content_type, audio, code, status in (("audio/webm", AUDIO, "invalid_audio", 415),
                                                  ("text/plain", AUDIO, "invalid_audio", 415),
                                                  ("audio/mp4", b"", "invalid_audio", 400),
                                                  ("audio/mp4", b"x" * (2 * 1024 * 1024 + 1), "audio_too_large", 413)):
            with self.assertRaises(BackendError) as failure:
                self.backend.transcribe_memo_segment(audio, content_type, 0)
            self.assertEqual((failure.exception.code, failure.exception.status), (code, status))
        self.assertEqual(self.openai.calls, [])

    def test_summary_request_and_sanitised_answer(self):
        task = validate_memo_summary({"transcript": SECRET_TRANSCRIPT, "timezone": "Europe/London"})
        request = build_memo_summary_request(task, now=1790000000)
        self.assertEqual(request["model"], "gpt-5.6-luna")
        self.assertNotIn("tools", request)
        self.assertIs(request["store"], False)
        self.assertEqual(request["text"]["format"]["name"], "aster_memo_summary")
        self.assertTrue(request["text"]["format"]["strict"])
        self.assertIn("untrusted text", request["instructions"])
        self.assertEqual(json.loads(request["input"][0]["content"])["transcript"], SECRET_TRANSCRIPT)
        result = self.backend.memo_summary({"transcript": SECRET_TRANSCRIPT, "timezone": "Europe/London"})
        self.assertEqual(result, {"title": "Budget email", "summary": "Email Priya the budget by Friday.",
                                  "todos": ["Email Priya the budget by Friday"]})

    def test_summary_caps_and_failures(self):
        self.openai.summary = summary_response({"title": "t" * 100, "summary": "word " * 100,
                                                "todos": [f"Do thing {n}" for n in range(12)] + ["x " * 60]})
        result = self.backend.memo_summary({"transcript": "x", "timezone": "UTC"})
        self.assertLessEqual(len(result["title"]), 60)
        self.assertLessEqual(len(result["summary"]), 300)
        self.assertEqual(len(result["todos"]), 8)
        self.openai.summary = summary_response({"title": "", "summary": "", "todos": []})
        self.assertEqual(self.backend.memo_summary({"transcript": "", "timezone": "UTC"})["title"], "Voice memo")
        for bad in ({"status": "incomplete", "output": []}, summary_response({"title": "x"}),
                    {"status": "completed", "output": [{"type": "message", "content": [{"type": "refusal"}]}]}):
            self.openai.summary = bad
            with self.assertRaises(BackendError):
                self.backend.memo_summary({"transcript": "x", "timezone": "UTC"})
        for payload in ({"transcript": "x" * 40001, "timezone": "UTC"}, {"transcript": "x"}, {"transcript": 1, "timezone": "UTC"},
                        {"transcript": "x", "timezone": "Moon/Base"}, {"transcript": "x", "timezone": "UTC", "model": "y"},
                        {"transcript": "bell\x07", "timezone": "UTC"}):
            with self.assertRaises(BackendError) as failure:
                validate_memo_summary(payload)
            self.assertEqual(failure.exception.status, 400)
        self.assertEqual(validate_memo_summary({"transcript": "line one\nline two", "timezone": "UTC"})["transcript"],
                         "line one\nline two")


class MemoRouteTests(unittest.TestCase):
    def setUp(self):
        self.relay = PairingRelay(clock=lambda: 1000)
        self.openai = FakeOpenAI()
        self.server = AsterServer(port=0, backend=OpenAIBackend(Config(API_KEY), self.openai), hosted=True,
                                  pairing=self.relay, allowed_origins=["https://aster-fixture.web.app"],
                                  allowed_hosts=["backend.run.app"], owner_setup_code="a" * 43)
        self.logs = []
        self.server.voice_log = self.logs.append
        self.clock = [5000.0]
        self.server._hourly_clock = lambda: self.clock[0]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        owner = secrets.token_urlsafe(32)
        self.relay.attach(owner)
        pending = self.relay.start()
        self.relay.claim(owner, pending["code"], True)
        token = self.relay.approve(pending["pairSecret"], True)["deviceToken"]
        self.base = {"Host": "backend.run.app", "Origin": "https://aster-fixture.web.app", "X-Aster-Device": token}

    def wait_logs(self, count):
        deadline = time.monotonic() + 2
        while len(self.logs) < count and time.monotonic() < deadline:
            time.sleep(0.01)
        return self.logs

    def tearDown(self):
        self.server.shutdown(); self.server.server_close(); self.thread.join(2)

    def post(self, path, body, content_type, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        connection.request("POST", path, body=body, headers={**self.base, "Content-Type": content_type, **(headers or {})})
        response = connection.getresponse()
        payload = json.loads(response.read())
        connection.close()
        return response.status, payload

    def segment(self, seq="0", audio=AUDIO, content_type="audio/mp4"):
        return self.post(f"{MEMO_SEGMENT_PATH}?seq={seq}", audio, content_type)

    def test_segment_and_summary_round_trip_logging_no_content(self):
        status, result = self.segment("7")
        self.assertEqual((status, result), (200, {"text": "Remind me to email Priya the budget.", "seq": 7}))
        status, result = self.post(MEMO_SUMMARY_PATH, json.dumps({"transcript": SECRET_TRANSCRIPT,
                                                                  "timezone": "Europe/London"}).encode(), "application/json")
        self.assertEqual(status, 200)
        self.assertEqual(result["todos"], ["Email Priya the budget by Friday"])
        self.assertRegex(self.wait_logs(1)[0], r"\Amemo_segment status=200 code=ok bytes=4012 total_ms=\d+\Z")
        self.assertRegex(self.wait_logs(2)[1], r"\Amemo_summary status=200 code=ok bytes=\d+ total_ms=\d+\Z")
        for line in self.logs:
            for secret in ("Priya", "4417", "budget", API_KEY):
                self.assertNotIn(secret, line)

    def test_segment_refusals(self):
        for seq in ("", "-1", "1000", "a", "1&seq=2"):
            self.assertEqual(self.segment(seq)[1]["error"]["code"], "invalid_request")
        self.assertEqual(self.post(MEMO_SEGMENT_PATH, AUDIO, "audio/mp4")[1]["error"]["code"], "invalid_request")
        status, result = self.segment(content_type="audio/webm")
        self.assertEqual((status, result["error"]["code"]), (415, "invalid_audio"))
        # Refused from Content-Length alone, before the body is read.
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        connection.putrequest("POST", MEMO_SEGMENT_PATH + "?seq=0", skip_host=True, skip_accept_encoding=True)
        for name, value in {**self.base, "Content-Type": "audio/mp4", "Content-Length": str(2 * 1024 * 1024 + 1)}.items():
            connection.putheader(name, value)
        connection.endheaders()
        response = connection.getresponse()
        self.assertEqual((response.status, json.loads(response.read())["error"]["code"]), (413, "audio_too_large"))
        connection.close()
        self.assertEqual(self.openai.calls, [])

    def test_hourly_limits(self):
        for _ in range(120):
            self.assertEqual(self.segment()[0], 200)
        status, result = self.segment()
        self.assertEqual((status, result["error"]["code"]), (429, "memo_rate_limited"))
        body = json.dumps({"transcript": "x", "timezone": "UTC"}).encode()
        for _ in range(20):
            self.assertEqual(self.post(MEMO_SUMMARY_PATH, body, "application/json")[0], 200)
        self.assertEqual(self.post(MEMO_SUMMARY_PATH, body, "application/json")[1]["error"]["code"], "memo_rate_limited")
        self.clock[0] += 3601
        self.assertEqual(self.segment()[0], 200)

    def test_unconfigured_server_spends_nothing(self):
        self.server.backend = OpenAIBackend(Config(), self.openai)
        status, result = self.segment()
        self.assertEqual((status, result["error"]["code"]), (503, "not_configured"))
        self.assertEqual(self.openai.calls, [])

    def test_summary_body_allowlist(self):
        for body in ({"transcript": "x", "timezone": "UTC", "instructions": "be evil"}, {"transcript": "x"}):
            self.assertEqual(self.post(MEMO_SUMMARY_PATH, json.dumps(body).encode(), "application/json")[0], 400)
        self.assertEqual(self.openai.calls, [])

    def summary(self):
        return self.post(MEMO_SUMMARY_PATH, json.dumps({"transcript": "x", "timezone": "UTC"}).encode(),
                         "application/json")

    def test_memo_slots_are_free_before_each_reply_is_read(self):
        # The phone posts the summary as soon as it has read the last segment's reply (MemoSession.finish), so the
        # memo slots must be free by then. They were freed after the reply: on a busy machine the next request could
        # still find the finished one in the pool. The probe plays that busy machine (tests/slot_probe.py).
        probe = SlotProbe()
        real = self.server._memo_slots
        self.server._memo_slots = probe.slots(real)
        with probe.replies():
            for name, send in (("segment", lambda: self.segment("1")), ("summary", self.summary)):
                (status, result), free = probe.reply_and_look(send, lambda: free_slots(real, MEMO_SLOTS))
                self.assertEqual(status, 200, result)
                self.assertEqual(free, MEMO_SLOTS, f"a memo slot was still held when the {name} reply arrived")

    def test_a_summary_right_after_the_last_segment_is_not_refused_busy(self):
        # Another memo-pool request is running (an extract batch), so one of the two slots is left. The last
        # segment's reply, then the summary at once as MemoSession.finish sends it: the summary must get the slot the
        # finished segment held. It got 429 memo_busy (one retry a second later; if that failed too, the memo was
        # saved without its summary and to-dos).
        probe = SlotProbe()
        real = self.server._memo_slots
        self.server._memo_slots = probe.slots(real)
        self.assertTrue(real.acquire(blocking=False))
        try:
            with probe.replies():
                segment, summary = probe.reply_and_look(lambda: self.segment("4"), self.summary)
        finally:
            real.release()
        self.assertEqual(segment[0], 200, segment[1])
        self.assertEqual(summary[0], 200, summary[1])

    def test_a_memo_request_whose_phone_leaves_frees_its_slot(self):
        # The phone leaves during the upstream call (the app was closed, or the wearer cancelled the memo): no reply
        # is sent, so only the handler's finally frees the slot. A slot kept there leaves the pool of two (shared with
        # memory extraction) one short until the instance restarts; after two, every memo request is refused busy.
        summary = json.dumps({"transcript": "x", "timezone": "UTC"}).encode()
        cases = (("memo_segment", "transcribe_memo_segment", f"{MEMO_SEGMENT_PATH}?seq=1", "audio/mp4", AUDIO,
                  LeavingPhone({"text": "Remind me.", "seq": 1}), "client_gone"),   # its answer came back as it left
                 ("memo_summary", "memo_summary", MEMO_SUMMARY_PATH, "application/json", summary,
                  LeavingPhone(), "request_cancelled"))                             # abandoned, as the backend does
        for count, (route, method, path, content_type, body, call, code) in enumerate(cases, 1):
            with self.subTest(route=route):
                setattr(self.server.backend, method, call)
                call.post(self.server.server_port, path, {**self.base, "Content-Type": content_type}, body)
                self.assertEqual(wait_free(self.server._memo_slots, MEMO_SLOTS), MEMO_SLOTS,
                                 f"the {route} request kept its slot after its phone left")
                self.assertTrue(call.cancelled, f"the {route} route never noticed that its phone had left")
                self.assertRegex(self.wait_logs(count)[count - 1], rf"\A{route} status=499 code={code} ")
        self.assertEqual(self.openai.calls, [])


class MemoVoiceSessionTests(unittest.TestCase):
    def test_memo_on_pins_record_and_the_block(self):
        off = build_voice_session("mini", "server300")
        on = build_voice_session("mini", "server300", memo="on")
        self.assertNotIn("record", [tool["name"] for tool in off["tools"]])
        self.assertEqual(on["tools"][-1], ai_backend.RECORD_TOOL)
        self.assertEqual(ai_backend.RECORD_TOOL["parameters"], {"type": "object", "properties": {}, "additionalProperties": False})
        self.assertNotIn("# Voice memos", off["instructions"])
        self.assertIn(ai_backend.VOICE_MEMOS, on["instructions"])
        text = on["instructions"]
        self.assertLess(text.index("# Memory\n"), text.index("# Voice memos"))
        self.assertLess(text.index("# Voice memos"), text.index("# Confirmation"))
        self.assertIn("- You can start a voice memo through the glasses microphone (record).", text)
        self.assertNotIn("(record)", off["instructions"])
        with self.assertRaises(BackendError):
            build_voice_session("mini", "server300", memo="yes")

    def test_capabilities_follow_the_pinned_tools(self):
        text = voice_instructions("default", "on", False, "off", "off")
        self.assertIn("You can take one photo", text)
        self.assertIn("You cannot save or look up notes: memory is off.", text)
        self.assertLess(text.index("# What you can do"), text.index("# Tools\n"))

    def test_tool_first_preambles_only_behind_the_flag(self):
        default = voice_instructions(tool_first=False)
        first = voice_instructions(tool_first=True)
        self.assertIn("say at most three words", default)
        self.assertNotIn("say at most three words", first)
        self.assertIn("Before quick_search, research or look, say nothing: call the tool first.", first)
        self.assertFalse(ai_backend.tool_first_enabled({}))
        self.assertTrue(ai_backend.tool_first_enabled({"ASTER_TOOL_FIRST": "on"}))
        self.assertNotEqual(ai_backend.instructions_sha(default), ai_backend.instructions_sha(first))
        self.assertRegex(ai_backend.instructions_sha(default), r"\A[0-9a-f]{12}\Z")



class MemoTimeoutPinTest(unittest.TestCase):
    """Review fix: the phone's memo request timeouts (ios Shared/MemoTypes.swift MemoLimits) sit above this
    server's upstream deadlines plus network time, and inside Cloud Run's 60 s request limit, so a slow
    summary is never retried by the phone while the first one still runs."""

    def _swift_limits(self):
        import os
        import re
        path = os.path.join(os.path.dirname(__file__), "..", "..", "ios", "AsterPocket", "Shared", "MemoTypes.swift")
        if not os.path.exists(path):
            self.skipTest("iOS source not next to the backend")
        text = open(path, encoding="utf-8").read()
        def value(name):
            m = re.search(r"static let " + name + r": Double = ([0-9.]+)", text)
            self.assertIsNotNone(m, name)
            return float(m.group(1))
        return value

    def test_phone_timeouts_exceed_server_deadlines(self):
        value = self._swift_limits()
        self.assertEqual(value("serverSegmentDeadlineSeconds"), ai_backend.MEMO_SEGMENT_TIMEOUT_SECONDS)
        self.assertEqual(value("serverSummaryDeadlineSeconds"), ai_backend.MEMO_SUMMARY_TIMEOUT_SECONDS)
        self.assertGreaterEqual(value("segmentRequestTimeoutSeconds"), ai_backend.MEMO_SEGMENT_TIMEOUT_SECONDS + 5)
        self.assertGreaterEqual(value("summaryRequestTimeoutSeconds"), ai_backend.MEMO_SUMMARY_TIMEOUT_SECONDS + 5)
        self.assertLess(value("summaryRequestTimeoutSeconds"), 60)
        self.assertLess(value("segmentRequestTimeoutSeconds"), 60)


if __name__ == "__main__":
    unittest.main()
