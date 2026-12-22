"""Build A device research fixes (docs/BUILD_A_PLAN.md 3.3.2; research-v2 sections 1, 3): no calculator, the local time
and place, Markdown stripped. The web /api/ask* bodies stay exactly as before. Fake providers only."""
import calendar
import http.client
import json
import secrets
import threading
import unittest
from unittest.mock import Mock, patch

import ai_backend
from ai_backend import BackendError, Config, OpenAIBackend, strip_markdown, validate_ask
from pairing import PairingRelay
from server import AsterServer

API_KEY = "sk-fictional-" + "r" * 40
ASK = {"mode": "research", "question": "Trains to Leeds tomorrow morning?", "speed": "quick", "context": "",
       "memories": [], "preference": ""}


class DeviceResearchRequestTests(unittest.TestCase):
    def setUp(self):
        self.backend = OpenAIBackend(Config(API_KEY))

    def test_web_body_is_unchanged(self):
        web = validate_ask(ASK)
        self.assertNotIn("device", web)
        # Without device:true the device-only keys are ignored exactly as unknown keys always were.
        self.assertEqual(validate_ask({**ASK, "timezone": "Not/AZone", "place": "x"}), web)
        request = self.backend._build_request(web)
        self.assertEqual(json.loads(request["input"][0]["content"]), web)
        if ai_backend.calculator_available():
            self.assertIn("calculate", [tool.get("name") for tool in request["tools"]])
            self.assertIn("Use the calculate tool", request["instructions"])
        self.assertNotIn("local field", request["instructions"])

    def test_device_body_has_no_calculator_and_carries_local_time_and_place(self):
        task = validate_ask({**ASK, "device": True, "timezone": "Europe/London", "place": {"city": "York", "country": "GB"}})
        self.assertEqual((task["device"], task["timezone"], task["place"]), (True, "Europe/London",
                                                                              {"city": "York", "country": "GB"}))
        moment = calendar.timegm((2026, 10, 1, 20, 4, 0))
        with patch.object(ai_backend.time, "time", return_value=moment):
            request = self.backend._build_request(task)
        self.assertEqual([tool["type"] for tool in request["tools"]], ["web_search"])
        self.assertEqual(request["tool_choice"], "required")
        self.assertNotIn("calculate", request["instructions"])
        self.assertIn("no Markdown", request["instructions"])
        envelope = json.loads(request["input"][0]["content"])
        self.assertEqual(envelope["local"], "Local time: Thu 1 Oct 21:04, Europe/London. Place: York, GB.")
        self.assertFalse({"device", "timezone", "place"} & set(envelope))
        no_place = self.backend._build_request(validate_ask({**ASK, "device": True, "timezone": "UTC"}))
        self.assertTrue(json.loads(no_place["input"][0]["content"])["local"].endswith("UTC. No place given."))
        plain = self.backend._build_request(validate_ask({**ASK, "device": True}))
        self.assertNotIn("local", json.loads(plain["input"][0]["content"]))

    def test_device_local_fields_are_validated(self):
        for extra in ({"timezone": "Mars/Base"}, {"timezone": 5}, {"place": {"city": "York"}},
                      {"timezone": "UTC", "place": {"city": "Yo<rk", "country": "GB"}},
                      {"timezone": "UTC", "place": {"city": "York", "country": "gb"}}):
            with self.assertRaises(BackendError):
                validate_ask({**ASK, "device": True, **extra})

    def test_markdown_is_stripped(self):
        text = ("# Trains\n**Fastest:** the 08:10 from King's Cross ([LNER](https://lner.co.uk)).\n"
                "- 08:10 · 2h10\n* 08:40 · 2h20\n> Book ahead\n---\n1. Check `the app`\nsnake_case 2*3*4 stays *as is*")
        self.assertEqual(strip_markdown(text),
                         "Trains\nFastest: the 08:10 from King's Cross (LNER).\n08:10 · 2h10\n08:40 · 2h20\nBook ahead\n\n"
                         "1. Check the app\nsnake_case 2*3*4 stays as is")


def sse(*events):
    return list(events)


class FakeStreamBackend(OpenAIBackend):
    """Feeds _run_ask canned Responses stream events instead of the network."""

    def __init__(self, deltas, final):
        super().__init__(Config(API_KEY))
        self.deltas, self.final = deltas, final
        self.requests = []

    def _stream_request(self, payload, deadline, cancel_event=None):
        self.requests.append(payload)
        for delta in self.deltas:
            yield {"type": "response.output_text.delta", "delta": delta}
        yield {"type": "response.completed", "response": self.final}


def completed(text):
    return {"status": "completed", "output": [
        {"type": "web_search_call", "status": "completed"},
        {"type": "message", "content": [{"type": "output_text", "text": text, "annotations": [
            {"type": "url_citation", "url": "https://lner.co.uk/times", "title": "LNER"}]}]}]}


class DeviceStreamTests(unittest.TestCase):
    TEXT = "**08:10** from King's Cross,\n[LNER](https://lner.co.uk) says 2h10.\n- Book ahead"

    def chunks(self):
        return ["**08:", "10** from King's Cross,\n[LN", "ER](https://lner.co.uk) says 2h10.", "\n- Book ahead"]

    def test_device_stream_is_plain_whole_lines(self):
        fake = FakeStreamBackend(self.chunks(), completed(self.TEXT))
        events = list(fake.stream_ask({**ASK, "device": True}))
        deltas = [event["text"] for event in events if event["type"] == "delta"]
        self.assertEqual("".join(deltas), "08:10 from King's Cross,\nLNER says 2h10.\nBook ahead")
        self.assertFalse(any("**" in delta or "](" in delta for delta in deltas))
        done = events[-1]
        self.assertEqual(done["type"], "done")
        self.assertEqual(done["answer"], "08:10 from King's Cross,\nLNER says 2h10.\nBook ahead")
        self.assertEqual(done["sources"], [{"title": "LNER", "url": "https://lner.co.uk/times"}])
        self.assertNotIn("calculate", json.dumps(fake.requests[0]))

    def test_web_stream_is_untouched(self):
        fake = FakeStreamBackend(self.chunks(), completed(self.TEXT))
        events = list(fake.stream_ask(ASK))
        self.assertEqual([event["text"] for event in events if event["type"] == "delta"], self.chunks())
        self.assertEqual(events[-1]["answer"], self.TEXT)


class DeviceResearchRouteTests(unittest.TestCase):
    def setUp(self):
        self.relay = PairingRelay(clock=lambda: 1000)
        self.backend = Mock()
        self.backend.config = Config(API_KEY)
        self.backend.stream_ask.side_effect = lambda task, cancel_event=None: iter(
            [{"type": "done", "answer": "ok", "sources": []}])
        self.server = AsterServer(port=0, backend=self.backend, hosted=True, pairing=self.relay,
                                  allowed_origins=["https://aster-fixture.web.app"], allowed_hosts=["backend.run.app"],
                                  owner_setup_code="a" * 43)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        owner = secrets.token_urlsafe(32)
        self.relay.attach(owner)
        pending = self.relay.start()
        self.relay.claim(owner, pending["code"], True)
        token = self.relay.approve(pending["pairSecret"], True)["deviceToken"]
        self.device = {"Host": "backend.run.app", "Origin": "https://aster-fixture.web.app",
                       "Content-Type": "application/json", "X-Aster-Device": token}

    def tearDown(self):
        self.server.shutdown(); self.server.server_close(); self.thread.join(2)

    def post(self, body):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        connection.request("POST", "/api/device/ask/stream", body=json.dumps(body).encode(), headers=self.device)
        response = connection.getresponse()
        response.read()
        connection.close()
        return response.status

    def test_route_marks_the_task_device_and_passes_local_fields(self):
        ask = {"mode": "research", "question": "Trains to Leeds?", "speed": "quick", "useSaved": False}
        self.assertEqual(self.post({**ask, "timezone": "Europe/London", "place": {"city": "York", "country": "GB"}}), 200)
        task = self.backend.stream_ask.call_args.args[0]
        self.assertEqual((task["device"], task["timezone"], task["place"]),
                         (True, "Europe/London", {"city": "York", "country": "GB"}))
        self.assertEqual(self.post(ask), 200)  # old phones: still accepted, still a device task
        task = self.backend.stream_ask.call_args.args[0]
        self.assertTrue(task["device"])
        self.assertNotIn("timezone", task)
        calls = self.backend.stream_ask.call_count
        for bad in ({"timezone": "Nowhere/City"}, {"timezone": "UTC", "place": {"city": "York"}}, {"place": "York"},
                    {"local": "x"}):
            self.assertEqual(self.post({**ask, **bad}), 400)
        self.assertEqual(self.backend.stream_ask.call_count, calls)

    def post_code(self, body):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        connection.request("POST", "/api/device/ask/stream", body=json.dumps(body).encode(), headers=self.device)
        response = connection.getresponse()
        data = response.read()
        connection.close()
        return response.status, json.loads(data.decode() or "{}").get("error", {})

    def test_bad_local_fields_get_their_own_code(self):
        """Review fix: only a bad time zone or place answers local_unsupported; any other invalid request
        (here an over-long question) stays invalid_request, so the phone keeps sending its local time."""
        ask = {"mode": "research", "question": "Trains to Leeds?", "speed": "quick", "useSaved": False}
        for bad in ({"timezone": "Nowhere/City"}, {"timezone": "UTC", "place": {"city": "York"}}, {"place": "York"}):
            status, error = self.post_code({**ask, **bad})
            self.assertEqual((status, error.get("code")), (400, "local_unsupported"), bad)
        status, error = self.post_code({**ask, "question": "x" * 2001, "timezone": "Europe/London"})
        self.assertEqual((status, error.get("code")), (400, "invalid_request"))
        status, error = self.post_code({**ask, "local": "x", "timezone": "Europe/London"})
        self.assertEqual((status, error.get("code")), (400, "invalid_request"))


if __name__ == "__main__":
    unittest.main()
