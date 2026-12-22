#!/usr/bin/env python3
"""Tests for the hands wire contract v1 (cloud-bridge build plan, step P0).

docs/cloud-bridge/WIRE.md is the contract between the phone, aster-api's hands lane and the bridge on Aster's
machine. ios/AsterPocketTests/Fixtures/hands-wire-v1.json holds a synthetic example of every body on that wire; the
phone's hostless tests, the backend lane tests and the bridge tests all read it. These tests keep the two files in
step: every wire type has an example with exactly the keys WIRE.md lists, the limits block in WIRE.md equals the
fixture's limits, every example fits those limits, the examples tell one consistent story, and the fixture is
synthetic and free of secrets.
Run: python3 tools/test_hands_wire_fixture.py
"""

from __future__ import annotations

import json
import re
import unicodedata
import unittest
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WIRE = ROOT / "docs" / "cloud-bridge" / "WIRE.md"
FIXTURE = ROOT / "ios" / "AsterPocketTests" / "Fixtures" / "hands-wire-v1.json"

# The handoff's secret scan (docs/next/MAC_MINI_HANDOFF.md, "The secret scan"), the same alternatives.
SECRET_SCAN = re.compile(r"sk-[A-Za-z0-9_-]{20,}|sk-ant-[A-Za-z0-9_-]{10,}|AIza[0-9A-Za-z_-]{30,}"
                         r"|-----BEGIN [A-Z ]*PRIVATE KEY|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{20,}"
                         r"|AKIA[0-9A-Z]{16}|xai-[A-Za-z0-9]{20,}|gsk_[A-Za-z0-9]{20,}")

# Names, places, machines, sites and hosts from the design's own examples (docs/wave2/cloud-bridge-design.md).
DESIGN_PEOPLE = {"Sam Patel"}
DESIGN_CITIES = {"London"}
DESIGN_MACHINES = {"aster-machine", "mac-standin"}
DESIGN_SOURCES = {"Google Flights", "Skyscanner"}
DESIGN_URL_HOSTS = {"www.google.com", "www.skyscanner.net"}

UP_TYPES = ("started", "progress", "question", "confirm", "resolved", "result", "failed", "cancelled", "notice", "log")
DOWN_TYPES = ("job", "answer", "approve", "steer", "cancel", "stop_all", "resume")

UP_EVENT = {"seq", "jobId", "type", "at", "bridgeAt", "body"}
DOWN_EVENT = {"seq", "jobId", "type", "at", "body"}
POSTED_EVENT = {"id", "jobId", "type", "bridgeAt", "body"}
UP_BODY = {
    "started": {"runtime", "sessionLabel"},
    "progress": {"step", "found", "slot"},
    "question": {"ref", "header", "question", "options", "multi", "other", "expiresAt"},
    "confirm": {"ref", "verb", "title", "target", "recipients", "preview", "risk", "source", "expiresAt"},
    "resolved": {"ref", "outcome", "by"},
    "result": {"hero", "label", "rows", "summary", "sources", "checkedAt", "confidence", "private", "stoppedAt"},
    "failed": {"code", "text"},
    "cancelled": {"by"},
    "notice": {"code", "header", "aborted", "cronPaused"},
    "log": {"text"},
}
DOWN_BODY = {
    "job": {"no", "request", "label", "understood", "kind", "heard", "context", "limits", "offRecord"},
    "answer": {"ref", "choice", "label", "text"},
    "approve": {"ref", "decision", "voided"},
    "steer": {"text", "extend", "limits"},
    "cancel": set(),
    "stop_all": set(),
    "resume": set(),
}
JOB_VIEW = {"jobId", "no", "state", "kind", "label", "understood", "createdAt", "startedAt", "closedAt", "lastStep",
            "found", "pending", "result", "error", "limits"}
JOB_LIMITS = {"softSec", "wrapSec", "hardSec", "extended"}
PENDING = {"question": UP_BODY["question"] | {"kind", "decided"}, "confirm": UP_BODY["confirm"] | {"kind", "decided"}}
MACHINE = {"state", "bridgeId", "name", "runtime", "version", "runtimeVersion", "gateway", "admin", "update", "updateAt",
           "lastSeen"}
CONTEXT = {"timezone", "local", "city"}
ERROR = {"error"}

# route name -> (side, method, path, request key sets (alternatives; None for a GET), reply key sets (alternatives))
ROUTES = {
    "status": ("device", "GET", "/api/device/hands/status", None, [{"lane", "halted", "open", "upSeq", "machine", "limits"}]),
    "create": ("device", "POST", "/api/device/hands/jobs",
               [{"clientJobId", "kind", "label", "understood", "request", "heard", "context", "offRecord"}],
               [{"job", "machine"}]),
    "jobs": ("device", "GET", "/api/device/hands/jobs", None, [{"jobs", "upSeq"}]),
    "events": ("device", "GET", "/api/device/hands/events", None,
               [{"events", "next", "resync", "halted", "machine", "retryAfterMs"}]),
    "decide": ("device", "POST", "/api/device/hands/decide",
               [{"jobId", "ref", "kind", "choice", "text", "source", "clientId"},
                {"jobId", "ref", "kind", "decision", "source", "shownMs", "clientId"}],
               [{"ok"}]),
    "steer": ("device", "POST", "/api/device/hands/steer", [{"jobId", "text", "extend", "clientId"}], [{"ok", "hardSec"}]),
    "cancel": ("device", "POST", "/api/device/hands/cancel", [{"jobId", "clientId"}], [{"ok", "state"}]),
    "stop_all": ("device", "POST", "/api/device/hands/stop_all", [{"clientId", "source"}], [{"ok", "jobs", "halted"}]),
    "resume": ("device", "POST", "/api/device/hands/resume", [{"clientId"}], [{"ok", "halted"}]),
    "pair_claim": ("device", "POST", "/api/device/hands/pair/claim", [{"code"}],
                   [{"name", "runtime", "version", "words", "replaces", "expiresIn"}]),
    "pair_approve": ("device", "POST", "/api/device/hands/pair/approve", [{"code", "approve"}], [{"bridge", "declined"}]),
    "bridges": ("device", "GET", "/api/device/hands/bridges", None, [{"bridges"}]),
    "revoke": ("device", "POST", "/api/device/hands/bridges/revoke", [{"bridgeId"}], [{"ok"}]),
    "pair_start": ("bridge", "POST", "/api/bridge/pair/start", [{"name", "runtime", "version", "tokenHash"}],
                   [{"code", "words", "expiresIn"}]),
    "pair_poll": ("bridge", "POST", "/api/bridge/pair/poll", [{"code"}], [{"status", "bridgeId", "fromSeq"}]),
    "inbox": ("bridge", "GET", "/api/bridge/inbox", None, [{"events", "next", "halted", "retryAfterMs"}]),
    "bridge_events": ("bridge", "POST", "/api/bridge/events", [{"events"}], [{"accepted", "duplicates", "closed", "upSeq"}]),
    "heartbeat": ("bridge", "POST", "/api/bridge/heartbeat",
                  [{"version", "runtime", "runtimeVersion", "gateway", "running", "queued", "admin", "update", "updateAt",
                    "warnings"}],
                  [{"ok", "halted", "serverTime"}]),
}

# Every error code a hands client can see (WIRE.md "Errors"), including what a server without the lane answers.
ERROR_CODES = {"invalid_request", "bridge_unknown", "bridge_revoked", "native_only", "device_scope", "device_required",
               "assistant_pair_required", "device_disconnected", "bridge_scope", "not_found", "job_not_found",
               "ref_not_found", "pairing_not_found", "hands_halted", "machine_not_paired", "machine_offline",
               "too_many_jobs", "already_resolved", "job_closed", "ref_expired", "pairing_expired", "length_required",
               "request_too_large", "invalid_content_type", "hands_rate_limited", "pair_rate_limited",
               "connection_unavailable", "auth_required", "invalid_token"}

OPEN_STATES = {"queued", "running", "needs_you", "stalled", "cancelling", "stopping"}
CLOSED_STATES = {"done", "failed", "cancelled", "stopped"}
KINDS = {"prices", "lookup", "errand", "other"}

UTC_MS = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$")
LOCAL = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$")
UUID4 = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
JOB_ID = re.compile(r"^j_[0-9a-f]{16}$")
REF = re.compile(r"^[qc]_[0-9a-f]{12}$")
BRIDGE_ID = re.compile(r"^b_[0-9a-f]{12}$")
URL = re.compile(r"[A-Za-z][A-Za-z0-9+.-]*://[^\s\"'<>]+")
BARE_DOMAIN = re.compile(r"(?i)\b(?:www\.)?[a-z0-9-]+\.(?:com|net|org|io|app|dev|uk|co)\b")
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")
PHONE = re.compile(r"\+\d[\d ]{7,}|\b0\d{9,10}\b")
IPV4 = re.compile(r"\b\d{1,3}(?:\.\d{1,3}){3}\b")
CONTROL = re.compile(r"[\u0000-\u001f\u007f-\u009f]")


def load_fixture():
    return json.loads(FIXTURE.read_text(encoding="utf-8"))


def wire_text():
    return WIRE.read_text(encoding="utf-8")


def json_blocks(text):
    return [json.loads(block) for block in re.findall(r"^```json\n(.*?)^```", text, re.S | re.M)]


def section(text, title):
    """The body of the '## N. <title>…' section of WIRE.md."""
    match = re.search(r"^## \d+\. " + re.escape(title) + r".*?$(.*?)(?=^## |\Z)", text, re.S | re.M)
    if match is None:
        raise AssertionError(f"WIRE.md has no section titled {title!r}")
    return match.group(1)


def table_rows(text, first_cell):
    """Rows of a markdown table whose first cell matches `first_cell` (a regex with one group)."""
    rows = {}
    for line in text.splitlines():
        match = re.match(r"^\| " + first_cell + r" \|", line)
        if match:
            rows.setdefault(match.group(1), []).append(line)
    return rows


def cells(row):
    """The cells of one markdown table row (an escaped \\| stays inside its cell)."""
    return [cell.strip() for cell in re.split(r"(?<!\\)\|", row)[1:-1]]


def top_keys(block):
    """The top-level keys of one WIRE.md body, as {"a":1,"b":{"c":2},"d":[{"e":3}]} or set-style {"jobId","ref"}: quoted
    names at depth 1 followed by ':', or standing alone between '{' or ',' and ',' or '}'."""
    text = block.replace("\\|", "|")
    keys, depth, index = set(), 0, 0
    while index < len(text):
        char = text[index]
        if char == '"':
            end = text.index('"', index + 1)
            before, after = text[:index].rstrip()[-1:], text[end + 1:end + 2]
            if depth == 1 and (after == ":" or (before in ("{", ",") and after in (",", "}"))):
                keys.add(text[index + 1:end])
            index = end + 1
            continue
        depth += char in "{["
        depth -= char in "}]"
        index += 1
    return keys


def bodies_in(cell):
    """The key sets of every backticked {...} body in one table cell."""
    return [top_keys(block) for block in re.findall(r"`([^`]*)`", cell) if block.startswith("{")]


def walk(value, path="$"):
    """Every (path, string) in a JSON value."""
    if isinstance(value, str):
        yield path, value
    elif isinstance(value, dict):
        for key, item in value.items():
            yield f"{path}.{key}", key
            yield from walk(item, f"{path}.{key}")
    elif isinstance(value, list):
        for index, item in enumerate(value):
            yield from walk(item, f"{path}[{index}]")


def stamp(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00"))


def routes_by_name(fx):
    return {route["name"]: route for route in fx["routes"]}


def examples(fx, name):
    return routes_by_name(fx)[name]["examples"]


def job_views(fx):
    """(where, JobView) for every JobView in the fixture's replies."""
    views = []
    for example in examples(fx, "create"):
        views.append(("create", example["reply"]["job"]))
    for example in examples(fx, "jobs"):
        views.extend(("jobs", view) for view in example["reply"]["jobs"])
    return views


class HandsWireFixtureTests(unittest.TestCase):
    maxDiff = None

    def setUp(self):
        self.fx = load_fixture()
        self.limits = self.fx["limits"]

    # -- the plan's three tests (P0 tests_first) -------------------------------------------------------------------

    def test_every_wire_type_has_a_fixture(self):
        fx = self.fx
        up = fx["up"]
        self.assertEqual({event["type"] for event in up}, set(UP_TYPES), "every up type, and no other, in the up stream")
        questions = [event["body"] for event in up if event["type"] == "question"]
        self.assertTrue({0, 1, 4} <= {len(body["options"]) for body in questions}, "questions with 0, 1 and 4 options")
        verbs = {event["body"]["verb"] for event in up if event["type"] == "confirm"}
        self.assertTrue({"send", "post", "allow", "delete"} <= verbs, "confirms with the verbs send, post, allow, delete")
        resolved = [event["body"] for event in up if event["type"] == "resolved"]
        self.assertTrue({"answered", "approved", "denied", "rejected"} <= {body["outcome"] for body in resolved})
        self.assertTrue({"aster", "timeout"} <= {body["by"] for body in resolved}, "resolved by aster and by timeout")
        self.assertEqual({event["type"] for event in fx["down"]}, set(DOWN_TYPES), "every down type in the down stream")

        for event in up:
            self.assertEqual(set(event), UP_EVENT, f"up seq {event['seq']}")
            self.assertEqual(set(event["body"]), UP_BODY[event["type"]], f"up seq {event['seq']} {event['type']}")
        for event in fx["down"]:
            self.assertEqual(set(event), DOWN_EVENT, f"down seq {event['seq']}")
            self.assertEqual(set(event["body"]), DOWN_BODY[event["type"]], f"down seq {event['seq']} {event['type']}")
            if event["type"] == "job":
                self.assertEqual(set(event["body"]["context"]), CONTEXT)
                self.assertEqual(set(event["body"]["limits"]), JOB_LIMITS)
            if event["type"] == "steer":
                self.assertEqual(set(event["body"]["limits"]), JOB_LIMITS)

        names = routes_by_name(fx)
        self.assertEqual(set(names), set(ROUTES), "one fixture entry per route")
        for name, (side, method, path, requests, replies) in ROUTES.items():
            route = names[name]
            self.assertEqual((route["side"], route["method"], route["path"]), (side, method, path), name)
            self.assertTrue(route["examples"], f"{name} has an example")
            for example in route["examples"]:
                self.assertEqual(set(example), {"query", "body", "status", "reply"}, name)
                if requests is None:
                    self.assertIsNone(example["body"], f"{name} is a GET")
                else:
                    self.assertIn(set(example["body"]), requests, f"{name} request keys")
                self.assertIn(set(example["reply"]), replies, f"{name} reply keys")
        for example in examples(fx, "create"):
            self.assertEqual(set(example["body"]["context"]), CONTEXT)
        for example in examples(fx, "bridge_events"):
            for event in example["body"]["events"]:
                self.assertEqual(set(event), POSTED_EVENT)
                self.assertEqual(set(event["body"]), UP_BODY[event["type"]])

        views = job_views(fx)
        self.assertTrue(views, "a JobView")
        for where, view in views:
            self.assertEqual(set(view), JOB_VIEW, where)
            self.assertEqual(set(view["limits"]), JOB_LIMITS, where)
            if view["pending"] is not None:
                self.assertEqual(set(view["pending"]), PENDING[view["pending"]["kind"]], where)
        self.assertTrue(any(view["pending"] is not None for _, view in views), "a JobView with a pending item")
        status_replies = [example["reply"] for example in examples(fx, "status")]
        self.assertTrue(status_replies, "a status reply")
        machines = [reply["machine"] for reply in status_replies]
        machines += [example["reply"]["machine"] for name in ("create", "events") for example in examples(fx, name)]
        for machine in machines:
            self.assertEqual(set(machine), MACHINE)
        self.assertTrue({"online", "never"} <= {machine["state"] for machine in machines})

        self.assertEqual({entry["code"] for entry in fx["errors"]}, ERROR_CODES, "an envelope for every error code")
        for entry in fx["errors"]:
            self.assertEqual(set(entry), {"status", "code", "server", "routes", "reply"}, entry["code"])
            self.assertEqual(set(entry["reply"]), ERROR)
            self.assertEqual(set(entry["reply"]["error"]), {"code", "message"})
            self.assertEqual(entry["reply"]["error"]["code"], entry["code"])
            self.assertIn(entry["server"], {"lane", "no_lane_code"})
            self.assertTrue(entry["routes"] == ["*"] or set(entry["routes"]) <= set(ROUTES), entry["code"])
            self.assertTrue(entry["reply"]["error"]["message"].strip(), entry["code"])

        unknown = fx["unknown"]
        self.assertEqual(set(unknown["up"]), UP_EVENT)
        self.assertNotIn(unknown["up"]["type"], UP_TYPES, "one unknown up type")
        self.assertEqual(set(unknown["down"]), DOWN_EVENT)
        self.assertNotIn(unknown["down"]["type"], DOWN_TYPES, "one unknown down type")

    def test_limits_match_wire_doc(self):
        blocks = [block for block in json_blocks(wire_text()) if isinstance(block, dict) and "limits" in block]
        self.assertEqual(len(blocks), 1, "WIRE.md holds the limits in exactly one fenced json block")
        self.assertEqual(set(blocks[0]), {"limits"})
        self.assertEqual(blocks[0]["limits"], self.limits, "WIRE.md's limits block equals the fixture's limits")

        limits = self.limits
        self.assertEqual(limits["result"], {"hero": 14, "label": 40, "rows": 3, "rowLabel": 16, "rowValue": 10,
                                            "summary": 300, "sources": 5, "sourceName": 40, "sourceUrl": 300})
        self.assertEqual(limits["progress"], {"step": 40, "found": 3, "foundLine": 40, "minIntervalSec": 3})
        self.assertEqual(limits["question"], {"header": 12, "question": 160, "optionsMin": 0, "optionsMax": 4, "option": 40})
        self.assertEqual(limits["confirm"]["preview"], 280)
        self.assertEqual((limits["confirm"]["decideWithinSec"], limits["confirm"]["expiryMarginSec"]), (120, 5))
        waited = {"softSec": 20, "wrapSec": 45, "hardSec": 60, "extendedWrapSec": 165, "extendedHardSec": 180,
                  "whenOffline": "refuse", "queuedMaxSec": None}
        self.assertEqual(limits["kinds"]["prices"], waited)
        self.assertEqual(limits["kinds"]["lookup"], waited)
        self.assertEqual(limits["kinds"]["errand"], {"softSec": None, "wrapSec": 570, "hardSec": 600, "extendedWrapSec": 870,
                                                     "extendedHardSec": 900, "whenOffline": "queue", "queuedMaxSec": 21600})
        self.assertEqual(limits["kinds"]["other"], {"softSec": None, "wrapSec": 270, "hardSec": 300, "extendedWrapSec": 450,
                                                    "extendedHardSec": 480, "whenOffline": "queue", "queuedMaxSec": 21600})
        self.assertEqual((limits["jobs"]["maxOpen"], limits["jobs"]["maxRunning"]), (5, 3))
        self.assertEqual((limits["poll"]["deviceWaitMaxSec"], limits["poll"]["bridgeWaitMaxSec"]), (20, 25))

    def test_fixture_is_synthetic_and_secret_free(self):
        self.assertIsNotNone(SECRET_SCAN.search("sk-" + "a1B2" * 6), "the scan pattern catches a key-shaped string")
        for path in (FIXTURE, WIRE):
            text = path.read_text(encoding="utf-8")
            self.assertIsNone(SECRET_SCAN.search(text), f"{path.name} matches the handoff's secret scan")
            self.assertIsNone(EMAIL.search(text), f"{path.name} holds an email address")
        text = FIXTURE.read_text(encoding="utf-8")
        self.assertIsNone(PHONE.search(text), "the fixture holds a phone number")
        self.assertIsNone(IPV4.search(text), "the fixture holds an IP address")
        urls = URL.findall(text)
        self.assertTrue(urls, "the fixture has source URLs")
        for url in urls:
            self.assertTrue(url.startswith("https://"), url)
            self.assertIn(url.split("/")[2], DESIGN_URL_HOSTS, url)

        fx = self.fx
        confirms = [event["body"] for event in fx["up"] if event["type"] == "confirm"]
        confirms += [view["pending"] for _, view in job_views(fx) if view["pending"] and view["pending"]["kind"] == "confirm"]
        for body in confirms:
            for name in body["recipients"]:
                self.assertIn(name, DESIGN_PEOPLE)
        for event in fx["down"]:
            if event["type"] == "job":
                self.assertIn(event["body"]["context"]["city"], DESIGN_CITIES | {None})
        for example in examples(fx, "create"):
            self.assertIn(example["body"]["context"]["city"], DESIGN_CITIES | {None})
        results = [event["body"] for event in fx["up"] if event["type"] == "result"]
        results += [view["result"] for _, view in job_views(fx) if view["result"]]
        for body in results:
            for source in body["sources"]:
                self.assertIn(source["name"], DESIGN_SOURCES)
        machine_names = [example["reply"]["name"] for example in examples(fx, "pair_claim")]
        machine_names += [example["reply"]["replaces"] for example in examples(fx, "pair_claim") if example["reply"]["replaces"]]
        machine_names += [example["body"]["name"] for example in examples(fx, "pair_start")]
        machine_names += [bridge["name"] for example in examples(fx, "bridges") for bridge in example["reply"]["bridges"]]
        machine_names += [example["reply"]["bridge"]["name"] for example in examples(fx, "pair_approve")
                          if example["reply"]["bridge"]]
        self.assertTrue(machine_names)
        for name in machine_names:
            self.assertIn(name, DESIGN_MACHINES)

    # -- the fixture fits the contract it illustrates ---------------------------------------------------------------

    def test_fixture_values_fit_the_limits(self):
        fx, lim = self.fx, self.limits
        for path, value in walk(fx):
            self.assertEqual(unicodedata.normalize("NFC", value), value, f"{path} is not NFC")
            if not path.endswith(".preview"):
                self.assertIsNone(CONTROL.search(value), f"{path} holds a control character")
            else:
                self.assertIsNone(CONTROL.search(value.replace("\n", "")), f"{path} holds a control character")

        for event in fx["up"]:
            self.check_up(event, lim)
        for event in fx["down"]:
            self.check_down(event, lim)
        for example in examples(fx, "bridge_events"):
            self.assertLessEqual(len(example["body"]["events"]), lim["bodies"]["bridgeEvents"])
            self.assertLessEqual(len(json.dumps(example["body"]).encode("utf-8")), lim["bodies"]["bridgeEventsBytes"])
            for event in example["body"]["events"]:
                self.assertRegex(event["id"], UUID4)
                self.check_up_body(event["type"], event["body"], lim, f"posted {event['id']}")
        for example in examples(fx, "create"):
            self.check_create(example["body"], lim)
        for example in examples(fx, "decide"):
            self.check_decide(example["body"], lim)
        for example in examples(fx, "steer"):
            body = example["body"]
            self.assertRegex(body["jobId"], JOB_ID)
            self.assertTrue(0 < len(body["text"]) <= lim["steer"]["text"])
            self.assertIsInstance(body["extend"], bool)
            self.assertRegex(body["clientId"], UUID4)
        for name in ("cancel", "stop_all", "resume"):
            for example in examples(fx, name):
                self.assertRegex(example["body"]["clientId"], UUID4, name)
        for example in examples(fx, "stop_all"):
            self.assertIn(example["body"]["source"], {"voice", "voice_tool", "phone"})
        for example in examples(fx, "pair_start"):
            body = example["body"]
            self.assertRegex(body["tokenHash"], r"^[0-9a-f]{64}$")
            self.assertIn(body["runtime"], {"openclaw", "hermes", "standin"})
            self.assertTrue(0 < len(body["name"]) <= lim["bridge"]["name"])
            self.assertTrue(0 < len(body["version"]) <= lim["bridge"]["version"])
            self.assertRegex(example["reply"]["code"], r"^\d{%d}$" % lim["pairing"]["codeDigits"])
            self.assertEqual(len(example["reply"]["words"].split(" ")), lim["pairing"]["words"])
            self.assertEqual(example["reply"]["expiresIn"], lim["pairing"]["expiresSec"])
        for example in examples(fx, "pair_poll"):
            reply = example["reply"]
            self.assertIn(reply["status"], {"pending", "approved", "declined", "expired"})
            self.assertEqual(reply["bridgeId"] is not None, reply["status"] == "approved")
            if reply["bridgeId"] is not None:
                self.assertRegex(reply["bridgeId"], BRIDGE_ID)
            self.assertEqual(reply["fromSeq"] is not None, reply["status"] == "approved", "fromSeq only when approved")
            if reply["fromSeq"] is not None:
                self.assertTrue(type(reply["fromSeq"]) is int and reply["fromSeq"] >= 0, reply["fromSeq"])
        for example in examples(fx, "heartbeat"):
            body = example["body"]
            self.assertIn(body["gateway"], {"up", "down", "incompatible"})
            self.assertIn(body["update"], {"ok", "rolled_back", "rolled_back_bridge", "failed", None})
            self.assertLessEqual(len(body["warnings"]), lim["bridge"]["warnings"])
            self.assertLessEqual(body["running"], lim["jobs"]["maxRunning"])
            self.assertRegex(example["reply"]["serverTime"], UTC_MS)
        for _, view in job_views(fx):
            self.check_job_view(view, lim)
        for example in examples(fx, "status"):
            reply = example["reply"]
            self.assertEqual(reply["lane"], 1)
            self.assertEqual(reply["limits"], {"maxOpen": lim["jobs"]["maxOpen"], "maxRunning": lim["jobs"]["maxRunning"]})
        for example in examples(fx, "events"):
            wait = int(example["query"]["wait"])
            self.assertTrue(0 <= wait <= lim["poll"]["deviceWaitMaxSec"])
            self.assertLessEqual(len(example["reply"]["events"]), lim["poll"]["pageMax"])
        for example in examples(fx, "inbox"):
            wait = int(example["query"]["wait"])
            self.assertTrue(0 <= wait <= lim["poll"]["bridgeWaitMaxSec"])
            self.assertLessEqual(len(example["reply"]["events"]), lim["poll"]["pageMax"])
        for machine in [example["reply"]["machine"] for name in ("status", "create", "events") for example in examples(fx, name)]:
            self.check_machine(machine)
        for entry in fx["errors"]:
            self.assertIn(entry["status"], {400, 401, 403, 404, 409, 410, 411, 413, 415, 429, 503}, entry["code"])

    def check_text(self, value, limit, where, required=True, lens=False):
        self.assertIsInstance(value, str, where)
        self.assertLessEqual(len(value), limit, where)
        if required:
            self.assertTrue(value.strip(), f"{where} is empty")
        self.assertEqual(value, value.strip(), f"{where} has outer spaces")
        if lens:
            self.assertIsNone(URL.search(value), f"{where} is a lens field with a URL")
            self.assertIsNone(BARE_DOMAIN.search(value), f"{where} is a lens field with a domain")

    def check_up(self, event, lim):
        where = f"up seq {event['seq']}"
        self.assertRegex(event["at"], UTC_MS, where)
        if event["bridgeAt"] is not None:
            self.assertRegex(event["bridgeAt"], UTC_MS, where)
        else:
            self.assertIn(event["type"], {"failed", "cancelled", "resolved"}, f"{where}: only these are server-made")
        if event["jobId"] is None:
            self.assertEqual(event["type"], "notice", where)
            self.assertIn(event["body"]["code"], {"halted", "resumed"}, where)
        else:
            self.assertRegex(event["jobId"], JOB_ID, where)
        self.check_up_body(event["type"], event["body"], lim, where)

    def check_up_body(self, kind, body, lim, where):
        where = f"{where} {kind}"
        if kind == "started":
            self.assertIn(body["runtime"], {"openclaw", "hermes", "standin"}, where)
            self.check_text(body["sessionLabel"], lim["started"]["sessionLabel"], where)
        elif kind == "progress":
            self.check_text(body["step"], lim["progress"]["step"], where, lens=True)
            self.assertRegex(body["step"], r"[A-Za-z]", where)
            self.assertLessEqual(len(body["found"]), lim["progress"]["found"], where)
            for line in body["found"]:
                self.check_text(line, lim["progress"]["foundLine"], where, lens=True)
            self.assertEqual(len(set(body["found"])), len(body["found"]), f"{where} found lines are distinct")
            self.assertIn(body["slot"], {"running", "waiting"}, where)
        elif kind == "question":
            self.assertRegex(body["ref"], r"^q_", where)
            self.check_text(body["header"], lim["question"]["header"], where, required=False)
            self.check_text(body["question"], lim["question"]["question"], where)
            self.assertTrue(lim["question"]["optionsMin"] <= len(body["options"]) <= lim["question"]["optionsMax"], where)
            for option in body["options"]:
                self.check_text(option, lim["question"]["option"], where)
            self.assertIsInstance(body["multi"], bool, where)
            self.assertIsInstance(body["other"], bool, where)
            if len(body["options"]) <= 1:
                self.assertTrue(body["other"], f"{where}: 0 or 1 options is a free-text question")
            self.assertRegex(body["expiresAt"], UTC_MS, where)
        elif kind == "confirm":
            self.assertRegex(body["ref"], r"^c_", where)
            self.assertIn(body["verb"], {"send", "post", "delete", "allow"}, where)
            self.check_text(body["title"], lim["confirm"]["title"], where)
            self.check_text(body["target"], lim["confirm"]["target"], where)
            self.assertLessEqual(len(body["recipients"]), lim["confirm"]["recipients"], where)
            for name in body["recipients"]:
                self.check_text(name, lim["confirm"]["recipient"], where)
            self.check_text(body["preview"], lim["confirm"]["preview"], where, required=False)
            self.assertIn(body["risk"], {"external", "public", "destructive", "other"}, where)
            self.assertIn(body["source"], {"ask_user", "exec", "plugin", "system-agent"}, where)
            self.assertRegex(body["expiresAt"], UTC_MS, where)
        elif kind == "resolved":
            self.assertRegex(body["ref"], REF, where)
            outcomes = ({"answered", "cancelled", "expired", "rejected"} if body["ref"].startswith("q_")
                        else {"approved", "denied", "cancelled", "expired", "rejected"})
            self.assertIn(body["outcome"], outcomes, where)
            self.assertIn(body["by"], {"aster", "elsewhere", "timeout"}, where)
        elif kind == "result":
            self.check_result(body, lim, where)
        elif kind == "failed":
            self.assertIn(body["code"], {"blocked", "timeout", "gateway_down", "lost", "refused", "budget", "error",
                                         "machine_offline", "machine_replaced", "machine_removed", "expired"}, where)
            self.check_text(body["text"], lim["failed"]["text"], where, required=False)
        elif kind == "cancelled":
            self.assertIn(body["by"], {"aster", "stop_all", "elsewhere"}, where)
        elif kind == "notice":
            self.assertIn(body["code"], {"secret_requested", "payment_denied", "standing_grant_denied", "halted",
                                         "resumed"}, where)
            self.assertEqual(body["header"] is not None, body["code"] == "secret_requested", where)
            if body["header"] is not None:
                self.check_text(body["header"], lim["notice"]["header"], where)
            for key in ("aborted", "cronPaused"):
                self.assertEqual(body[key] is not None, body["code"] == "halted", f"{where} {key}")
                if body[key] is not None:
                    self.assertIsInstance(body[key], int, where)
                    self.assertGreaterEqual(body[key], 0, where)
        elif kind == "log":
            self.check_text(body["text"], lim["log"]["text"], where)
        else:
            self.fail(f"{where}: unknown up type")

    def check_result(self, body, lim, where):
        r = lim["result"]
        self.check_text(body["hero"], r["hero"], where, required=False, lens=True)
        self.check_text(body["label"], r["label"], where, lens=True)
        self.assertLessEqual(len(body["rows"]), r["rows"], where)
        for row in body["rows"]:
            self.assertEqual(set(row), {"label", "value"}, where)
            self.check_text(row["label"], r["rowLabel"], where, lens=True)
            self.check_text(row["value"], r["rowValue"], where, lens=True)
        self.check_text(body["summary"], r["summary"], where, required=False)
        self.assertLessEqual(len(body["sources"]), r["sources"], where)
        for source in body["sources"]:
            self.assertEqual(set(source), {"name", "url"}, where)
            self.check_text(source["name"], r["sourceName"], where)
            self.assertTrue(source["url"].startswith("https://"), where)
            self.assertLessEqual(len(source["url"]), r["sourceUrl"], where)
        self.assertRegex(body["checkedAt"], UTC_MS, where)
        self.assertIn(body["confidence"], {"checked", "estimate", "unsure"}, where)
        self.assertIsInstance(body["private"], bool, where)
        self.assertTrue(body["stoppedAt"] is None or (isinstance(body["stoppedAt"], int) and body["stoppedAt"] > 0), where)
        if body["stoppedAt"] is not None:
            self.assertEqual(body["confidence"], "estimate", f"{where}: a result made at the hard stop is an estimate")

    def check_job_limits(self, limits, kind, where):
        table = self.limits["kinds"][kind]
        if limits["extended"]:
            expected = {"softSec": table["softSec"], "wrapSec": table["extendedWrapSec"], "hardSec": table["extendedHardSec"]}
        else:
            expected = {"softSec": table["softSec"], "wrapSec": table["wrapSec"], "hardSec": table["hardSec"]}
        self.assertEqual({key: limits[key] for key in expected}, expected, where)

    def check_down(self, event, lim):
        where = f"down seq {event['seq']} {event['type']}"
        self.assertRegex(event["at"], UTC_MS, where)
        body = event["body"]
        if event["type"] in ("stop_all", "resume"):
            self.assertIsNone(event["jobId"], where)
        else:
            self.assertRegex(event["jobId"], JOB_ID, where)
        if event["type"] == "job":
            self.assertIsInstance(body["no"], int, where)
            self.check_create_fields(body, lim, where)
            self.check_job_limits(body["limits"], body["kind"], where)
            self.assertFalse(body["limits"]["extended"], where)
        elif event["type"] == "answer":
            self.assertRegex(body["ref"], r"^q_", where)
            self.assertEqual((body["choice"] is None), (body["text"] is not None), f"{where}: a choice or a text")
            self.assertEqual((body["choice"] is None), (body["label"] is None), f"{where}: a choice carries its label")
            if body["choice"] is not None:
                self.assertTrue(1 <= body["choice"] <= lim["question"]["optionsMax"], where)
                self.check_text(body["label"], lim["question"]["option"], where)
            else:
                self.check_text(body["text"], lim["decide"]["text"], where)
        elif event["type"] == "approve":
            self.assertRegex(body["ref"], r"^c_", where)
            self.assertIn(body["decision"], {"allow-once", "deny"}, where)
            self.assertIn(body["voided"], {None, "stop_all"}, where)
            if body["voided"] is not None:
                self.assertEqual(body["decision"], "deny", f"{where}: a voided approval is a deny")
        elif event["type"] == "steer":
            self.check_text(body["text"], lim["steer"]["text"], where)
            self.assertIsInstance(body["extend"], bool, where)
        else:
            self.assertEqual(body, {}, where)

    def check_create_fields(self, body, lim, where):
        c = lim["create"]
        self.assertTrue(c["requestMin"] <= len(body["request"]) <= c["request"], where)
        self.check_text(body["label"], c["label"], where)
        self.check_text(body["understood"], c["understood"], where, required=False)
        self.assertIn(body["kind"], KINDS, where)
        self.assertLessEqual(len(body["heard"]), c["heard"], where)
        for line in body["heard"]:
            self.check_text(line, c["heardLine"], where)
        context = body["context"]
        self.check_text(context["timezone"], c["timezone"], where)
        self.assertRegex(context["local"], LOCAL, where)
        if context["city"] is not None:
            self.check_text(context["city"], c["city"], where)
        self.assertIsInstance(body["offRecord"], bool, where)

    def check_create(self, body, lim):
        self.assertRegex(body["clientJobId"], UUID4)
        self.check_create_fields(body, lim, "create")

    def check_decide(self, body, lim):
        self.assertRegex(body["jobId"], JOB_ID)
        self.assertRegex(body["clientId"], UUID4)
        if body["kind"] == "question":
            self.assertRegex(body["ref"], r"^q_")
            self.assertEqual((body["choice"] is None), (body["text"] is not None), "a choice or a text")
            if body["choice"] is not None:
                self.assertTrue(1 <= body["choice"] <= lim["question"]["optionsMax"])
            else:
                self.check_text(body["text"], lim["decide"]["text"], "decide text")
            self.assertIn(body["source"], {"lens", "band", "phone", "voice"})
        else:
            self.assertEqual(body["kind"], "confirm")
            self.assertRegex(body["ref"], r"^c_")
            self.assertIn(body["decision"], {"approve", "deny"})
            self.assertIn(body["source"], {"lens", "band", "phone"} if body["decision"] == "approve"
                          else {"lens", "band", "phone", "voice"})
            self.assertIsInstance(body["shownMs"], int)
            self.assertGreaterEqual(body["shownMs"], 0)

    def check_job_view(self, view, lim):
        where = f"JobView {view['jobId']}"
        self.assertRegex(view["jobId"], JOB_ID, where)
        self.assertIn(view["state"], OPEN_STATES | CLOSED_STATES, where)
        self.assertIn(view["kind"], KINDS, where)
        self.check_text(view["label"], lim["create"]["label"], where)
        self.assertRegex(view["createdAt"], UTC_MS, where)
        for key in ("startedAt", "closedAt"):
            if view[key] is not None:
                self.assertRegex(view[key], UTC_MS, where)
        self.assertEqual(view["closedAt"] is not None, view["state"] in CLOSED_STATES, where)
        self.assertLessEqual(len(view["found"]), lim["progress"]["found"], where)
        self.check_job_limits(view["limits"], view["kind"], where)
        if view["pending"] is not None:
            pending = dict(view["pending"])
            self.assertIsInstance(pending.pop("decided"), bool, where)
            self.check_up_body(pending.pop("kind"), pending, lim, where)
        if view["result"] is not None:
            self.check_result(view["result"], lim, where)
        if view["error"] is not None:
            self.assertEqual(set(view["error"]), {"code", "text"}, where)

    def check_machine(self, machine):
        self.assertIn(machine["state"], {"online", "offline", "never"})
        self.assertIn(machine["gateway"], {"up", "down", "incompatible", "unknown"})
        self.assertIn(machine["update"], {"ok", "rolled_back", "rolled_back_bridge", "failed", None})
        if machine["state"] == "never":
            self.assertEqual({key for key, value in machine.items() if value is not None}, {"state", "gateway"})
            self.assertEqual(machine["gateway"], "unknown")
        else:
            self.assertRegex(machine["bridgeId"], BRIDGE_ID)
            self.assertIn(machine["runtime"], {"openclaw", "hermes", "standin"})
            self.assertRegex(machine["lastSeen"], UTC_MS)

    # -- the streams, replies and job views tell one story ----------------------------------------------------------

    def test_streams_and_replies_tell_one_story(self):
        fx = self.fx
        up, down = fx["up"], fx["down"]
        self.assertEqual([event["seq"] for event in up], list(range(1, len(up) + 1)), "up seqs run 1, 2, 3, ...")
        self.assertEqual([event["seq"] for event in down], list(range(1, len(down) + 1)), "down seqs run 1, 2, 3, ...")
        for stream in (up, down):
            stamps = [stamp(event["at"]) for event in stream]
            self.assertEqual(stamps, sorted(stamps), "server times never go back")

        # Each job's up events follow the job states (WIRE.md "Job states").
        jobs = [event for event in down if event["type"] == "job"]
        self.assertEqual([event["body"]["no"] for event in jobs], list(range(1, len(jobs) + 1)), "job numbers 1, 2, ...")
        job_kind = {event["jobId"]: event["body"]["kind"] for event in jobs}
        states, pending, refs, created = {}, {}, {}, {event["jobId"]: stamp(event["at"]) for event in jobs}
        for event in up:
            job, kind, body, where = event["jobId"], event["type"], event["body"], f"up seq {event['seq']}"
            if job is None:
                continue
            self.assertIn(job, job_kind, f"{where}: a job the phone created")
            self.assertGreaterEqual(stamp(event["at"]), created[job], where)
            state = states.get(job, "queued")
            self.assertNotIn(state, CLOSED_STATES, f"{where}: {kind} after the job closed")
            if kind == "started":
                self.assertEqual(state, "queued", where)
                state = "running"
            elif kind == "progress":
                self.assertTrue(state == "running" or (state == "queued" and body["slot"] == "waiting"), where)
            elif kind in ("question", "confirm"):
                self.assertEqual(state, "running", where)
                pending[job] = body["ref"]
                refs[body["ref"]] = (job, kind, body)
                state = "needs_you"
            elif kind == "resolved":
                self.assertEqual(pending.get(job), body["ref"], f"{where}: resolves the open item")
                if body["outcome"] == "rejected":
                    state = "needs_you"
                else:
                    del pending[job]
                    state = "running"
            elif kind == "result":
                state = "done"
            elif kind == "failed":
                state = "failed"
            elif kind == "cancelled":
                state = "stopped" if body["by"] == "stop_all" else "cancelled"
            else:
                self.assertIn(state, OPEN_STATES, where)
            states[job] = state
        self.assertEqual(set(states), set(job_kind), "every job has events")
        self.assertTrue(all(state in CLOSED_STATES for state in states.values()), "the story ends with every job closed")

        # Decisions answer open items, before the bridge confirms them.
        decided = {}
        for event in down:
            body, where = event["body"], f"down seq {event['seq']}"
            if event["type"] in ("answer", "approve"):
                self.assertIn(body["ref"], refs, where)
                job, kind, asked = refs[body["ref"]]
                self.assertEqual(event["jobId"], job, where)
                self.assertEqual(kind, "question" if event["type"] == "answer" else "confirm", where)
                if event["type"] == "answer" and body["choice"] is not None:
                    self.assertEqual(asked["options"][body["choice"] - 1], body["label"], where)
                decided.setdefault(body["ref"], []).append(stamp(event["at"]))
            if event["type"] == "approve" and body["voided"] == "stop_all":
                later = [other for other in down if other["seq"] > event["seq"] and other["jobId"] is None]
                self.assertTrue(later and later[0]["type"] == "stop_all", f"{where}: voided by the next stop_all")
        for event in up:
            if event["type"] == "resolved" and event["body"]["by"] == "aster":
                times = decided.get(event["body"]["ref"], [])
                self.assertTrue(any(at <= stamp(event["at"]) for at in times), f"up seq {event['seq']}: decided first")

        # Replies quote the streams exactly.
        by_up, by_down = {event["seq"]: event for event in up}, {event["seq"]: event for event in down}
        for example in examples(fx, "events"):
            reply = example["reply"]
            for event in reply["events"]:
                self.assertEqual(event, by_up[event["seq"]])
            if reply["events"]:
                self.assertEqual(reply["next"], reply["events"][-1]["seq"])
                self.assertEqual(reply["events"][0]["seq"], int(example["query"]["after"]) + 1)
        for example in examples(fx, "inbox"):
            reply = example["reply"]
            for event in reply["events"]:
                self.assertEqual(event, by_down[event["seq"]])
            if reply["events"]:
                self.assertEqual(reply["next"], reply["events"][-1]["seq"])
                self.assertEqual(reply["events"][0]["seq"], int(example["query"]["after"]) + 1)
        for example in examples(fx, "bridge_events"):
            reply, posted = example["reply"], example["body"]["events"]
            if reply["accepted"]:
                self.assertEqual(reply["accepted"], len(posted))
                for offset, event in enumerate(posted):
                    stored = by_up[reply["upSeq"] - len(posted) + 1 + offset]
                    self.assertEqual({key: stored[key] for key in ("jobId", "type", "bridgeAt", "body")},
                                     {key: event[key] for key in ("jobId", "type", "bridgeAt", "body")})
            else:
                self.assertTrue(reply["closed"], "a batch with nothing accepted names the closed jobs")
                for job in reply["closed"]:
                    self.assertIn(states.get(job), CLOSED_STATES)

        # JobViews agree with the events up to their reply's upSeq.
        for example in examples(fx, "jobs"):
            reply = example["reply"]
            for view in reply["jobs"]:
                seen = [event for event in up if event["jobId"] == view["jobId"] and event["seq"] <= reply["upSeq"]]
                self.assertEqual(view["kind"], job_kind[view["jobId"]])
                steps = [event["body"]["step"] for event in seen if event["type"] == "progress"]
                self.assertEqual(view["lastStep"], steps[-1] if steps else None, view["jobId"])
                results = [event["body"] for event in seen if event["type"] == "result"]
                self.assertEqual(view["result"], results[-1] if results else None, view["jobId"])
                failures = [event["body"] for event in seen if event["type"] == "failed"]
                self.assertEqual(view["error"], failures[-1] if failures else None, view["jobId"])
                if view["pending"] is not None:
                    asked = refs[view["pending"]["ref"]][2]
                    self.assertEqual({key: value for key, value in view["pending"].items() if key not in ("kind", "decided")},
                                     asked)
                if reply["upSeq"] == len(up):
                    self.assertEqual(view["state"], states[view["jobId"]], view["jobId"])

    # -- WIRE.md and the fixture name the same things ---------------------------------------------------------------

    def test_doc_and_fixture_name_the_same_routes_types_and_codes(self):
        text = wire_text()
        doc_routes = set(re.findall(r"`(GET|POST) (/api/(?:device/hands|bridge)/[A-Za-z0-9_/]+)", text))
        fixture_routes = {(route["method"], route["path"]) for route in self.fx["routes"]}
        self.assertEqual(doc_routes, fixture_routes, "every route in WIRE.md has a fixture entry, and no other")

        for title, types, bodies in (("Up events", UP_TYPES, UP_BODY), ("Down events", DOWN_TYPES, DOWN_BODY)):
            rows = table_rows(section(text, title), r"`([a-z_]+)`")
            self.assertEqual(set(rows), set(types), f"WIRE.md's {title} table lists exactly these types")
            for kind, lines in rows.items():
                for key in bodies[kind]:
                    self.assertIn(f'"{key}"', " ".join(lines), f"WIRE.md's {kind} row names {key}")

        device = section(text, "Device routes") + section(text, "Bridge routes")
        for name, (side, method, path, requests, replies) in ROUTES.items():
            lines = [line for line in device.splitlines() if line.startswith(f"| `{method} {path}")]
            self.assertTrue(lines, f"WIRE.md has a table row for {method} {path}")
            row = " ".join(lines)
            for keys in (requests or []) + replies:
                for key in keys:
                    self.assertIn(f'"{key}"', row, f"WIRE.md's {method} {path} row names {key}")

        codes = table_rows(section(text, "Errors"), r"\d{3} \| `([a-z_]+)`")
        self.assertEqual(set(codes), ERROR_CODES, "WIRE.md's error table lists exactly these codes")
        for entry in self.fx["errors"]:
            self.assertTrue(any(line.startswith(f"| {entry['status']} | `{entry['code']}`") for line in codes[entry["code"]]),
                            f"{entry['status']} {entry['code']} in WIRE.md")

    def test_doc_names_no_key_the_fixture_lacks(self):
        # The reverse of the test above: every key a WIRE.md body names is one the fixture's examples (and this file's
        # key sets) have, so a key added to the doc alone (a confirm "amount", a steer "priority") fails here.
        text = wire_text()
        for title, bodies in (("Up events", UP_BODY), ("Down events", DOWN_BODY)):
            for kind, lines in table_rows(section(text, title), r"`([a-z_]+)`").items():
                body = cells(lines[0])[1]
                self.assertEqual(top_keys(body.strip("`")), bodies[kind], f"WIRE.md's {kind} row names exactly its keys")
        rows = (section(text, "Device routes") + section(text, "Bridge routes")).splitlines()
        for name, (side, method, path, requests, replies) in ROUTES.items():
            lines = [line for line in rows if line.startswith(f"| `{method} {path}")]
            self.assertTrue(lines, f"WIRE.md has a table row for {method} {path}")
            row = cells(lines[0])
            self.assertEqual({frozenset(keys) for keys in bodies_in(row[1])},
                             {frozenset(keys) for keys in requests or []}, f"WIRE.md's {method} {path} body")
            self.assertEqual({frozenset(keys) for keys in bodies_in(row[2])},
                             {frozenset(keys) for keys in replies}, f"WIRE.md's {method} {path} reply")


if __name__ == "__main__":
    unittest.main()
