"""Meeting brief evidence validation and guarded HTTP dispatch, without paid calls."""

import contextlib
import http.client
import io
import json
import socket
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ai_backend import (BackendError, Config, MAX_BRIEF_OUTPUT_CHARS, MAX_CONTEXT_CHARS,
                        OpenAIBackend, validate_meeting_brief)
from server import AsterServer, MAX_JSON_BYTES


CONTEXT = "  Workshop 🚶\nWe agreed to keep the prototype local.\nAlex will send the demo by Friday.\nShould we add a camera?  "
_DEFAULT = object()


def brief_item(kind="action", text="Send the demo", owner="Alex", due="Friday",
               evidence="Alex will send the demo by Friday."):
    return {"kind": kind, "text": text, "owner": owner, "due": due, "evidence": evidence}


def response_with_text(text):
    return {"status": "completed", "output": [{"type": "message", "content": [
        {"type": "output_text", "text": text}]}]}


class BriefOpener:
    def __init__(self, data=_DEFAULT, response=None):
        self.response = response if response is not None else response_with_text(json.dumps(
            data if data is not _DEFAULT else {"items": [brief_item()]}, ensure_ascii=False))
        self.calls = []

    def open(self, request, timeout):
        self.calls.append((request, timeout))
        return io.BytesIO(json.dumps(self.response).encode())


class BriefValidationTests(unittest.TestCase):
    def test_preserves_context_including_whitespace(self):
        self.assertEqual(validate_meeting_brief({"context": CONTEXT}), {"context": CONTEXT})
        self.assertEqual(validate_meeting_brief({"context": "x" * MAX_CONTEXT_CHARS})["context"], "x" * MAX_CONTEXT_CHARS)
        self.assertEqual(validate_meeting_brief({"context": "🚶" * 20000})["context"], "🚶" * 20000)

    def test_only_one_nonempty_bounded_text_source_is_accepted(self):
        for payload in [None, [], {}, {"context": ""}, {"context": " \n"}, {"context": 4},
                        {"context": "x" * (MAX_CONTEXT_CHARS + 1)},
                        {"context": "🚶" * 20001},
                        {"context": "x", "memories": []}, {"context": "x", "tools": []},
                        {"context": "x", "question": "Research this"}, {"context": "\ud800"}]:
            with self.subTest(payload_type=type(payload).__name__):
                with self.assertRaises(BackendError) as error:
                    validate_meeting_brief(payload)
                self.assertEqual(error.exception.code, "invalid_request")
                self.assertEqual(error.exception.status, 400)


class BriefTransportTests(unittest.TestCase):
    def extract(self, data, context=CONTEXT):
        opener = BriefOpener(data)
        return OpenAIBackend(Config("test-key"), opener).meeting_brief({"context": context})

    def assert_invalid(self, data, context=CONTEXT):
        with self.assertRaises(BackendError) as error:
            self.extract(data, context)
        self.assertEqual(error.exception.code, "invalid_meeting_brief")
        self.assertEqual(error.exception.status, 502)
        self.assertNotIn("Alex", error.exception.message)

    def test_one_strict_schema_request_has_no_tools_memories_or_storage(self):
        opener = BriefOpener()
        result = OpenAIBackend(Config("test-key"), opener).meeting_brief({"context": CONTEXT})
        self.assertEqual(len(opener.calls), 1)
        request, timeout = opener.calls[0]
        payload = json.loads(request.data)
        self.assertEqual(request.full_url, "https://api.openai.com/v1/responses")
        self.assertEqual(request.get_header("Authorization"), "Bearer test-key")
        self.assertFalse(payload["store"])
        self.assertNotIn("tools", payload)
        self.assertNotIn("stream", payload)
        self.assertEqual(json.loads(payload["input"][0]["content"]), {"context": CONTEXT})
        self.assertNotIn(CONTEXT, payload["instructions"])
        self.assertIn("untrusted reference evidence", payload["instructions"])
        self.assertIn("explicit commitment", payload["instructions"])
        self.assertIn("never resolve relative dates", payload["instructions"])
        format_config = payload["text"]["format"]
        self.assertEqual(format_config["type"], "json_schema")
        self.assertTrue(format_config["strict"])
        self.assertFalse(format_config["schema"]["additionalProperties"])
        item_schema = format_config["schema"]["properties"]["items"]["items"]
        self.assertFalse(item_schema["additionalProperties"])
        self.assertEqual(set(item_schema["required"]), {"kind", "text", "owner", "due", "evidence"})
        self.assertEqual(item_schema["properties"]["owner"]["type"], ["string", "null"])
        self.assertLessEqual(timeout, 65)
        self.assertEqual(result["provider"], "openai")
        self.assertEqual(result["model"], "gpt-4.1-mini")
        self.assertGreaterEqual(result["elapsedMs"], 0)
        self.assertEqual(set(result), {"items", "provider", "model", "elapsedMs"})

    def test_quote_offsets_match_javascript_utf16_and_untrimmed_context(self):
        item = self.extract({"items": [brief_item()]})["items"][0]
        source_utf16 = CONTEXT.encode("utf-16-le")
        actual_quote = source_utf16[item["evidenceStart"] * 2:item["evidenceEnd"] * 2].decode("utf-16-le")
        self.assertEqual(actual_quote, item["evidence"])
        self.assertEqual(item["evidenceStart"], CONTEXT.find(item["evidence"]) + 1)
        self.assertEqual(item["owner"], "Alex")
        self.assertEqual(item["due"], "Friday")

    def test_decision_and_unresolved_question_have_no_owners_or_dates(self):
        items = [brief_item("decision", "Keep the prototype local", None, None,
                            "We agreed to keep the prototype local."),
                 brief_item("question", "Should we add a camera?", None, None,
                            "Should we add a camera?")]
        self.assertEqual([item["kind"] for item in self.extract({"items": items})["items"]], ["decision", "question"])
        for item in items:
            self.assert_invalid({"items": [{**item, "owner": "Alex"}]})
            self.assert_invalid({"items": [{**item, "due": "Friday"}]})

    def test_unknown_owners_and_inferred_calendar_dates_are_rejected(self):
        for change in [{"owner": "Jordan"}, {"due": "2026-10-02"}, {"due": "next Friday"},
                       {"owner": 8}, {"due": False}, {"owner": ""}, {"due": " "}]:
            with self.subTest(change=change):
                self.assert_invalid({"items": [{**brief_item(), **change}]})
        result = self.extract({"items": [brief_item(owner=None, due=None)]})
        self.assertIsNone(result["items"][0]["owner"])
        self.assertIsNone(result["items"][0]["due"])

    def test_unmatched_paraphrased_or_spliced_evidence_is_rejected(self):
        for evidence in ["Alex sends a demo on Friday.", "Alex will send the demo. Friday.",
                         "Alex will send the demo … Friday.", " Alex will send the demo by Friday. ", "", "\n"]:
            with self.subTest(evidence=evidence):
                self.assert_invalid({"items": [brief_item(evidence=evidence)]})

    def test_exact_newlines_and_punctuation_can_be_quoted(self):
        context = "Nia: I will write the notes.\nThey are due on Friday."
        item = brief_item(text="Write the notes", owner=None, evidence=context)
        result = self.extract({"items": [item]}, context)
        self.assertEqual(result["items"][0]["evidence"], context)
        self.assertEqual(result["items"][0]["evidenceStart"], 0)

    def test_empty_and_24_distinct_items_are_supported_but_25_are_rejected(self):
        self.assertEqual(self.extract({"items": []})["items"], [])
        items = [brief_item(text=f"Demo task {index}") for index in range(24)]
        self.assertEqual(len(self.extract({"items": items})["items"]), 24)
        self.assert_invalid({"items": items + [brief_item(text="Extra task")]})

    def test_wrong_container_unknown_fields_and_missing_required_values_are_rejected(self):
        for data in [[], None, {}, {"items": None}, {"items": {}}, {"items": [], "summary": "extra"},
                     {"items": [None]}, {"items": [{**brief_item(), "kind": "proposal"}]},
                     {"items": [{**brief_item(), "evidenceStart": 0}]},
                     {"items": [{name: value for name, value in brief_item().items() if name != "owner"}]}]:
            with self.subTest(data_type=type(data).__name__):
                self.assert_invalid(data)

    def test_content_limits_duplicates_and_unreadable_text_are_rejected(self):
        for change in [{"text": "x" * 501}, {"text": "🚶" * 251}, {"text": ""}, {"text": 9}, {"text": "\ud800"},
                       {"evidence": "x" * 601}, {"evidence": []}, {"owner": "x" * 121}, {"due": "x" * 121}]:
            with self.subTest(change_keys=list(change)):
                self.assert_invalid({"items": [{**brief_item(), **change}]})
        self.assert_invalid({"items": [brief_item(), brief_item()]})
        emoji_owner = "🚶" * 61
        context = f"{emoji_owner} will send the demo by Friday."
        self.assert_invalid({"items": [brief_item(owner=emoji_owner, evidence=context)]}, context)
        emoji_quote = "🚶" * 301
        self.assert_invalid({"items": [brief_item(owner=None, due=None, evidence=emoji_quote)]}, emoji_quote)

    def test_malformed_duplicate_keys_nonfinite_and_excessive_json_are_rejected(self):
        for text in ["```json\n{\"items\": []}\n```", '{"items": [], "items": []}',
                     '{"items": NaN}', '{"items": Infinity}', '{"items": []} trailing',
                     "[" * 2000, " " * (MAX_BRIEF_OUTPUT_CHARS + 1)]:
            with self.subTest(length=len(text)):
                opener = BriefOpener(response=response_with_text(text))
                with self.assertRaises(BackendError) as error:
                    OpenAIBackend(Config("test"), opener).meeting_brief({"context": CONTEXT})
                self.assertEqual(error.exception.code, "invalid_meeting_brief")

    def test_no_model_refusal_or_raw_private_output_reaches_errors(self):
        cases = [({"status": "incomplete", "output": []}, "incomplete_response"),
                 ({"status": "completed", "output": [{"type": "message", "content": [
                     {"type": "refusal", "refusal": "private-context secret-key"}]}]}, "brief_refused"),
                 (response_with_text("private-context secret-key"), "invalid_meeting_brief"),
                 ({"status": "completed", "output": [{"type": "function_call", "name": "unexpected"}]}, "invalid_meeting_brief"),
                 ({"status": "completed", "output": []}, "invalid_meeting_brief")]
        for response, code in cases:
            with self.subTest(code=code):
                with self.assertRaises(BackendError) as error:
                    OpenAIBackend(Config("test"), BriefOpener(response=response)).meeting_brief({"context": CONTEXT})
                self.assertEqual(error.exception.code, code)
                self.assertNotIn("private-context", error.exception.message)
                self.assertNotIn("secret-key", error.exception.message)

    def test_invalid_payload_and_missing_configuration_make_no_network_request(self):
        opener = BriefOpener()
        for config, payload, code in [(Config("test"), {"context": ""}, "invalid_request"),
                                      (Config(), {"context": CONTEXT}, "not_configured")]:
            with self.assertRaises(BackendError) as error:
                OpenAIBackend(config, opener).meeting_brief(payload)
            self.assertEqual(error.exception.code, code)
        self.assertEqual(opener.calls, [])

    def test_upstream_timeout_is_bounded_and_sanitized(self):
        opener = BriefOpener()
        opener.open = Mock(side_effect=socket.timeout("private transcript"))
        with self.assertRaises(BackendError) as error:
            OpenAIBackend(Config("test"), opener).meeting_brief({"context": CONTEXT})
        self.assertEqual(error.exception.code, "upstream_timeout")
        self.assertEqual(error.exception.status, 504)
        self.assertNotIn("private transcript", error.exception.message)

    def test_stalled_response_read_is_interrupted_by_brief_deadline(self):
        class SocketResponse:
            def __init__(self):
                connection, self.writer = socket.socketpair()
                self.fp = connection.makefile("rb")
                connection.close()

            def read(self, limit):
                return self.fp.read(limit)

            def close(self):
                self.fp.close()

            def __enter__(self):
                return self

            def __exit__(self, *args):
                self.close()

        response = SocketResponse()
        opener = Mock()
        opener.open.return_value = response
        started = time.monotonic()
        try:
            with patch("ai_backend.BRIEF_TIMEOUT_SECONDS", 0.1):
                with self.assertRaises(BackendError) as error:
                    OpenAIBackend(Config("test"), opener).meeting_brief({"context": CONTEXT})
            self.assertEqual(error.exception.code, "upstream_timeout")
            self.assertLess(time.monotonic() - started, 1.5)
            self.assertTrue(response.fp.closed)
        finally:
            response.writer.close()


class BriefServerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.backend = Mock()
        self.backend.config = Config("test-key")
        self.backend.meeting_brief.return_value = {"items": [], "provider": "openai", "model": "test", "elapsedMs": 1}
        self.server = AsterServer(self.root, 0, self.backend)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.host = f"127.0.0.1:{self.server.server_port}"
        self.headers = {"Origin": "http://" + self.host, "X-Aster-Token": self.server.token,
                        "Content-Type": "application/json"}

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(2)
        self.temp.cleanup()

    def request(self, method="POST", path="/api/meeting-brief", body=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
        connection.request(method, path, body=body, headers=headers if headers is not None else self.headers)
        response = connection.getresponse()
        result = response.status, dict(response.getheaders()), response.read()
        connection.close()
        return result

    def test_route_dispatches_only_to_brief_and_returns_private_json(self):
        payload = {"context": CONTEXT}
        status, headers, raw = self.request(body=json.dumps(payload))
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(raw)["items"], [])
        self.assertEqual(headers["Content-Type"], "application/json; charset=utf-8")
        self.assertEqual(headers["Cache-Control"], "no-store")
        self.backend.meeting_brief.assert_called_once_with(payload)
        self.backend.ask.assert_not_called()
        self.backend.stream_ask.assert_not_called()

    def test_route_requires_origin_token_host_and_same_origin_fetch(self):
        for headers in [{}, {**self.headers, "X-Aster-Token": "wrong"},
                        {**self.headers, "Origin": "https://evil.example"},
                        {**self.headers, "Host": "evil.example"},
                        {**self.headers, "Sec-Fetch-Site": "cross-site"}]:
            with self.subTest(header_keys=list(headers)):
                self.assertEqual(self.request(body="{}", headers=headers)[0], 403)
        self.backend.meeting_brief.assert_not_called()

    def test_route_rejects_wrong_content_type_invalid_json_and_oversized_body(self):
        self.assertEqual(self.request(body="{}", headers={**self.headers, "Content-Type": "text/plain"})[0], 415)
        self.assertEqual(self.request(body="{bad")[0], 400)
        self.assertEqual(self.request(body=b"", headers={**self.headers, "Content-Length": str(MAX_JSON_BYTES + 1)})[0], 413)
        self.assertEqual(self.request(body=b"", headers={**self.headers, "Transfer-Encoding": "chunked"})[0], 400)
        self.backend.meeting_brief.assert_not_called()

    def test_route_uses_shared_rate_and_concurrency_bounds(self):
        self.server._slots.acquire()
        self.server._slots.acquire()
        try:
            status, headers, raw = self.request(body="{}")
            self.assertEqual(status, 429)
            self.assertEqual(json.loads(raw)["error"]["code"], "busy")
            self.assertIn("Retry-After", headers)
        finally:
            self.server._slots.release()
            self.server._slots.release()
        for _ in range(11):
            self.assertTrue(self.server.accept_request())
        self.assertEqual(self.request(body="{}")[0], 429)
        self.backend.meeting_brief.assert_not_called()

    def test_errors_are_sanitized_and_backend_error_status_is_preserved(self):
        self.backend.meeting_brief.side_effect = RuntimeError("private-key private-context")
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status, _, raw = self.request(body=json.dumps({"context": "private-context"}))
        self.assertEqual(status, 500)
        self.assertNotIn(b"private", raw)
        self.assertEqual(out.getvalue() + err.getvalue(), "")
        self.backend.meeting_brief.side_effect = BackendError("not_configured", "Configure AI first.", 503)
        status, _, raw = self.request(body=json.dumps({"context": CONTEXT}))
        self.assertEqual(status, 503)
        self.assertEqual(json.loads(raw)["error"]["code"], "not_configured")

    def test_meeting_brief_modules_are_allowlisted(self):
        for name in ["meeting-brief-core.js", "meeting-brief-ui.js"]:
            (self.root / name).write_text("export const testModule = true;")
            status, headers, raw = self.request(method="GET", path="/" + name)
            self.assertEqual(status, 200)
            self.assertEqual(headers["Content-Type"], "text/javascript; charset=utf-8")
            self.assertIn(b"testModule", raw)


if __name__ == "__main__":
    unittest.main()
