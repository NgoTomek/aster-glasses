"""Build A quick search race (docs/BUILD_A_PLAN.md D4, section 3.3.1; BACKLOG A9). Fake openers only: no network."""
import calendar
import email.message
import http.client
import io
import json
import secrets
import threading
import time
import unittest
import urllib.error
from unittest.mock import patch

import ai_backend
from ai_backend import (BackendError, Config, OpenAIBackend, QUICK_SEARCH_INSTRUCTIONS, build_anthropic_quick_request,
                        build_gemini_quick_request, load_config, quick_deadline, quick_gate)
from pairing import PairingRelay
from server import AsterServer

OPENAI_KEY = "sk-fictional-" + "o" * 40
ANTHROPIC_KEY = "sk-ant-fictional-" + "a" * 40
GEMINI_KEY = "AIza" + "g" * 35
NOW = calendar.timegm((2026, 10, 2, 13, 2, 0))
GOOD = {"query": "weather Leeds this afternoon", "timezone": "Europe/London", "place": {"city": "Leeds", "country": "GB"}}


def openai_body(answer="Light rain from 3 pm, around 14 degrees.", unsure=False, facts=("Rain from 3 pm",)):
    text = json.dumps({"answer": answer, "facts": list(facts), "unsure": unsure, "fact": None})
    return {"status": "completed", "service_tier": "priority",
            "output": [{"type": "web_search_call", "status": "completed",
                        "action": {"sources": [{"type": "url", "url": "https://www.metoffice.gov.uk/leeds"}]}},
                       {"type": "message", "content": [{"type": "output_text", "text": text, "annotations": []}]}]}


def anthropic_body(answer="Dry until 4 pm in Leeds, then light rain; 15 degrees.", unsure=False, searches=1, cite=False,
                   facts=("Dry until 4 pm",)):
    if cite:  # the leaked form seen on the bench: the tag inside the JSON string, quotes escaped
        answer = answer.replace("Dry until 4 pm in Leeds", '<cite index="1-2">Dry until 4 pm in Leeds</cite>')
    payload = json.dumps({"answer": answer, "facts": list(facts), "unsure": unsure, "fact": None})
    return {"type": "message", "stop_reason": "end_turn",
            "usage": {"input_tokens": 900, "output_tokens": 80, "server_tool_use": {"web_search_requests": searches}},
            "content": [{"type": "server_tool_use", "id": "srvtoolu_1", "name": "web_search", "input": {"query": "x"}},
                        {"type": "web_search_tool_result", "tool_use_id": "srvtoolu_1",
                         "content": [{"type": "web_search_result", "url": "https://www.bbc.co.uk/weather/leeds",
                                      "title": "BBC Weather - Leeds"}]},
                        {"type": "text", "text": payload,
                         "citations": [{"type": "web_search_result_location", "url": "https://www.metoffice.gov.uk/x",
                                        "title": "Met Office", "cited_text": "dry"}]}]}


def gemini_body(answer="Showers after 5 pm in Leeds, 13 degrees.", searches=2,
                url="https://vertexaisearch.cloud.google.com/grounding-api-redirect/AUZIYQ", title="metoffice.gov.uk"):
    """An Interactions result (shape from providerbench _gemini_interaction): two plain lines with citations."""
    return {"status": "completed", "usage": {"grounding_tool_count": [{"type": "google_search", "search_query_count": searches}]},
            "steps": [{"type": "google_search_call", "arguments": {"queries": ["weather leeds"] * searches}},
                      {"type": "model_output", "content": [{"type": "text", "text": answer + "\nLENS: Showers after 5 pm | 13°C",
                                                            "annotations": [{"type": "url_citation", "url": url,
                                                                             "title": title}]}]}]}


class FakeResponse(io.BytesIO):
    def __init__(self, data):
        super().__init__(json.dumps(data).encode())
        self.headers = email.message.Message()


def http_error(url, code):
    return urllib.error.HTTPError(url, code, "x", email.message.Message(),
                                  io.BytesIO(b'{"error":{"message":"leak sk-upstream-secret Leeds"}}'))


class RoutedOpener:
    """One fake per provider host: {host: (delay_s, body or Exception)}; records every request."""

    def __init__(self, routes):
        self.routes = dict(routes)
        self.calls = []
        self.lock = threading.Lock()
        self.release = threading.Event()

    def hosts(self):
        return [request.host for request, _ in self.calls]

    def open(self, request, timeout):
        with self.lock:
            self.calls.append((request, timeout))
        delay, outcome = self.routes[request.host]
        if delay == "hang":
            self.release.wait(5)
        elif delay:
            time.sleep(delay)
        if isinstance(outcome, BaseException):
            raise outcome
        return FakeResponse(outcome)


def backend(opener, anthropic=True, gemini=False):
    return OpenAIBackend(Config(OPENAI_KEY, anthropic_api_key=ANTHROPIC_KEY if anthropic else "",
                                gemini_api_key=GEMINI_KEY if gemini else ""), opener)


OPENAI = "api.openai.com"
ANTHROPIC = "api.anthropic.com"
GEMINI = "generativelanguage.googleapis.com"


class RaceTests(unittest.TestCase):
    def setUp(self):
        ai_backend._QUICK_DISABLED_UNTIL.clear()

    def tearDown(self):
        ai_backend._QUICK_DISABLED_UNTIL.clear()

    def arms(self, result):
        return {arm["arm"]: arm["gate"] for arm in result["arms"]}

    def test_both_arms_start_at_once_and_the_faster_passing_arm_wins(self):
        opener = RoutedOpener({OPENAI: (0.4, openai_body()), ANTHROPIC: (0.05, anthropic_body())})
        started = time.monotonic()
        result = backend(opener).quick_search(GOOD, now=NOW)
        self.assertLess(time.monotonic() - started, 0.35)  # did not wait for the slower OpenAI arm
        self.assertEqual((result["provider"], result["model"]), ("anthropic", "claude-haiku-4-5"))
        self.assertEqual(self.arms(result), {"openai": "abandoned", "anthropic": "pass", "gemini": "skipped"})
        self.assertEqual(sorted(opener.hosts()), [ANTHROPIC, OPENAI])
        self.assertEqual(result["answer"], "Dry until 4 pm in Leeds, then light rain; 15 degrees.")
        self.assertEqual(result["facts"], ["Dry until 4 pm"])
        # Cited pages first, then the raw search results; ids s1.. like the OpenAI arm.
        self.assertEqual([(s["id"], s["url"]) for s in result["sources"]],
                         [("s1", "https://www.metoffice.gov.uk/x"), ("s2", "https://www.bbc.co.uk/weather/leeds")])
        self.assertEqual(result["image"], None)
        self.assertIsInstance(result["elapsedMs"], int)

    def test_openai_wins_when_it_passes_first(self):
        opener = RoutedOpener({OPENAI: (0.02, openai_body()), ANTHROPIC: (0.5, anthropic_body())})
        result = backend(opener).quick_search(GOOD, now=NOW)
        self.assertEqual((result["provider"], result["model"]), ("openai", "gpt-6-luna"))
        self.assertEqual(self.arms(result)["anthropic"], "abandoned")
        self.assertEqual(result["serviceTier"], "priority")

    def test_an_unsure_first_answer_waits_for_a_passing_arm(self):
        opener = RoutedOpener({OPENAI: (0.02, openai_body("I'm not sure; results disagree.", unsure=True)),
                               ANTHROPIC: (0.3, anthropic_body())})
        result = backend(opener).quick_search(GOOD, now=NOW)
        self.assertEqual(result["provider"], "anthropic")
        self.assertEqual(self.arms(result), {"openai": "fail", "anthropic": "pass", "gemini": "skipped"})

    def test_no_pass_returns_the_first_parsed_answer_after_the_grace(self):
        opener = RoutedOpener({OPENAI: (0.02, openai_body("Not sure, results are old.", unsure=True)),
                               ANTHROPIC: ("hang", anthropic_body())})
        with patch.object(ai_backend, "QUICK_FAIL_GRACE_SECONDS", 0.3):
            started = time.monotonic()
            result = backend(opener).quick_search(GOOD, now=NOW)
        self.assertLess(time.monotonic() - started, 2)
        self.assertEqual((result["provider"], result["unsure"], result["facts"]), ("openai", True, []))
        self.assertEqual(self.arms(result), {"openai": "fail", "anthropic": "abandoned", "gemini": "skipped"})
        opener.release.set()

    def test_one_arm_failing_does_not_fail_the_search(self):
        opener = RoutedOpener({OPENAI: (0.0, http_error("https://api.openai.com/v1/responses", 500)),
                               ANTHROPIC: (0.05, anthropic_body())})
        result = backend(opener).quick_search(GOOD, now=NOW)
        self.assertEqual(result["provider"], "anthropic")
        self.assertEqual(self.arms(result)["openai"], "error")

    def test_all_arms_failing_reports_the_openai_error_sanitized(self):
        opener = RoutedOpener({OPENAI: (0.0, http_error("https://api.openai.com/v1/responses", 401)),
                               ANTHROPIC: (0.0, http_error("https://api.anthropic.com/v1/messages", 529))})
        with self.assertRaises(BackendError) as failure:
            backend(opener).quick_search(GOOD, now=NOW)
        self.assertEqual((failure.exception.code, failure.exception.status), ("upstream_auth", 502))
        self.assertNotIn("secret", failure.exception.message)
        self.assertNotIn("Leeds", failure.exception.message)

    def test_deadline_with_no_answer_is_search_timeout(self):
        opener = RoutedOpener({OPENAI: ("hang", openai_body()), ANTHROPIC: ("hang", anthropic_body())})
        with patch.object(ai_backend, "QUICK_SEARCH_DEADLINE_SECONDS", 0.3):
            started = time.monotonic()
            with self.assertRaises(BackendError) as failure:
                backend(opener).quick_search(GOOD, now=NOW)
        self.assertEqual((failure.exception.code, failure.exception.status), ("search_timeout", 504))
        self.assertLess(time.monotonic() - started, 2)
        self.assertEqual(len(opener.calls), 2)  # one attempt per arm, never retried
        opener.release.set()

    def test_cancel_abandons_every_arm(self):
        opener = RoutedOpener({OPENAI: ("hang", openai_body()), ANTHROPIC: ("hang", anthropic_body())})
        cancel = threading.Event()
        threading.Timer(0.15, cancel.set).start()
        with self.assertRaises(BackendError) as failure:
            backend(opener).quick_search(GOOD, cancel_event=cancel, now=NOW)
        self.assertEqual(failure.exception.code, "request_cancelled")
        opener.release.set()

    def test_absent_keys_and_race_off_keep_todays_single_openai_call(self):
        opener = RoutedOpener({OPENAI: (0.0, openai_body()), ANTHROPIC: (0.0, anthropic_body())})
        result = backend(opener, anthropic=False).quick_search(GOOD, now=NOW)
        self.assertEqual(opener.hosts(), [OPENAI])
        self.assertEqual(self.arms(result), {"openai": "pass", "anthropic": "skipped", "gemini": "skipped"})
        opener = RoutedOpener({OPENAI: (0.0, openai_body()), ANTHROPIC: (0.0, anthropic_body())})
        backend(opener, gemini=True).quick_search(GOOD, now=NOW, environ={"ASTER_QUICK_RACE": "off"})
        self.assertEqual(opener.hosts(), [OPENAI])
        for value, expected in (("", True), ("on", True), ("0", False), ("false", False), ("OFF", False)):
            self.assertIs(ai_backend.quick_race_enabled({"ASTER_QUICK_RACE": value}), expected)
        self.assertIs(ai_backend.quick_race_enabled({}), True)

    def test_openai_and_gemini_start_together_and_haiku_stays_out(self):
        # The race: gpt-6-luna + gemini-3.8-flash from 0 s; Haiku only as Gemini's backup.
        opener = RoutedOpener({OPENAI: (0.4, openai_body()), ANTHROPIC: (0.0, anthropic_body()),
                               GEMINI: (0.05, gemini_body())})
        started = time.monotonic()
        result = backend(opener, gemini=True).quick_search(GOOD, now=NOW)
        self.assertLess(time.monotonic() - started, 0.35)
        self.assertEqual((result["provider"], result["model"]), ("gemini", "gemini-3.8-flash"))
        self.assertEqual(self.arms(result), {"openai": "abandoned", "anthropic": "skipped", "gemini": "pass"})
        self.assertEqual(sorted(opener.hosts()), sorted([GEMINI, OPENAI]))
        self.assertEqual(result["sources"][0]["url"], "https://metoffice.gov.uk/")  # the redirect names its site
        self.assertEqual([arm["arm"] for arm in result["arms"]], ["openai", "gemini", "anthropic"])

    def test_haiku_starts_when_the_gemini_arm_fails(self):
        opener = RoutedOpener({OPENAI: ("hang", openai_body()), ANTHROPIC: (0.02, anthropic_body()),
                               GEMINI: (0.0, http_error("https://generativelanguage.googleapis.com/v1beta/x", 500))})
        started = time.monotonic()
        result = backend(opener, gemini=True).quick_search(GOOD, now=NOW)
        self.assertLess(time.monotonic() - started, 1.0)
        self.assertEqual((result["provider"], result["model"]), ("anthropic", "claude-haiku-4-5"))
        self.assertEqual(self.arms(result), {"openai": "abandoned", "anthropic": "pass", "gemini": "error"})
        opener.release.set()

    def test_a_late_haiku_backup_gets_its_own_grace(self):
        """Review fix: OpenAI fails the gate first, then Gemini errors and Haiku starts; Haiku passing after the
        first grace window (but within its own) wins instead of being abandoned."""
        opener = RoutedOpener({OPENAI: (0.0, openai_body("Not sure.", unsure=True)), ANTHROPIC: (0.25, anthropic_body()),
                               GEMINI: (0.15, http_error("https://generativelanguage.googleapis.com/v1beta/x", 500))})
        # S1023: the backup's own window is QUICK_BACKUP_GRACE_SECONDS from its launch (C11: 4.5 s in production).
        with patch.object(ai_backend, "QUICK_FAIL_GRACE_SECONDS", 0.3), \
                patch.object(ai_backend, "QUICK_BACKUP_GRACE_SECONDS", 0.3):
            result = backend(opener, gemini=True).quick_search(GOOD, now=NOW)
        self.assertEqual(result["provider"], "anthropic")
        self.assertEqual(self.arms(result), {"openai": "fail", "anthropic": "pass", "gemini": "error"})

    def test_gemini_failing_its_gate_does_not_start_haiku(self):
        opener = RoutedOpener({OPENAI: (0.2, openai_body()), ANTHROPIC: (0.0, anthropic_body()),
                               GEMINI: (0.0, gemini_body("UNSURE: results disagree."))})
        result = backend(opener, gemini=True).quick_search(GOOD, now=NOW)
        self.assertEqual(result["provider"], "openai")
        self.assertNotIn(ANTHROPIC, opener.hosts())
        self.assertEqual(self.arms(result), {"openai": "pass", "anthropic": "skipped", "gemini": "fail"})

    def test_without_a_gemini_key_haiku_is_the_second_arm_from_the_start(self):
        opener = RoutedOpener({OPENAI: (0.3, openai_body()), ANTHROPIC: (0.02, anthropic_body()),
                               GEMINI: (0.0, gemini_body())})
        result = backend(opener, gemini=False).quick_search(GOOD, now=NOW)
        self.assertEqual(result["provider"], "anthropic")
        self.assertNotIn(GEMINI, opener.hosts())
        self.assertEqual(self.arms(result)["gemini"], "skipped")

    def test_a_rejected_gemini_key_disables_the_arm_for_ten_minutes(self):
        url = "https://generativelanguage.googleapis.com/v1beta/models/x"
        for status in (400, 401, 403):
            ai_backend._QUICK_DISABLED_UNTIL.clear()
            opener = RoutedOpener({OPENAI: (0.0, http_error("https://api.openai.com/v1/responses", 500)),
                                   ANTHROPIC: (0.0, http_error("https://api.anthropic.com/v1/messages", 500)),
                                   GEMINI: (0.0, http_error(url, status))})
            with self.assertRaises(BackendError):
                backend(opener, gemini=True).quick_search(GOOD, now=NOW)
            self.assertTrue(ai_backend._quick_arm_disabled("gemini"))
        opener = RoutedOpener({OPENAI: (0.0, openai_body("Not sure.", unsure=True)), ANTHROPIC: (0.0, anthropic_body(unsure=True)),
                               GEMINI: (0.0, gemini_body())})
        with patch.object(ai_backend, "QUICK_FAIL_GRACE_SECONDS", 0.1):
            result = backend(opener, gemini=True).quick_search(GOOD, now=NOW)
        self.assertNotIn(GEMINI, opener.hosts())
        self.assertEqual(self.arms(result)["gemini"], "skipped")
        # A server error (500) does not disable it.
        ai_backend._QUICK_DISABLED_UNTIL.clear()
        opener = RoutedOpener({OPENAI: (0.0, http_error("https://api.openai.com/v1/responses", 500)),
                               ANTHROPIC: (0.0, http_error("https://api.anthropic.com/v1/messages", 500)),
                               GEMINI: (0.0, http_error(url, 500))})
        with self.assertRaises(BackendError):
            backend(opener, gemini=True).quick_search(GOOD, now=NOW)
        self.assertFalse(ai_backend._quick_arm_disabled("gemini"))

    def test_disable_event_is_reported_without_detail(self):
        url = "https://generativelanguage.googleapis.com/v1beta/models/x"
        opener = RoutedOpener({OPENAI: ("hang", openai_body()), ANTHROPIC: ("hang", anthropic_body()),
                               GEMINI: (0.0, http_error(url, 400))})
        opener.routes[OPENAI] = (0.3, openai_body())
        result = backend(opener, gemini=True).quick_search(GOOD, now=NOW)
        self.assertEqual(result["_events"], ["quick_arm_disabled arm=gemini status=400"])
        opener.release.set()


class ProviderRequestTests(unittest.TestCase):
    def test_anthropic_request_is_the_bench_arm(self):
        body = build_anthropic_quick_request(ai_backend.validate_quick_search(GOOD), now=NOW)
        self.assertEqual(body["model"], "claude-haiku-4-5")
        self.assertEqual(body["max_tokens"], 700)
        self.assertEqual(body["system"], QUICK_SEARCH_INSTRUCTIONS + ai_backend.QUICK_JSON_SUFFIX + " Search the web first.")
        self.assertEqual(body["tools"], [{"type": "web_search_20250305", "name": "web_search", "max_uses": 2,
                                          "user_location": {"type": "approximate", "city": "Leeds", "country": "GB",
                                                            "timezone": "Europe/London"}}])
        self.assertEqual(body["messages"], [{"role": "user", "content": "weather Leeds this afternoon\n\n(Local time: "
                                                                       "Fri 2 Oct 14:02, Europe/London. Place: Leeds, GB.)"}])
        no_place = build_anthropic_quick_request(ai_backend.validate_quick_search({"query": "q", "timezone": "UTC"}), now=NOW)
        self.assertEqual(no_place["tools"][0]["user_location"], {"type": "approximate", "timezone": "UTC"})
        self.assertIn("do not guess one", no_place["messages"][0]["content"])

    def test_provider_headers_and_hosts_are_fixed(self):
        opener = RoutedOpener({OPENAI: ("hang", openai_body()), ANTHROPIC: (0.0, anthropic_body()),
                               GEMINI: (0.0, gemini_body())})
        backend(opener, gemini=False).quick_search(GOOD, now=NOW)
        opener.release.set()
        request = next(request for request, _ in opener.calls if request.host == ANTHROPIC)
        self.assertEqual(request.full_url, "https://api.anthropic.com/v1/messages")
        self.assertEqual(request.get_header("X-api-key"), ANTHROPIC_KEY)
        self.assertEqual(request.get_header("Anthropic-version"), "2023-06-01")
        self.assertIsNone(request.get_header("Authorization"))
        openai_request = next(request for request, _ in opener.calls if request.host == OPENAI)
        self.assertEqual(openai_request.get_header("Authorization"), "Bearer " + OPENAI_KEY)
        self.assertIsNone(openai_request.get_header("X-api-key"))
        backend_ = backend(RoutedOpener({}), gemini=True)
        with self.assertRaises(ValueError):
            backend_._request("../other", b"{}", "application/json", 1, provider="anthropic")
        with self.assertRaises(KeyError):
            backend_._request("x", b"{}", "application/json", 1, provider="https://evil.example/")

    def test_gemini_request_shape_and_header(self):
        body = build_gemini_quick_request(ai_backend.validate_quick_search(GOOD), now=NOW)
        self.assertEqual(body["tools"], [{"type": "google_search"}])
        self.assertEqual(body["model"], "gemini-3.8-flash")
        self.assertEqual(body["generation_config"], {"thinking_level": "low", "max_output_tokens": 1024})
        self.assertIs(body["store"], False)
        self.assertIn("LENS: ", body["system_instruction"])
        self.assertTrue(body["input"].startswith("weather Leeds this afternoon\n\n(Local time: "))
        opener = RoutedOpener({OPENAI: (0.0, http_error("https://api.openai.com/v1/responses", 500)),
                               ANTHROPIC: (0.0, http_error("https://api.anthropic.com/v1/messages", 500)),
                               GEMINI: (0.0, gemini_body())})
        backend(opener, gemini=True).quick_search(GOOD, now=NOW)
        request = next(request for request, _ in opener.calls if request.host == GEMINI)
        self.assertEqual(request.full_url, "https://generativelanguage.googleapis.com/v1beta/interactions")
        self.assertEqual(request.get_header("X-goog-api-key"), GEMINI_KEY)

    def test_keys_come_from_the_environment_only_and_are_hidden(self):
        config = load_config(ai_backend.Path("/nonexistent-aster"), {"OPENAI_API_KEY": OPENAI_KEY,
                                                                     "ANTHROPIC_API_KEY": " " + ANTHROPIC_KEY + "\n",
                                                                     "GEMINI_API_KEY": GEMINI_KEY})
        self.assertEqual((config.anthropic_api_key, config.gemini_api_key), (ANTHROPIC_KEY, GEMINI_KEY))
        for key in (OPENAI_KEY, ANTHROPIC_KEY, GEMINI_KEY):
            self.assertNotIn(key, repr(config))
        bad = load_config(ai_backend.Path("/nonexistent-aster"), {"OPENAI_API_KEY": OPENAI_KEY,
                                                                  "ANTHROPIC_API_KEY": "bad key\x00"})
        self.assertEqual(bad.anthropic_api_key, "")  # malformed = absent: OpenAI-only, never a crash
        self.assertEqual(load_config(ai_backend.Path("/nonexistent-aster"), {}).anthropic_api_key, "")


class NoLiteralKeysTests(unittest.TestCase):
    def test_no_provider_key_is_written_into_the_backend_source(self):
        import re
        from pathlib import Path
        pattern = re.compile(r"sk-(?:ant-)?[A-Za-z0-9_-]{24,}|AIza[0-9A-Za-z_-]{30,}")
        root = Path(ai_backend.__file__).resolve().parent
        for path in sorted(root.iterdir()):
            if path.is_file() and path.suffix in {".py", ".js", ".html", ".json", ".md", ".txt", ".sh"}:
                self.assertIsNone(pattern.search(path.read_text(encoding="utf-8", errors="replace")), path.name)


class ExtractionTests(unittest.TestCase):
    def test_cite_markup_is_stripped_keeping_the_words(self):
        result = ai_backend._extract_anthropic_quick(anthropic_body(cite=True))
        self.assertEqual(result["answer"], "Dry until 4 pm in Leeds, then light rain; 15 degrees.")
        self.assertEqual(ai_backend._quick_clean('<cite index="3-1,3-2">Open till 6</cite> today'), "Open till 6 today")
        self.assertEqual(ai_backend._quick_clean("<CITE>x</CITE>"), "x")

    def test_anthropic_without_a_search_or_json_fails_closed(self):
        with self.assertRaises(BackendError) as failure:
            ai_backend._extract_anthropic_quick(anthropic_body(searches=0))
        self.assertEqual(failure.exception.code, "search_not_run")
        body = anthropic_body()
        body["content"][-1]["text"] = "Sorry, here is some prose."
        with self.assertRaises(BackendError) as failure:
            ai_backend._extract_anthropic_quick(body)
        self.assertEqual(failure.exception.code, "invalid_upstream_response")
        body = anthropic_body()
        body["stop_reason"] = "refusal"
        with self.assertRaises(BackendError) as failure:
            ai_backend._extract_anthropic_quick(body)
        self.assertEqual(failure.exception.code, "search_refused")
        body = anthropic_body()
        body["content"][-1]["text"] = "```json\n" + body["content"][-1]["text"] + "\n```"
        self.assertEqual(ai_backend._extract_anthropic_quick(body)["facts"], ["Dry until 4 pm"])

    def test_gemini_needs_grounding(self):
        with self.assertRaises(BackendError) as failure:
            body = gemini_body(searches=0)
            body["steps"] = body["steps"][1:]
            ai_backend._extract_gemini_quick(body)
        self.assertEqual(failure.exception.code, "search_not_run")
        result = ai_backend._extract_gemini_quick(gemini_body())
        self.assertEqual(result["answer"], "Showers after 5 pm in Leeds, 13 degrees.")
        self.assertEqual(result["facts"], ["Showers after 5 pm", "13°C"])
        unsure = ai_backend._extract_gemini_quick(gemini_body("UNSURE: results disagree on the time."))
        self.assertEqual((unsure["unsure"], unsure["answer"], unsure["facts"]), (True, "results disagree on the time.", []))
        # A redirect whose title is not a site is dropped; an ordinary https citation is kept as it is.
        self.assertEqual(ai_backend._extract_gemini_quick(gemini_body(title="Weather today"))["sources"], [])
        kept = ai_backend._extract_gemini_quick(gemini_body(url="https://www.bbc.co.uk/weather", title="BBC"))
        self.assertEqual(kept["sources"][0]["url"], "https://www.bbc.co.uk/weather")

    def test_unsafe_sources_are_dropped(self):
        body = anthropic_body()
        body["content"][1]["content"] = [{"url": "javascript:alert(1)", "title": "x"}, {"url": "https://a.example/1"}]
        body["content"][-1]["citations"] = [{"url": "https://user:pw@evil.example/"}]
        result = ai_backend._extract_anthropic_quick(body)
        self.assertEqual([s["url"] for s in result["sources"]], ["https://a.example/1"])

    def test_gate_is_the_bench_rule(self):
        source = [{"url": "https://x.example", "feed": None}]
        self.assertEqual(quick_gate({"answer": "Rain from 3 pm today.", "unsure": False, "sources": source}), (True, "pass"))
        self.assertEqual(quick_gate({"answer": "Rain from 3 pm today.", "unsure": True, "sources": source})[1], "unsure")
        self.assertEqual(quick_gate({"answer": "I couldn't find the times today.", "sources": source})[1], "hedge")
        self.assertEqual(quick_gate({"answer": "Yes, open.", "sources": source})[1], "not_concrete")
        self.assertEqual(quick_gate({"answer": "Open until 9.", "sources": source})[0], True)
        self.assertEqual(quick_gate({"answer": "Rain from 3 pm today.", "sources": []})[1], "no_source")
        self.assertEqual(quick_gate({"answer": "Rain from 3 pm today.", "sources": [{"url": "http://x.example"}]})[1], "no_source")
        self.assertEqual(quick_gate({"answer": "Rain from 3 pm today.", "sources": [{"url": None, "feed": "oai-weather"}]})[0], True)
        self.assertEqual(quick_gate(None), (False, "no_result"))

    def test_long_hero_is_shortened_at_a_separator_never_cut(self):
        facts = ai_backend._quick_facts
        self.assertEqual(facts(["Rain from 3 pm · then dry later", "14°C"]), ["Rain from 3 pm", "14°C"])
        self.assertEqual(facts(["£4.50 a flat white, at Pret Leeds"]), ["£4.50 a flat white"])
        self.assertEqual(facts(["Open till 6 pm (closes early Sun)"]), ["Open till 6 pm"])
        self.assertEqual(facts(["x" * 21, "fine"]), [])                      # no separator: no card, never a cut hero
        self.assertEqual(facts(["See bbc.co.uk for the latest", "ok"]), [])  # unsafe hero, shortened or not
        self.assertEqual(facts(["a · " + "b" * 30]), [])                     # a 1-character head is not a hero

    def test_deadline_by_query_length(self):
        self.assertEqual(quick_deadline("x" * 60), 12)
        self.assertEqual(quick_deadline("x" * 61), 20)
        opener = RoutedOpener({OPENAI: (0.0, openai_body())})
        backend(opener, anthropic=False).quick_search({**GOOD, "query": "y" * 91}, now=NOW)
        self.assertLessEqual(opener.calls[0][1], 20)
        self.assertGreater(opener.calls[0][1], 12)


class RaceRouteTests(unittest.TestCase):
    PATH = "/api/device/search/quick"

    def setUp(self):
        ai_backend._QUICK_DISABLED_UNTIL.clear()
        self.relay = PairingRelay(clock=lambda: 1000)
        self.opener = RoutedOpener({OPENAI: (0.2, openai_body()), ANTHROPIC: (0.0, anthropic_body())})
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
        ai_backend._QUICK_DISABLED_UNTIL.clear()

    def test_route_returns_provider_arms_server_timing_and_logs_codes_only(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        connection.request("POST", self.PATH, body=json.dumps(GOOD).encode(), headers=self.device)
        response = connection.getresponse()
        raw = response.read()
        headers = {key.lower(): value for key, value in response.getheaders()}
        connection.close()
        self.assertEqual(response.status, 200)
        result = json.loads(raw)
        self.assertEqual(result["provider"], "anthropic")
        self.assertNotIn("_events", result)
        self.assertEqual([arm["arm"] for arm in result["arms"]], ["openai", "gemini", "anthropic"])
        self.assertRegex(headers["server-timing"], r"\Aquick;dur=\d+, openai;dur=\d+, anthropic;dur=\d+\Z")
        self.assertEqual(len(self.logs), 1)
        # S1023 (design 2.5): the arms that returned add their search count; codes and counts only.
        self.assertRegex(self.logs[0], r"\Aquick_search status=200 provider=anthropic total_ms=\d+ "
                                       r"arms=openai:abandoned:\d+,gemini:skipped:-,anthropic:pass:\d+ "
                                       r"searches=anthropic:1\Z")
        for secret in ("Leeds", "weather", OPENAI_KEY, ANTHROPIC_KEY, "Dry until"):
            self.assertNotIn(secret, self.logs[0])
        self.assertNotIn(ANTHROPIC_KEY.encode(), raw)

    def test_failure_is_logged_with_its_code(self):
        self.opener.routes = {OPENAI: (0.0, http_error("https://api.openai.com/v1/responses", 500)),
                              ANTHROPIC: (0.0, http_error("https://api.anthropic.com/v1/messages", 500))}
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        connection.request("POST", self.PATH, body=json.dumps(GOOD).encode(), headers=self.device)
        response = connection.getresponse()
        self.assertEqual((response.status, json.loads(response.read())["error"]["code"]), (502, "upstream_error"))
        connection.close()
        self.assertRegex(self.logs[0], r"\Aquick_search status=502 code=upstream_error total_ms=\d+\Z")


if __name__ == "__main__":
    unittest.main()
