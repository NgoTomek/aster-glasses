"""Build B longer look (docs/BUILD_B_PLAN.md B-D2, section 3.3.1). Fake openers only: no network."""
import http.client
import json
import secrets
import threading
import time
import unittest
from unittest.mock import patch

import ai_backend
import server as server_module
from ai_backend import (BackendError, LONGER_LOOK_INSTRUCTIONS, QUICK_SEARCH_INSTRUCTIONS, build_anthropic_longer_request,
                        build_longer_look_request)
from pairing import PairingRelay
from server import AsterServer, LONGER_LOOK_SLOTS
from slot_probe import LeavingPhone, SlotProbe, free_slots, wait_free
from test_quick_race import (ANTHROPIC, ANTHROPIC_KEY, GOOD, NOW, OPENAI, OPENAI_KEY, FakeResponse, RoutedOpener,
                             anthropic_body, backend, http_error, openai_body)


class GatedOpener(RoutedOpener):
    """RoutedOpener whose "gate" routes wait for a permit each: gate.release(n) lets n upstream calls answer."""

    def __init__(self, routes):
        super().__init__(routes)
        self.gate = threading.Semaphore(0)

    def open(self, request, timeout):
        delay, outcome = self.routes[request.host]
        if delay != "gate":
            return super().open(request, timeout)
        with self.lock:
            self.calls.append((request, timeout))
        self.gate.acquire(timeout=5)
        return FakeResponse(outcome)


class LongerLookUpstreamTests(unittest.TestCase):
    def arms(self, result):
        return {arm["arm"]: arm["gate"] for arm in result["arms"]}

    def test_openai_body_is_the_quick_body_with_the_longer_pins(self):
        body = build_longer_look_request(ai_backend.validate_quick_search(GOOD), now=NOW, images=False)
        self.assertEqual(body["model"], "gpt-6-luna")
        self.assertEqual(body["reasoning"], {"effort": "low"})
        self.assertEqual(body["max_tool_calls"], 3)
        self.assertEqual(body["max_output_tokens"], 900)
        self.assertNotIn("service_tier", body)
        self.assertEqual(body["tools"][0]["type"], "web_search")
        self.assertEqual(body["tools"][0]["user_location"],
                         {"type": "approximate", "country": "GB", "city": "Leeds", "timezone": "Europe/London"})
        self.assertEqual(body["text"]["format"]["name"], "aster_quick_answer")
        self.assertTrue(body["instructions"].startswith("You take a slightly longer look than a quick check: up to "
                                                        "three web searches, then ONE concise answer"))
        self.assertTrue(body["instructions"].endswith(QUICK_SEARCH_INSTRUCTIONS))
        self.assertFalse(body["store"])

    def test_anthropic_body_is_sonnet_with_three_searches_and_effort_low(self):
        body = build_anthropic_longer_request(ai_backend.validate_quick_search(GOOD), now=NOW)
        self.assertEqual(body["model"], "claude-sonnet-5-5")
        self.assertEqual(body["max_tokens"], 1200)
        self.assertEqual(body["output_config"], {"effort": "low"})
        (tool,) = body["tools"]
        self.assertEqual((tool["type"], tool["name"], tool["max_uses"]), ("web_search_20260209", "web_search", 3))
        self.assertEqual(tool["user_location"]["city"], "Leeds")
        self.assertTrue(body["system"].startswith(LONGER_LOOK_INSTRUCTIONS))

    def test_openai_wins_when_it_passes_first(self):
        opener = RoutedOpener({OPENAI: (0.02, openai_body()), ANTHROPIC: (0.5, anthropic_body())})
        result = backend(opener).longer_look(GOOD, now=NOW)
        self.assertEqual((result["provider"], result["model"]), ("openai", "gpt-6-luna"))
        self.assertEqual(self.arms(result), {"openai": "pass", "anthropic": "abandoned"})
        self.assertEqual(sorted(opener.hosts()), [ANTHROPIC, OPENAI])  # both started at 0 s
        self.assertEqual(result["answer"], "Light rain from 3 pm, around 14 degrees.")
        self.assertEqual([arm["arm"] for arm in result["arms"]], ["openai", "anthropic"])
        self.assertIsInstance(result["elapsedMs"], int)
        sent = json.loads(next(request.data for request, _ in opener.calls if request.host == OPENAI))
        self.assertEqual(sent["max_tool_calls"], 3)

    def test_anthropic_wins_when_it_passes_first(self):
        opener = RoutedOpener({OPENAI: (0.4, openai_body()), ANTHROPIC: (0.02, anthropic_body())})
        started = time.monotonic()
        result = backend(opener).longer_look(GOOD, now=NOW)
        self.assertLess(time.monotonic() - started, 0.35)
        self.assertEqual((result["provider"], result["model"]), ("anthropic", "claude-sonnet-5-5"))
        self.assertEqual(self.arms(result), {"openai": "abandoned", "anthropic": "pass"})
        sent = json.loads(next(request.data for request, _ in opener.calls if request.host == ANTHROPIC))
        self.assertEqual(sent["model"], "claude-sonnet-5-5")

    def test_a_gate_failure_waits_the_grace_for_the_other_arm(self):
        opener = RoutedOpener({OPENAI: (0.02, openai_body("Not sure; the results disagree.", unsure=True)),
                               ANTHROPIC: (0.2, anthropic_body())})
        result = backend(opener).longer_look(GOOD, now=NOW)
        self.assertEqual(result["provider"], "anthropic")
        self.assertEqual(self.arms(result), {"openai": "fail", "anthropic": "pass"})

    def test_after_the_grace_the_failed_answer_is_returned(self):
        opener = RoutedOpener({OPENAI: (0.02, openai_body("Not sure, results are old.", unsure=True)),
                               ANTHROPIC: ("hang", anthropic_body())})
        with patch.object(ai_backend, "LONGER_FAIL_GRACE_SECONDS", 0.3):  # S1023: its own 3 s grace
            started = time.monotonic()
            result = backend(opener).longer_look(GOOD, now=NOW)
        self.assertLess(time.monotonic() - started, 2)
        self.assertEqual((result["provider"], result["unsure"]), ("openai", True))
        self.assertEqual(self.arms(result), {"openai": "fail", "anthropic": "abandoned"})
        opener.release.set()

    def test_a_gate_failed_answer_is_returned_marked_unsure(self):
        # Patch M2 B2 (audit E7): the best answer that arrived failed the gate (a hedge, but unsure:false upstream);
        # it comes back marked unsure, so the phone shows it as a guide, never as a confident fact.
        opener = RoutedOpener({OPENAI: (0.02, openai_body("Couldn't confirm; about 4 pounds 50 at most cafes.")),
                               ANTHROPIC: ("hang", anthropic_body())})
        with patch.object(ai_backend, "LONGER_FAIL_GRACE_SECONDS", 0.3):  # S1023: its own 3 s grace
            result = backend(opener).longer_look(GOOD, now=NOW)
        self.assertEqual((result["provider"], result["unsure"]), ("openai", True))
        self.assertEqual(self.arms(result), {"openai": "fail", "anthropic": "abandoned"})
        opener.release.set()

    def test_a_passing_answer_is_not_marked_unsure(self):
        opener = RoutedOpener({OPENAI: (0.02, openai_body()), ANTHROPIC: ("hang", anthropic_body())})
        result = backend(opener).longer_look(GOOD, now=NOW)
        self.assertFalse(result["unsure"])
        opener.release.set()

    def test_deadline_with_no_answer_is_search_timeout(self):
        opener = RoutedOpener({OPENAI: ("hang", openai_body()), ANTHROPIC: ("hang", anthropic_body())})
        with patch.object(ai_backend, "LONGER_LOOK_DEADLINE_SECONDS", 0.3):
            started = time.monotonic()
            with self.assertRaises(BackendError) as failure:
                backend(opener).longer_look(GOOD, now=NOW)
        self.assertEqual((failure.exception.code, failure.exception.status), ("search_timeout", 504))
        self.assertLess(time.monotonic() - started, 2)
        self.assertEqual(len(opener.calls), 2)  # one attempt per arm, never retried
        opener.release.set()

    def test_the_deadline_is_18_seconds(self):
        self.assertEqual(ai_backend.LONGER_LOOK_DEADLINE_SECONDS, 18)

    def test_client_gone_cancels_both_arms(self):
        opener = RoutedOpener({OPENAI: ("hang", openai_body()), ANTHROPIC: ("hang", anthropic_body())})
        cancel = threading.Event()
        threading.Timer(0.15, cancel.set).start()
        with self.assertRaises(BackendError) as failure:
            backend(opener).longer_look(GOOD, cancel_event=cancel, now=NOW)
        self.assertEqual(failure.exception.code, "request_cancelled")
        opener.release.set()

    def test_without_an_anthropic_key_or_with_the_race_off_only_openai_runs(self):
        opener = RoutedOpener({OPENAI: (0.0, openai_body()), ANTHROPIC: (0.0, anthropic_body())})
        result = backend(opener, anthropic=False).longer_look(GOOD, now=NOW)
        self.assertEqual(opener.hosts(), [OPENAI])
        self.assertEqual(self.arms(result), {"openai": "pass", "anthropic": "skipped"})
        opener = RoutedOpener({OPENAI: (0.0, openai_body()), ANTHROPIC: (0.0, anthropic_body())})
        backend(opener).longer_look(GOOD, now=NOW, environ={"ASTER_QUICK_RACE": "off"})
        self.assertEqual(opener.hosts(), [OPENAI])

    def test_all_arms_failing_reports_a_sanitised_error(self):
        opener = RoutedOpener({OPENAI: (0.0, http_error("https://api.openai.com/v1/responses", 500)),
                               ANTHROPIC: (0.0, http_error("https://api.anthropic.com/v1/messages", 500))})
        with self.assertRaises(BackendError) as failure:
            backend(opener).longer_look(GOOD, now=NOW)
        self.assertEqual(failure.exception.status, 502)
        self.assertNotIn("secret", failure.exception.message)
        self.assertNotIn("Leeds", failure.exception.message)

    def test_validation_is_the_quick_validation(self):
        opener = RoutedOpener({OPENAI: (0.0, openai_body())})
        for bad in ({"query": "x"}, {**GOOD, "model": "gpt-6"}, {**GOOD, "query": ""}, {**GOOD, "query": "x" * 301}):
            with self.assertRaises(BackendError) as failure:
                backend(opener).longer_look(bad, now=NOW)
            self.assertEqual(failure.exception.code, "invalid_request")
        self.assertEqual(opener.calls, [])


class LongerLookRouteTests(unittest.TestCase):
    PATH = "/api/device/search/longer"

    def setUp(self):
        self.relay = PairingRelay(clock=lambda: 1000)
        self.opener = RoutedOpener({OPENAI: (0.0, openai_body()), ANTHROPIC: (0.2, anthropic_body())})
        self.server = AsterServer(port=0, backend=backend(self.opener), hosted=True, pairing=self.relay,
                                  allowed_origins=["https://aster-fixture.web.app"], allowed_hosts=["backend.run.app"],
                                  owner_setup_code="a" * 43, voice_daily_cap_value=200, quick_search_daily_cap_value=1000)
        self.logs = []
        self.server.voice_log = self.logs.append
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
        self.opener.release.set()
        self.server.shutdown(); self.server.server_close(); self.thread.join(2)

    def post(self, payload, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        connection.request("POST", self.PATH, body=json.dumps(payload).encode(), headers=headers or self.device)
        response = connection.getresponse()
        raw = response.read()
        result = response.status, {key.lower(): value for key, value in response.getheaders()}, raw
        connection.close()
        return result

    def code(self, raw):
        return json.loads(raw)["error"]["code"]

    def test_route_returns_the_quick_shape_with_provider_and_logs_codes_only(self):
        status, headers, raw = self.post(GOOD)
        self.assertEqual(status, 200, raw)
        result = json.loads(raw)
        self.assertEqual(result["provider"], "openai")
        for key in ("answer", "facts", "fact", "sources", "unsure", "image", "model", "arms", "elapsedMs"):
            self.assertIn(key, result)
        self.assertEqual(headers["cache-control"], "no-store")
        self.assertRegex(headers["server-timing"], r"\Aupstream;dur=\d+\Z")
        self.assertNotIn("access-control-allow-origin", headers)
        self.assertEqual(len(self.logs), 1)
        # S1023 (design 2.5): the arms that returned add their search count; codes and counts only.
        self.assertRegex(self.logs[0], r"\Alonger_look status=200 code=ok provider=openai "
                                       r"arms=openai:\d+:pass,anthropic:\d+:abandoned total_ms=\d+ searches=openai:1\Z")
        for secret in ("Leeds", "weather", OPENAI_KEY, ANTHROPIC_KEY, "Light rain"):
            self.assertNotIn(secret, self.logs[0])

    def test_unknown_keys_and_bad_bodies_are_refused_before_any_upstream_call(self):
        for bad in ({**GOOD, "model": "gpt-6"}, {**GOOD, "tools": []}, {"timezone": "Europe/London"}, {**GOOD, "query": ""}):
            status, _, raw = self.post(bad)
            self.assertEqual((status, self.code(raw)), (400, "invalid_request"))
        for bad in ({**GOOD, "timezone": "Mars/Base"}, {**GOOD, "place": {"city": "Leeds1", "country": "GB"}}):
            status, _, raw = self.post(bad)
            self.assertEqual((status, self.code(raw)), (400, "local_unsupported"))
        self.assertEqual(self.opener.calls, [])

    def test_device_scope_is_the_quick_scope(self):
        status, _, raw = self.post(GOOD, {**self.device, "X-Aster-Owner": "x"})
        self.assertEqual((status, self.code(raw)), (403, "device_scope"))
        status, _, raw = self.post(GOOD, {**self.device, "Sec-Fetch-Mode": "cors"})
        self.assertEqual((status, self.code(raw)), (403, "native_only"))
        headers = {key: value for key, value in self.device.items() if key != "X-Aster-Device"}
        status, _, raw = self.post(GOOD, headers)
        self.assertEqual(status, 403)
        self.assertEqual(self.opener.calls, [])

    def test_at_most_three_in_flight_per_device(self):
        self.opener.routes = {OPENAI: ("hang", openai_body()), ANTHROPIC: ("hang", anthropic_body())}
        results = []
        threads = [threading.Thread(target=lambda: results.append(self.post(GOOD))) for _ in range(3)]
        for thread in threads:
            thread.start()
        deadline = time.monotonic() + 3
        while sum(self.server._longer_in_flight.values()) < 3 and time.monotonic() < deadline:
            time.sleep(0.01)
        status, _, raw = self.post(GOOD)
        self.assertEqual((status, self.code(raw)), (429, "too_many_tasks"))
        # A refused look frees only its own slot: it was never counted, so the three running looks stay counted (a
        # refusal that freed a count would let a fourth look run) and a fifth look is refused too.
        self.assertEqual(sum(self.server._longer_in_flight.values()), 3, "the refusal changed the device's count")
        self.assertEqual(free_slots(self.server._longer_slots, LONGER_LOOK_SLOTS), LONGER_LOOK_SLOTS - 3,
                         "the refused look kept its slot")
        status, _, raw = self.post(GOOD)
        self.assertEqual((status, self.code(raw)), (429, "too_many_tasks"))
        self.opener.routes = {OPENAI: (0.0, openai_body()), ANTHROPIC: (0.0, anthropic_body())}
        self.opener.release.set()
        for thread in threads:
            thread.join(5)
        self.assertEqual([status for status, _, _ in results], [200, 200, 200])
        # A look now frees its count before its reply (test_a_look_frees_its_count_and_slot_before_its_reply_is_read).
        # The wait stays as a guard: it was added when the count was freed after the reply (merge A1/A2: this assertion
        # flaked ~1 in 6 then).
        deadline = time.monotonic() + 2
        while self.server._longer_in_flight and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertEqual(self.server._longer_in_flight, {})

    def probe_the_holds(self):
        """The busy machine (tests/slot_probe.py) on both of a look's holds: its device count and its slot."""
        probe = SlotProbe()
        real = self.server._longer_slots
        self.server._longer_slots = probe.slots(real)
        self.server.release_longer_look = probe.after_reply(self.server.release_longer_look)
        return probe, real

    def test_a_look_frees_its_count_and_slot_before_its_reply_is_read(self):
        # The phone's task board starts its next task as soon as a look's result is in, so the look's in-flight count
        # and slot must be free by then. They were freed after the reply: on a busy machine the next look could still
        # find this one counted.
        probe, real = self.probe_the_holds()
        with probe.replies():
            for look in (1, 2):
                (status, _, raw), (counted, free) = probe.reply_and_look(
                    lambda: self.post(GOOD),
                    lambda: (sum(self.server._longer_in_flight.values()), free_slots(real, LONGER_LOOK_SLOTS)))
                self.assertEqual(status, 200, raw)
                self.assertEqual(counted, 0, f"look {look} was still counted in flight when its reply arrived")
                self.assertEqual(free, LONGER_LOOK_SLOTS, f"look {look}'s slot was still held when its reply arrived")

    def test_a_look_posted_right_after_one_finishes_is_admitted(self):
        # Three looks fill the device's count (the phone's board runs at most three tasks, the server's cap). One
        # finishes, and the board starts the next task at once: that look must be admitted. It got 429
        # too_many_tasks while the finished look was still counted ("Too many at once" on the phone's row).
        opener = GatedOpener({OPENAI: ("gate", openai_body()), ANTHROPIC: ("gate", anthropic_body())})
        self.server.backend = backend(opener)
        probe, _ = self.probe_the_holds()
        statuses, chained, first = [], [], threading.Lock()

        def look():
            statuses.append(self.post(GOOD)[0])
            if first.acquire(blocking=False):   # the first look back: the next one is posted as soon as it is read
                try:
                    chained.append(self.post(GOOD))
                finally:
                    probe.looked.set()

        with probe.replies():
            threads = [threading.Thread(target=look) for _ in range(3)]
            for thread in threads:
                thread.start()
            deadline = time.monotonic() + 5
            while len(opener.calls) < 6 and time.monotonic() < deadline:   # both arms of the three looks wait
                time.sleep(0.01)
            self.assertEqual(sum(self.server._longer_in_flight.values()), 3)
            opener.routes = {OPENAI: (0.0, openai_body()), ANTHROPIC: (0.0, anthropic_body())}   # the next look's arms
            opener.gate.release()                                                                # one arm answers
            while not chained and time.monotonic() < deadline + 5:
                time.sleep(0.01)
            opener.gate.release(10)                                                              # the other two finish
            for thread in threads:
                thread.join(10)
        self.assertEqual(statuses, [200, 200, 200])
        status, _, raw = chained[0]
        self.assertEqual(status, 200, raw)

    def test_a_look_whose_phone_leaves_frees_its_count_and_slot(self):
        # The phone leaves during the look (the wearer dropped the task, or the app was closed): no reply is sent, so
        # only the handler's finally frees the look's two holds. A count kept there leaves the device one look short
        # until the instance restarts; after three, every look is refused too_many_tasks.
        call = LeavingPhone()   # abandoned: request_cancelled, as the backend does
        self.server.backend.longer_look = call
        call.post(self.server.server_port, self.PATH, self.device, json.dumps(GOOD).encode())
        self.assertEqual(wait_free(self.server._longer_slots, LONGER_LOOK_SLOTS), LONGER_LOOK_SLOTS,
                         "the look kept its slot after its phone left")
        self.assertEqual(self.server._longer_in_flight, {}, "the look was still counted in flight after its phone left")
        self.assertTrue(call.cancelled, "the route never noticed that the phone had left")
        self.assertRegex("\n".join(self.logs),
                         r"\Alonger_look status=499 code=client_gone provider=- arms=- total_ms=\d+\Z")
        self.assertEqual(self.opener.calls, [])

    def test_hourly_cap_and_shared_daily_count(self):
        with patch.object(server_module, "LONGER_LOOK_DEVICE_HOURLY_LIMIT", 2):
            self.assertEqual(self.post(GOOD)[0], 200)
            self.assertEqual(self.post(GOOD)[0], 200)
            status, headers, raw = self.post(GOOD)
            self.assertEqual((status, self.code(raw)), (429, "longer_rate_limited"))
            self.assertEqual(headers["retry-after"], "60")
        self.assertEqual(self.server._quick_day_count, 2)
        self.server.quick_search_daily_cap = 2
        with patch.object(server_module, "LONGER_LOOK_DEVICE_HOURLY_LIMIT", 10):
            status, _, raw = self.post(GOOD)
        self.assertEqual((status, self.code(raw)), (429, "quick_daily_limit"))

    def test_timeout_is_504_and_logged_with_its_code(self):
        self.opener.routes = {OPENAI: ("hang", openai_body()), ANTHROPIC: ("hang", anthropic_body())}
        with patch.object(ai_backend, "LONGER_LOOK_DEADLINE_SECONDS", 0.3):
            status, _, raw = self.post(GOOD)
        self.assertEqual((status, self.code(raw)), (504, "search_timeout"))
        self.assertRegex(self.logs[-1], r"\Alonger_look status=504 code=search_timeout provider=- arms=- total_ms=\d+\Z")

    def test_upstream_failure_is_502(self):
        self.opener.routes = {OPENAI: (0.0, http_error("https://api.openai.com/v1/responses", 500)),
                              ANTHROPIC: (0.0, http_error("https://api.anthropic.com/v1/messages", 500))}
        status, _, raw = self.post(GOOD)
        self.assertEqual((status, self.code(raw)), (502, "upstream_error"))

    def test_quick_route_is_unchanged(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        connection.request("POST", "/api/device/search/quick", body=json.dumps(GOOD).encode(), headers=self.device)
        response = connection.getresponse()
        result = json.loads(response.read())
        connection.close()
        self.assertEqual(response.status, 200)
        self.assertEqual(result["model"], "gpt-6-luna")
        sent = json.loads(next(request.data for request, _ in self.opener.calls if request.host == OPENAI))
        self.assertNotIn("max_tool_calls", sent)
        self.assertEqual(sent["reasoning"], {"effort": "none"})


if __name__ == "__main__":
    unittest.main()
