"""Hands lane: the store, both backends, the validators and the route handlers (cloud-bridge plan, steps P10-P11).

docs/cloud-bridge/WIRE.md is the contract, and ios/AsterPocketTests/Fixtures/hands-wire-v1.json holds a synthetic
example of every body on it; the phone's tests and the bridge's tests read the same fixture. HandsRules runs every lane
rule against LocalHandsBackend (step P10) and again against FirestoreHandsBackend over test_memory_store's MemFirestore
fake (step P11). Clocks are injected, so no test sleeps for real. Nothing here calls the cloud or a provider.
"""
from copy import deepcopy
from datetime import datetime
import hashlib
import json
from pathlib import Path
import re
import secrets
import threading
import time
import unittest
from unittest import mock
import uuid

import pairing
from cloud_pairing import FirestoreHandsBackend, FirestorePairingRelay
from pairing import (HANDS_BRIDGE_GETS, HANDS_BRIDGE_POSTS, HANDS_DEVICE_GETS, HANDS_DEVICE_POSTS, HANDS_PAIR_POSTS,
                     HandsError, HandsLimits, HandsRoutes, HandsStore, LocalHandsBackend, PairingError,
                     hands_lane_enabled, make_hands_store, validate_create, validate_decide, validate_heartbeat,
                     validate_pair_start, validate_steer, validate_up_batch, words_for)
from test_memory_store import MemFirestore, _Batch, _Col, _Doc, _Tx

BACKEND = Path(__file__).resolve().parents[1]
IOS_FIXTURES = BACKEND.parent / "ios" / "AsterPocketTests" / "Fixtures"
WIRE = BACKEND.parent / "docs" / "cloud-bridge" / "WIRE.md"
FX = json.loads((IOS_FIXTURES / "hands-wire-v1.json").read_text(encoding="utf-8"))
ROUTES = {route["name"]: route for route in FX["routes"]}
UP = {event["seq"]: event for event in FX["up"]}
DOWN = {event["seq"]: event for event in FX["down"]}


def example(name, index=0):
    return deepcopy(ROUTES[name]["examples"][index])


def seconds(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()


def cid():
    return str(uuid.uuid4())


def new_token():
    token = secrets.token_urlsafe(32)
    return token, hashlib.sha256(token.encode("ascii")).hexdigest()


T0 = seconds("2026-10-24T08:00:00.000Z")
HOUR = 3600
DAY = 24 * HOUR
STARTED = {"runtime": "openclaw", "sessionLabel": "Aster · Flights WAW · j_0000000000000000"}
RESULT = {"hero": "£84", "label": "Ryanair · Mon 2 Nov 07:10 STN", "rows": [{"label": "easyJet 9:40 LGW", "value": "£91"}],
          "summary": "Cheapest direct: Ryanair 07:10 from Stansted, £84.",
          "sources": [{"name": "Google Flights", "url": "https://www.google.com/travel/flights"}],
          "checkedAt": "2026-10-24T08:12:37.900Z", "confidence": "checked", "private": False, "stoppedAt": None}
FAILED = {"code": "blocked", "text": "Skyscanner blocked the machine"}
NOTICE = {"code": "payment_denied", "header": None, "aborted": None, "cronPaused": None}
HALTED = {"code": "halted", "header": None, "aborted": 2, "cronPaused": 1}   # workspace notices (jobId null)
RESUMED = {"code": "resumed", "header": None, "aborted": None, "cronPaused": None}
LOG = {"text": "Opened google.com/travel/flights"}
HEARTBEAT = {"version": "1.0.0", "runtime": "openclaw", "runtimeVersion": "2026.10.6", "gateway": "up", "running": 0,
             "queued": 0, "admin": True, "update": "ok", "updateAt": "2026-10-24T03:02:11.000Z", "warnings": []}
OPEN_STATES = ("queued", "running", "needs_you", "stalled", "cancelling", "stopping")
CLOSED_STATES = ("done", "failed", "cancelled", "stopped")
JOB_VIEW = {"jobId", "no", "state", "kind", "label", "understood", "createdAt", "startedAt", "closedAt", "lastStep",
            "found", "pending", "result", "error", "limits"}


class HandsRules:
    """Every lane rule, run against one backend. Subclasses call begin() in setUp and implement new_store(**kwargs)
    (a HandsStore over the shared storage), stored(ws) -> {"head", "jobs", "up", "down"}, stored_global() ->
    {"bridges", "pairings"} and max_writes() (the most documents one transaction has written so far)."""
    WS = "a" * 64
    OTHER = "b" * 64

    # -- helpers ---------------------------------------------------------------------------------------------------

    def begin(self):
        self.now = [T0]
        self.mono = [1000.0]
        self.store = self.make_store()

    def make_store(self, **kwargs):
        kwargs.setdefault("clock", lambda: self.now[0])
        kwargs.setdefault("monotonic", lambda: self.mono[0])
        return self.new_store(**kwargs)

    def tick(self, delta):
        self.now[0] += delta
        self.mono[0] += delta

    def at(self, text):
        self.tick(seconds(text) - self.now[0])

    def stamp(self):
        return pairing.rfc3339_ms(int(round(self.now[0] * 1000)))

    def fails(self, call, status, code):
        with self.assertRaises(HandsError) as failure:
            call()
        self.assertEqual((failure.exception.status, failure.exception.code), (status, code))
        self.assertIsInstance(failure.exception, PairingError)
        return failure.exception

    def dump_text(self):
        return json.dumps({"spaces": {ws: self.stored(ws) for ws in (self.WS, self.OTHER)},
                           "global": self.stored_global()}, ensure_ascii=False, default=str, sort_keys=True)

    def pair(self, ws=None, name="aster-machine", runtime="openclaw", store=None):
        ws, store = ws or self.WS, store or self.store
        token, token_hash = new_token()
        started = store.pair_start({"name": name, "runtime": runtime, "version": "1.0.0", "tokenHash": token_hash})
        store.pair_claim(ws, {"code": started["code"]})
        approved = store.pair_approve(ws, {"code": started["code"], "approve": True})
        polled = store.pair_poll(token, {"code": started["code"]})
        # fromSeq: the workspace's downSeq at the approve, where the new bridge starts its inbox (WIRE section 5)
        self.assertEqual(polled, {"status": "approved", "bridgeId": approved["bridge"]["bridgeId"],
                                  "fromSeq": self.stored(ws)["head"]["downSeq"]})
        return token, store.bridge_for_token(token)

    def beat(self, bridge, **fields):
        return self.store.heartbeat(bridge, {**deepcopy(HEARTBEAT), **fields})

    def ready(self, ws=None):
        """A paired machine that is online."""
        _, bridge = self.pair(ws)
        self.beat(bridge)
        return bridge

    def create(self, ws=None, **fields):
        body = {"clientJobId": cid(), "kind": "prices", "label": "Flights WAW",
                "understood": "LON → WAW · Mon 2 Nov · direct",
                "request": "Find the cheapest direct flight from London to Warsaw on Monday 2 November 2026.",
                "heard": ["find me the cheapest direct flight to Warsaw on the 2nd"],
                "context": {"timezone": "Europe/London", "local": "2026-10-24T09:12:05+01:00", "city": "London"},
                "offRecord": False}
        body.update(fields)
        return self.store.create_job(ws or self.WS, body)

    def job(self, ws=None, **fields):
        status, reply = self.create(ws=ws, **fields)
        self.assertEqual(status, 201, reply)
        return reply["job"]["jobId"]

    def running(self, bridge, ws=None, **fields):
        job_id = self.job(ws=ws, **fields)
        self.post(bridge, (job_id, "started", STARTED))
        return job_id

    def post(self, bridge, *events):
        batch = [{"id": cid(), "jobId": job_id, "type": kind, "bridgeAt": self.stamp(), "body": deepcopy(body)}
                 for job_id, kind, body in events]
        return self.store.post_up(bridge, {"events": batch})

    def question(self, options=("Any", "Heathrow only", "Not Luton"), expires=900, ref=None):
        expires_at = pairing.rfc3339_ms(int(round((self.now[0] + expires) * 1000)))
        return {"ref": ref or "q_" + secrets.token_hex(6), "header": "Airports", "question": "Which London airports are OK?",
                "options": list(options), "multi": False, "other": True, "expiresAt": expires_at}

    def confirm(self, verb="send", expires=120, ref=None):
        expires_at = pairing.rfc3339_ms(int(round((self.now[0] + expires) * 1000)))
        titles = {"send": "Send email?", "post": "Post publicly?", "delete": "Delete 3 emails?", "allow": "Allow this?"}
        risks = {"send": "external", "post": "public", "delete": "destructive", "allow": "other"}
        return {"ref": ref or "c_" + secrets.token_hex(6), "verb": verb, "title": titles[verb], "target": "Sam Patel · gmail.com",
                "recipients": ["Sam Patel"] if verb == "send" else [], "preview": "Running 10 min late, sorry!",
                "risk": risks[verb], "source": "ask_user", "expiresAt": expires_at}

    def answer(self, job_id, ref, choice=None, text=None, source="lens", client=None, ws=None):
        return self.store.decide(ws or self.WS, {"jobId": job_id, "ref": ref, "kind": "question", "choice": choice,
                                                 "text": text, "source": source, "clientId": client or cid()})

    def approve(self, job_id, ref, decision="approve", source="lens", client=None, ws=None):
        return self.store.decide(ws or self.WS, {"jobId": job_id, "ref": ref, "kind": "confirm", "decision": decision,
                                                 "source": source, "shownMs": 2400, "clientId": client or cid()})

    def view(self, job_id, ws=None):
        views = [view for view in self.store.list_jobs(ws or self.WS, open_only=False)["jobs"] if view["jobId"] == job_id]
        self.assertEqual(len(views), 1, job_id)
        return views[0]

    def state(self, job_id, ws=None):
        return self.view(job_id, ws)["state"]

    def ups(self, ws=None, after=0):
        events, cursor = [], after
        while True:
            page = self.store.up_events(ws or self.WS, cursor)
            self.assertFalse(page["resync"])
            events.extend(page["events"])
            if not page["events"]:
                return events
            cursor = page["next"]

    def downs(self, bridge, after=0):
        return self.store.down_events(bridge, after)["events"]

    # -- create -----------------------------------------------------------------------------------------------------

    def test_create_job_idempotent_on_client_job_id(self):
        bridge = self.ready()
        client_job = cid()
        status, first = self.create(clientJobId=client_job)
        self.assertEqual(status, 201)
        self.assertEqual(set(first), {"job", "machine"})
        job = first["job"]
        self.assertEqual(set(job), JOB_VIEW)
        self.assertRegex(job["jobId"], r"^j_[0-9a-f]{16}$")
        self.assertEqual((job["no"], job["state"], job["kind"]), (1, "queued", "prices"))
        self.assertEqual(job["limits"], {"softSec": 20, "wrapSec": 45, "hardSec": 60, "extended": False})
        self.assertEqual((job["startedAt"], job["closedAt"], job["lastStep"], job["found"], job["pending"],
                          job["result"], job["error"]), (None, None, None, [], None, None, None))
        self.assertEqual(job["createdAt"], self.stamp())
        self.assertEqual(first["machine"]["state"], "online")

        status, again = self.create(clientJobId=client_job)
        self.assertEqual((status, again), (200, first))
        downs = self.downs(bridge)
        self.assertEqual([event["type"] for event in downs], ["job"], "a retried create writes one down event")
        down = downs[0]
        self.assertEqual(set(down), {"seq", "jobId", "type", "at", "body"})
        self.assertEqual(down["jobId"], job["jobId"])
        self.assertEqual(down["body"], {"no": 1, "request": "Find the cheapest direct flight from London to Warsaw on "
                                                           "Monday 2 November 2026.",
                                        "label": "Flights WAW", "understood": "LON → WAW · Mon 2 Nov · direct",
                                        "kind": "prices", "heard": ["find me the cheapest direct flight to Warsaw on the 2nd"],
                                        "context": {"timezone": "Europe/London", "local": "2026-10-24T09:12:05+01:00",
                                                    "city": "London"},
                                        "limits": {"softSec": 20, "wrapSec": 45, "hardSec": 60, "extended": False},
                                        "offRecord": False})

        self.tick(1)
        self.post(bridge, (job["jobId"], "started", STARTED))
        status, later = self.create(clientJobId=client_job)
        self.assertEqual((status, later["job"]["state"], later["job"]["no"]), (200, "running", 1), "the job as it is now")
        self.assertEqual(len(self.downs(bridge)), 1)
        status, other = self.create()
        self.assertEqual((status, other["job"]["no"]), (201, 2), "a new clientJobId is a new job")
        self.assertNotEqual(other["job"]["jobId"], job["jobId"])

    def test_create_refused_when_halted(self):
        self.ready()
        self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})
        self.fails(lambda: self.create(kind="errand"), 409, "hands_halted")
        self.assertEqual(self.store.status(self.WS)["halted"], True)
        self.store.resume(self.WS, {"clientId": cid()})
        self.assertEqual(self.create()[0], 201)
        # Halted is refused first: before machine_not_paired.
        self.store.stop_all(self.OTHER, {"clientId": cid(), "source": "voice"})
        self.fails(lambda: self.create(ws=self.OTHER), 409, "hands_halted")

    def test_create_refused_without_bridge(self):
        self.fails(lambda: self.create(kind="errand"), 409, "machine_not_paired")
        self.assertEqual(self.store.status(self.WS)["machine"]["state"], "never")
        _, bridge = self.pair()
        self.store.revoke_bridge(self.WS, {"bridgeId": bridge["bridgeId"]})
        self.fails(lambda: self.create(kind="errand"), 409, "machine_not_paired")
        self.assertEqual(self.store.status(self.WS)["machine"]["state"], "never")

    def test_waited_kind_refused_when_bridge_offline(self):
        _, bridge = self.pair()
        for kind in ("prices", "lookup"):
            self.fails(lambda: self.create(kind=kind), 409, "machine_offline")
        self.beat(bridge, gateway="down")
        self.fails(lambda: self.create(), 409, "machine_offline")
        self.beat(bridge, gateway="incompatible")
        self.fails(lambda: self.create(kind="lookup"), 409, "machine_offline")
        self.beat(bridge)
        self.assertEqual(self.store.status(self.WS)["machine"]["state"], "online")
        self.assertEqual(self.create()[0], 201)
        self.tick(59)
        self.assertEqual(self.create(kind="lookup")[0], 201)
        self.tick(1)
        self.assertEqual(self.store.status(self.WS)["machine"]["state"], "offline", "60 s after the last heartbeat")
        self.fails(lambda: self.create(), 409, "machine_offline")

    def test_errand_queued_when_offline(self):
        self.pair()
        for kind in ("errand", "other"):
            status, reply = self.create(kind=kind)
            self.assertEqual((status, reply["job"]["state"], reply["machine"]["state"]), (201, "queued", "offline"))
        status = self.store.status(self.WS)
        self.assertEqual((status["open"], status["machine"]["state"]), (2, "offline"))

    def test_open_job_cap(self):
        bridge = self.ready()
        jobs = [self.running(bridge, kind="errand") for _ in range(HandsLimits.MAX_OPEN)]
        self.fails(lambda: self.create(kind="errand"), 409, "too_many_jobs")
        self.store.cancel(self.WS, {"jobId": jobs[0], "clientId": cid()})
        self.assertEqual(self.state(jobs[0]), "cancelling")
        self.fails(lambda: self.create(kind="errand"), 409, "too_many_jobs")  # cancelling is still open
        self.post(bridge, (jobs[1], "result", RESULT))
        self.assertEqual(self.create(kind="errand")[0], 201)
        self.assertEqual(self.store.status(self.WS)["open"], HandsLimits.MAX_OPEN)

    def test_create_refuses_offline_before_the_open_cap(self):
        """WIRE section 4: machine_offline (prices and lookup) comes before too_many_jobs."""
        _, bridge = self.pair()
        for _ in range(HandsLimits.MAX_OPEN):
            self.job(kind="errand")   # errands queue while the machine is offline
        self.fails(lambda: self.create(), 409, "machine_offline")
        self.fails(lambda: self.create(kind="lookup"), 409, "machine_offline")
        self.fails(lambda: self.create(kind="errand"), 409, "too_many_jobs")
        self.beat(bridge)
        self.fails(lambda: self.create(), 409, "too_many_jobs")

    # -- retries, bodies and check orders ---------------------------------------------------------------------------

    def test_retries_are_recognised_before_refusals(self):
        """WIRE section 4: a retry (the same clientJobId, or a known clientId) gets 200 before any refusal: create
        before hands_halted, decide before hands_halted and job_closed, steer and cancel before job_closed."""
        bridge = self.ready()
        client_job = cid()
        queued = self.job(clientJobId=client_job, kind="errand")
        asking = self.running(bridge, kind="errand")
        sent = self.confirm()
        self.post(bridge, (asking, "confirm", sent))
        approved = cid()
        self.assertEqual(self.approve(asking, sent["ref"], client=approved), {"ok": True})
        self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})
        status, again = self.create(clientJobId=client_job, kind="errand")
        self.assertEqual((status, again["job"]["jobId"], again["job"]["state"]), (200, queued, "stopped"))
        self.fails(lambda: self.create(kind="errand"), 409, "hands_halted")
        self.assertEqual(self.approve(asking, sent["ref"], client=approved), {"ok": True}, "a retried approve while halted")
        self.fails(lambda: self.approve(asking, sent["ref"]), 409, "hands_halted")
        self.store.resume(self.WS, {"clientId": cid()})
        self.post(bridge, (asking, "cancelled", {"by": "stop_all"}))
        self.assertEqual(self.state(asking), "stopped")
        self.assertEqual(self.approve(asking, sent["ref"], client=approved), {"ok": True}, "a retry after the job closed")
        self.fails(lambda: self.approve(asking, sent["ref"]), 409, "job_closed")
        self.assertEqual([event["type"] for event in self.downs(bridge)].count("approve"), 1)
        # Steer and cancel: the job closes after the first call, and the retry still gets 200.
        steered, cancelled = self.running(bridge, kind="errand"), self.job(kind="errand")
        steer = {"jobId": steered, "text": "also check Luton", "extend": True, "clientId": cid()}
        self.assertEqual(self.store.steer(self.WS, steer), {"ok": True, "hardSec": 900})
        self.post(bridge, (steered, "result", RESULT))
        self.assertEqual(self.store.steer(self.WS, steer), {"ok": True, "hardSec": 900}, "a retried steer")
        self.fails(lambda: self.store.steer(self.WS, dict(steer, clientId=cid())), 409, "job_closed")
        cancel = {"jobId": cancelled, "clientId": cid()}
        self.assertEqual(self.store.cancel(self.WS, cancel), {"ok": True, "state": "cancelled"})
        self.assertEqual(self.store.cancel(self.WS, cancel), {"ok": True, "state": "cancelled"}, "a retried cancel")
        self.fails(lambda: self.store.cancel(self.WS, dict(cancel, clientId=cid())), 409, "job_closed")

    def test_phone_bodies_have_exact_key_sets(self):
        """WIRE section 2: a device body (and the bridge's pair/start body) with an unknown or a missing key is 400
        invalid_request, and nothing changes."""
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        asked = self.question()
        self.post(bridge, (job_id, "question", asked))
        create = {"clientJobId": cid(), "kind": "errand", "label": "Gym trial", "understood": "Free trial · gym",
                  "request": "Prepare a free trial sign-up at the gym near Islington.", "heard": [],
                  "context": {"timezone": "Europe/London", "local": "2026-10-24T09:12:05+01:00", "city": None},
                  "offRecord": False}
        bodies = {
            "create": (lambda body: self.store.create_job(self.WS, body), create),
            "create context": (lambda context: self.store.create_job(self.WS, dict(create, context=context)),
                               create["context"]),
            "decide question": (lambda body: self.store.decide(self.WS, body),
                                {"jobId": job_id, "ref": asked["ref"], "kind": "question", "choice": 1, "text": None,
                                 "source": "lens", "clientId": cid()}),
            "decide confirm": (lambda body: self.store.decide(self.WS, body),
                               {"jobId": job_id, "ref": "c_" + "0" * 12, "kind": "confirm", "decision": "deny",
                                "source": "lens", "shownMs": 2400, "clientId": cid()}),
            "steer": (lambda body: self.store.steer(self.WS, body),
                      {"jobId": job_id, "text": "also check Luton", "extend": False, "clientId": cid()}),
            "cancel": (lambda body: self.store.cancel(self.WS, body), {"jobId": job_id, "clientId": cid()}),
            "stop_all": (lambda body: self.store.stop_all(self.WS, body), {"clientId": cid(), "source": "phone"}),
            "resume": (lambda body: self.store.resume(self.WS, body), {"clientId": cid()}),
            "pair claim": (lambda body: self.store.pair_claim(self.WS, body), {"code": "123456"}),
            "pair approve": (lambda body: self.store.pair_approve(self.WS, body), {"code": "123456", "approve": True}),
            "revoke": (lambda body: self.store.revoke_bridge(self.WS, body), {"bridgeId": bridge["bridgeId"]}),
            "pair start": (self.store.pair_start, {"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0",
                                                   "tokenHash": new_token()[1]}),
        }
        for name, (call, body) in bodies.items():
            with self.subTest(body=name, key="unknown"):
                self.fails(lambda: call({**body, "extra": None}), 400, "invalid_request")
            for key in body:
                with self.subTest(body=name, missing=key):
                    self.fails(lambda: call({k: v for k, v in body.items() if k != key}), 400, "invalid_request")
        view = self.view(job_id)
        self.assertEqual((view["state"], view["pending"]["decided"]), ("needs_you", False))
        self.assertEqual([event["type"] for event in self.downs(bridge)], ["job"])
        status = self.store.status(self.WS)
        self.assertEqual((status["open"], status["halted"], status["machine"]["bridgeId"]), (1, False, bridge["bridgeId"]))

    def test_phone_body_values(self):
        """WIRE sections 3 and 4: heard is at most 2 lines; a question takes exactly one of choice and text; the kind
        of a decision must match its ref (q_ for a question, c_ for a confirm)."""
        bridge = self.ready()
        self.fails(lambda: self.create(heard=["first line", "second line", "third line"]), 400, "invalid_request")
        self.assertEqual(self.create(heard=["find me the cheapest flight", "to Warsaw on the 2nd"])[0], 201,
                         "two lines: one turn split by the VAD")
        job_id = self.running(bridge, kind="errand")
        asked = self.question()
        self.post(bridge, (job_id, "question", asked))
        self.fails(lambda: self.answer(job_id, asked["ref"], choice=1, text="Heathrow"), 400, "invalid_request")
        self.fails(lambda: self.answer(job_id, asked["ref"]), 400, "invalid_request")
        for decision in ("approve", "deny"):   # a confirm decision on a question's ref
            self.fails(lambda: self.approve(job_id, asked["ref"], decision=decision, source="phone"), 400,
                       "invalid_request")
        self.assertEqual(self.view(job_id)["pending"]["decided"], False, "a refused decision changes nothing")
        self.answer(job_id, asked["ref"], choice=1)
        self.post(bridge, (job_id, "resolved", {"ref": asked["ref"], "outcome": "answered", "by": "aster"}))
        sent = self.confirm()
        self.post(bridge, (job_id, "confirm", sent))
        self.fails(lambda: self.answer(job_id, sent["ref"], choice=1), 400, "invalid_request")   # a question on a c_ ref
        self.fails(lambda: self.answer(job_id, sent["ref"], text="yes"), 400, "invalid_request")
        self.assertEqual(self.view(job_id)["pending"]["decided"], False)
        self.assertEqual([event["type"] for event in self.downs(bridge)].count("answer"), 1)

    def test_heartbeat_body(self):
        """WIRE sections 2 and 5: a bridge body may carry keys from a newer bridge, which are dropped; a missing key or
        an empty version is 400 invalid_request."""
        bridge = self.ready()
        self.assertEqual(self.beat(bridge, newerKey="dropped")["ok"], True)
        self.assertNotIn("newerKey", self.stored(self.WS)["head"]["bridge"])
        for version in ("", " \u0007 "):
            self.fails(lambda: self.beat(bridge, version=version), 400, "invalid_request")
        for key in HEARTBEAT:
            with self.subTest(missing=key):
                self.fails(lambda: self.store.heartbeat(bridge, {k: v for k, v in HEARTBEAT.items() if k != key}), 400,
                           "invalid_request")
        self.assertEqual(self.store.status(self.WS)["machine"]["version"], "1.0.0")

    # -- the state machine ------------------------------------------------------------------------------------------

    def reach(self, state):
        """One job in `state`, in a workspace of its own. Returns (ws, bridge, job_id, pending ref or None)."""
        ws = hashlib.sha256(f"{state}|{cid()}".encode()).hexdigest()
        bridge = self.ready(ws)
        job_id = self.job(ws=ws, kind="errand")
        if state == "queued":
            return ws, bridge, job_id, None
        self.post(bridge, (job_id, "started", STARTED))
        ref = None
        if state == "needs_you":
            asked = self.question()
            self.post(bridge, (job_id, "question", asked))
            ref = asked["ref"]
        elif state == "stalled":
            self.tick(HandsLimits.STALLED_AFTER + 1)
            self.store.status(ws)
        elif state in ("cancelling", "cancelled"):
            self.store.cancel(ws, {"jobId": job_id, "clientId": cid()})
            if state == "cancelled":
                self.post(bridge, (job_id, "cancelled", {"by": "aster"}))
        elif state in ("stopping", "stopped"):
            self.store.stop_all(ws, {"clientId": cid(), "source": "phone"})
            if state == "stopped":
                self.post(bridge, (job_id, "cancelled", {"by": "stop_all"}))
        elif state == "done":
            self.post(bridge, (job_id, "result", RESULT))
        elif state == "failed":
            self.post(bridge, (job_id, "failed", FAILED))
        self.assertEqual(self.state(job_id, ws), state)
        return ws, bridge, job_id, ref

    def event_for(self, name, ref):
        kinds = {"rejected": "resolved", "cancelled_stop_all": "cancelled"}
        bodies = {
            "started": STARTED,
            "progress": {"step": "Google Flights · reading fares", "found": ["£84 Ryanair 07:10 STN"], "slot": "running"},
            "progress_waiting": {"step": "Waiting for a free slot", "found": [], "slot": "waiting"},
            "question": self.question(), "confirm": self.confirm(),
            "resolved": {"ref": ref or "q_000000000000", "outcome": "answered", "by": "aster"},
            "rejected": {"ref": ref or "q_000000000000", "outcome": "rejected", "by": "aster"},
            "result": RESULT, "failed": FAILED, "cancelled": {"by": "aster"}, "cancelled_stop_all": {"by": "stop_all"},
            "notice": NOTICE, "log": LOG,
        }
        return kinds.get(name, name.replace("_waiting", "")), bodies[name]

    def test_state_machine_table(self):
        closing = {"result": "done", "failed": "failed", "cancelled": "cancelled", "cancelled_stop_all": "stopped"}
        table = {  # None: dropped
            "queued": {"started": "running", "progress_waiting": "queued", "question": None, "confirm": None,
                       "resolved": None, "notice": "queued", "log": "queued"},
            "running": {"started": None, "progress": "running", "question": "needs_you", "confirm": "needs_you",
                        "resolved": None, "notice": "running", "log": "running"},
            "needs_you": {"started": None, "progress": "needs_you", "question": None, "confirm": None,
                          "resolved": "running", "rejected": "needs_you", "notice": "needs_you", "log": "needs_you"},
            "stalled": {"started": None, "progress": "running", "question": "needs_you", "confirm": "needs_you",
                        "resolved": None, "notice": "running", "log": "running"},
            "cancelling": {"started": None, "progress": None, "question": None, "confirm": None, "resolved": None,
                           "notice": None, "log": "cancelling"},
            "stopping": {"started": None, "progress": None, "question": None, "confirm": None, "resolved": None,
                         "notice": None, "log": "stopping"},
        }
        for state, row in table.items():
            for name, after in {**row, **closing}.items():
                with self.subTest(state=state, event=name):
                    ws, bridge, job_id, ref = self.reach(state)
                    if name in closing:
                        after = closing[name]
                    kind, body = self.event_for(name, ref)
                    before = len(self.ups(ws))
                    reply = self.post(bridge, (job_id, kind, body))
                    stored = after is not None
                    expected = after if stored else ("running" if state == "stalled" else state)
                    self.assertEqual(self.state(job_id, ws), expected)
                    self.assertEqual((reply["accepted"], reply["duplicates"], reply["closed"]), (int(stored), 0, []))
                    self.assertEqual(len(self.ups(ws)), before + int(stored))
                    if stored:
                        self.assertEqual(self.ups(ws)[-1]["type"], kind)
        for state in CLOSED_STATES:
            for name in ("started", "progress", "question", "confirm", "resolved", "result", "failed", "cancelled",
                         "notice", "log"):
                with self.subTest(state=state, event=name):
                    ws, bridge, job_id, ref = self.reach(state)
                    before = self.ups(ws)
                    reply = self.post(bridge, (job_id, *self.event_for(name, ref)))
                    self.assertEqual((reply["accepted"], reply["duplicates"], reply["closed"]), (0, 0, [job_id]))
                    self.assertEqual((self.state(job_id, ws), self.ups(ws)), (state, before), "closed is final")
        # An unknown job id is listed as closed too.
        bridge = self.ready()
        reply = self.post(bridge, ("j_" + "0" * 16, "progress", self.event_for("progress", None)[1]))
        self.assertEqual((reply["accepted"], reply["closed"]), (0, ["j_" + "0" * 16]))

        # Device moves from every state: decide, cancel, stop everything, steer.
        moves = {
            "queued": ((404, "ref_not_found"), "cancelled", "stopped", 200),
            "running": ((404, "ref_not_found"), "cancelling", "stopping", 200),
            "needs_you": ("running", "cancelling", "stopping", 200),
            "stalled": ((404, "ref_not_found"), "cancelling", "stopping", 200),
            "cancelling": ((409, "job_closed"), "cancelling", "stopping", (409, "job_closed")),
            "stopping": ((409, "job_closed"), "stopping", "stopping", (409, "job_closed")),
            **{state: ((409, "job_closed"), (409, "job_closed"), state, (409, "job_closed")) for state in CLOSED_STATES},
        }
        for state, (decided, cancelled, stopped, steered) in moves.items():
            with self.subTest(state=state, move="decide"):
                ws, _, job_id, ref = self.reach(state)
                call = lambda: self.answer(job_id, ref or "q_000000000000", choice=1, ws=ws)
                if isinstance(decided, tuple):
                    self.fails(call, *decided)
                else:
                    self.assertEqual(call(), {"ok": True})
                    self.assertEqual(self.state(job_id, ws), decided)
            with self.subTest(state=state, move="cancel"):
                ws, _, job_id, _ = self.reach(state)
                call = lambda: self.store.cancel(ws, {"jobId": job_id, "clientId": cid()})
                if isinstance(cancelled, tuple):
                    self.fails(call, *cancelled)
                else:
                    self.assertEqual(call(), {"ok": True, "state": cancelled})
                    self.assertEqual(self.state(job_id, ws), cancelled)
            with self.subTest(state=state, move="stop_all"):
                ws, _, job_id, _ = self.reach(state)
                self.store.stop_all(ws, {"clientId": cid(), "source": "voice"})
                self.assertEqual(self.state(job_id, ws), stopped)
            with self.subTest(state=state, move="steer"):
                ws, _, job_id, _ = self.reach(state)
                call = lambda: self.store.steer(ws, {"jobId": job_id, "text": "also check Luton", "extend": False,
                                                     "clientId": cid()})
                if isinstance(steered, tuple):
                    self.fails(call, *steered)
                else:
                    self.assertEqual(call()["ok"], True)

        # A cancelling job still takes the resolved for its open item (it clears the item).
        ws, bridge, job_id, ref = self.reach("needs_you")
        self.store.cancel(ws, {"jobId": job_id, "clientId": cid()})
        self.assertEqual(self.post(bridge, (job_id, "resolved", {"ref": ref, "outcome": "cancelled", "by": "aster"}))["accepted"], 1)
        self.assertEqual((self.view(job_id, ws)["state"], self.view(job_id, ws)["pending"]), ("cancelling", None))
        # Cancel and stop everything close a queued job at once, with a server-made event.
        for state, move, by, closed in (("queued", "cancel", "aster", "cancelled"), ("queued", "stop_all", "stop_all", "stopped")):
            ws, bridge, job_id, _ = self.reach(state)
            if move == "cancel":
                self.store.cancel(ws, {"jobId": job_id, "clientId": cid()})
            else:
                self.store.stop_all(ws, {"clientId": cid(), "source": "phone"})
            last = self.ups(ws)[-1]
            self.assertEqual((last["jobId"], last["type"], last["body"], last["bridgeAt"]), (job_id, "cancelled", {"by": by}, None))
            self.assertEqual(self.state(job_id, ws), closed)
            self.assertIsNotNone(self.view(job_id, ws)["closedAt"])

    def test_cancel_without_bridge_closes_after_60s(self):
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        self.assertEqual(self.store.cancel(self.WS, {"jobId": job_id, "clientId": cid()}), {"ok": True, "state": "cancelling"})
        self.assertEqual([event["type"] for event in self.downs(bridge)], ["job", "cancel"])
        self.assertEqual(self.store.cancel(self.WS, {"jobId": job_id, "clientId": cid()}), {"ok": True, "state": "cancelling"})
        self.assertEqual(len(self.downs(bridge)), 2, "a second cancel answers its state again")
        self.tick(59)
        self.beat(bridge)
        self.assertEqual(self.state(job_id), "cancelling")
        self.tick(1)
        self.store.status(self.WS)
        self.assertEqual(self.state(job_id), "cancelled")
        last = self.ups()[-1]
        self.assertEqual((last["type"], last["body"], last["bridgeAt"]), ("cancelled", {"by": "aster"}, None))
        self.fails(lambda: self.store.cancel(self.WS, {"jobId": job_id, "clientId": cid()}), 409, "job_closed")
        self.fails(lambda: self.store.cancel(self.WS, {"jobId": "j_" + "1" * 16, "clientId": cid()}), 404, "job_not_found")
        # A queued job closes at once, and its cancel still goes down, in case the bridge already took the job.
        queued = self.job(kind="errand")
        self.assertEqual(self.store.cancel(self.WS, {"jobId": queued, "clientId": cid()}), {"ok": True, "state": "cancelled"})
        self.assertEqual([event["type"] for event in self.downs(bridge) if event["jobId"] == queued], ["job", "cancel"])

    def test_stop_all_fans_out_and_halts(self):
        bridge = self.ready()
        queued = self.job(kind="errand")
        running = self.running(bridge, kind="errand")
        asking = self.running(bridge, kind="errand")
        self.post(bridge, (asking, "question", self.question()))
        reply = self.store.stop_all(self.WS, {"clientId": cid(), "source": "voice_tool"})
        self.assertEqual(reply, {"ok": True, "jobs": 3, "halted": True})
        self.assertEqual([self.state(job) for job in (queued, running, asking)], ["stopped", "stopping", "stopping"])
        downs = self.downs(bridge)
        self.assertEqual((downs[-1]["type"], downs[-1]["jobId"], downs[-1]["body"]), ("stop_all", None, {}))
        self.assertEqual(self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"}),
                         {"ok": True, "jobs": 0, "halted": True}, "already halted: nothing changes")
        self.assertEqual(len(self.downs(bridge)), len(downs))
        self.post(bridge, (running, "cancelled", {"by": "stop_all"}))
        self.assertEqual(self.state(running), "stopped")
        self.tick(HandsLimits.CANCEL_WITHOUT_BRIDGE)
        self.beat(bridge)
        self.assertEqual(self.state(asking), "stopped", "closed 60 s after the stop without the bridge")
        last = self.ups()[-1]
        self.assertEqual((last["jobId"], last["body"], last["bridgeAt"]), (asking, {"by": "stop_all"}, None))
        self.assertTrue(self.store.down_events(bridge, 0)["halted"])

    def test_resume_clears_halt(self):
        bridge = self.ready()
        client = cid()
        self.assertEqual(self.store.resume(self.WS, {"clientId": cid()}), {"ok": True, "halted": False})
        self.assertEqual(self.downs(bridge), [], "resuming while not halted changes nothing")
        stop_client = cid()
        self.store.stop_all(self.WS, {"clientId": stop_client, "source": "phone"})
        self.assertEqual(self.store.resume(self.WS, {"clientId": client}), {"ok": True, "halted": False})
        self.assertEqual([event["type"] for event in self.downs(bridge)], ["stop_all", "resume"])
        self.assertEqual(self.beat(bridge)["halted"], False)
        # A retried stop everything after the resume must not halt again; nor a retried resume un-halt later.
        self.assertEqual(self.store.stop_all(self.WS, {"clientId": stop_client, "source": "phone"})["halted"], False)
        self.assertEqual(self.store.status(self.WS)["halted"], False)
        self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})
        self.assertEqual(self.store.resume(self.WS, {"clientId": client}), {"ok": True, "halted": True})
        self.assertEqual(self.store.status(self.WS)["halted"], True)

    # -- decisions --------------------------------------------------------------------------------------------------

    def test_decision_first_answer_wins(self):
        bridge = self.ready()
        job_id = self.running(bridge)
        asked = self.question()
        self.post(bridge, (job_id, "question", asked))
        self.assertEqual(self.state(job_id), "needs_you")
        client = cid()
        self.assertEqual(self.answer(job_id, asked["ref"], choice=2, client=client), {"ok": True})
        self.assertEqual(self.answer(job_id, asked["ref"], choice=2, client=client), {"ok": True}, "a retry is 200")
        self.fails(lambda: self.answer(job_id, asked["ref"], choice=1), 409, "already_resolved")
        self.fails(lambda: self.answer(job_id, asked["ref"], text="any airport", source="voice"), 409, "already_resolved")
        answers = [event for event in self.downs(bridge) if event["type"] == "answer"]
        self.assertEqual(len(answers), 1)
        self.assertEqual(answers[0]["body"], {"ref": asked["ref"], "choice": 2, "label": "Heathrow only", "text": None})
        view = self.view(job_id)
        self.assertEqual((view["state"], view["pending"]["decided"]), ("running", True), "optimistic")
        self.post(bridge, (job_id, "resolved", {"ref": asked["ref"], "outcome": "answered", "by": "aster"}))
        self.assertIsNone(self.view(job_id)["pending"])
        self.fails(lambda: self.answer(job_id, asked["ref"], choice=1), 409, "already_resolved")
        self.assertEqual(self.answer(job_id, asked["ref"], choice=2, client=client), {"ok": True})
        # Answered elsewhere: the card clears and a late pinch is already_resolved.
        asked = self.question()
        self.post(bridge, (job_id, "question", asked))
        self.post(bridge, (job_id, "resolved", {"ref": asked["ref"], "outcome": "answered", "by": "elsewhere"}))
        self.fails(lambda: self.answer(job_id, asked["ref"], choice=1), 409, "already_resolved")
        # A confirm: the first of approve and deny wins.
        sent = self.confirm()
        self.post(bridge, (job_id, "confirm", sent))
        self.assertEqual(self.approve(job_id, sent["ref"], decision="deny", source="voice"), {"ok": True})
        self.fails(lambda: self.approve(job_id, sent["ref"]), 409, "already_resolved")
        approvals = [event["body"] for event in self.downs(bridge) if event["type"] == "approve"]
        self.assertEqual(approvals, [{"ref": sent["ref"], "decision": "deny", "voided": None}])

    def test_decision_wrong_ref_or_expired(self):
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        self.fails(lambda: self.answer("j_" + "2" * 16, "q_000000000000", choice=1), 404, "job_not_found")
        asked = self.question(expires=60)
        self.post(bridge, (job_id, "question", asked))
        self.fails(lambda: self.answer(job_id, "q_000000000000", choice=1), 404, "ref_not_found")
        self.fails(lambda: self.approve(job_id, "c_000000000000"), 404, "ref_not_found")
        self.fails(lambda: self.answer(job_id, asked["ref"], choice=4), 400, "invalid_request")  # 3 options
        self.tick(61)
        self.beat(bridge)
        self.fails(lambda: self.answer(job_id, asked["ref"], choice=1), 410, "ref_expired")
        # A free-text question takes text, or choice 1 only when it has one option.
        self.post(bridge, (job_id, "resolved", {"ref": asked["ref"], "outcome": "expired", "by": "timeout"}))
        free = self.question(options=())
        self.post(bridge, (job_id, "question", free))
        self.fails(lambda: self.answer(job_id, free["ref"], choice=1), 400, "invalid_request")
        self.assertEqual(self.answer(job_id, free["ref"], text="around 11 in the morning", source="voice"), {"ok": True})
        self.post(bridge, (job_id, "resolved", {"ref": free["ref"], "outcome": "answered", "by": "aster"}))
        # A delete is approved only from the phone; nothing is ever approved by voice.
        deleting = self.confirm(verb="delete")
        self.post(bridge, (job_id, "confirm", deleting))
        for source in ("lens", "band"):
            self.fails(lambda: self.approve(job_id, deleting["ref"], source=source), 400, "invalid_request")
        self.fails(lambda: self.approve(job_id, deleting["ref"], source="voice"), 400, "invalid_request")
        self.assertEqual(self.approve(job_id, deleting["ref"], source="phone"), {"ok": True})
        approve = [event["body"] for event in self.downs(bridge) if event["type"] == "approve"][-1]
        self.assertEqual(approve, {"ref": deleting["ref"], "decision": "allow-once", "voided": None})
        self.post(bridge, (job_id, "resolved", {"ref": deleting["ref"], "outcome": "approved", "by": "aster"}))
        sending = self.confirm(verb="send")
        self.post(bridge, (job_id, "confirm", sending))
        self.fails(lambda: self.approve(job_id, sending["ref"], source="voice"), 400, "invalid_request")
        self.assertEqual(self.approve(job_id, sending["ref"], decision="deny", source="voice"), {"ok": True},
                         "a spoken cancel during the undo window denies")

    def test_decide_approve_refused_when_halted(self):
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        sent = self.confirm()
        self.post(bridge, (job_id, "confirm", sent))
        self.store.stop_all(self.WS, {"clientId": cid(), "source": "voice"})
        self.fails(lambda: self.approve(job_id, sent["ref"]), 409, "hands_halted")
        self.fails(lambda: self.approve(job_id, sent["ref"], decision="deny"), 409, "job_closed")
        self.assertEqual([event["type"] for event in self.downs(bridge)], ["job", "stop_all"])
        self.store.resume(self.WS, {"clientId": cid()})
        other = self.running(bridge, kind="errand")
        sent = self.confirm()
        self.post(bridge, (other, "confirm", sent))
        self.assertEqual(self.approve(other, sent["ref"]), {"ok": True})

    def test_stop_all_voids_undelivered_approve(self):
        bridge = self.ready()
        fetched, unfetched, denied = (self.running(bridge, kind="errand") for _ in range(3))
        refs = {}
        for job_id in (fetched, unfetched, denied):
            refs[job_id] = self.confirm()
            self.post(bridge, (job_id, "confirm", refs[job_id]))
        self.approve(fetched, refs[fetched]["ref"])
        self.approve(denied, refs[denied]["ref"], decision="deny")
        acknowledged = self.downs(bridge)[-1]["seq"]
        self.store.down_events(bridge, acknowledged)  # the bridge applied everything so far
        self.approve(unfetched, refs[unfetched]["ref"])
        self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})
        approvals = {event["jobId"]: event["body"] for event in self.downs(bridge) if event["type"] == "approve"}
        self.assertEqual(approvals[fetched], {"ref": refs[fetched]["ref"], "decision": "allow-once", "voided": None})
        self.assertEqual(approvals[denied], {"ref": refs[denied]["ref"], "decision": "deny", "voided": None})
        self.assertEqual(approvals[unfetched], {"ref": refs[unfetched]["ref"], "decision": "deny", "voided": "stop_all"})
        page = self.store.down_events(bridge, acknowledged)
        self.assertEqual([event["type"] for event in page["events"]], ["approve", "stop_all"])
        self.assertEqual(page["halted"], True)

    def test_inbox_acknowledges_only_its_after(self):
        """B6 and WIRE section 13: downAck is the after of the bridge's latest poll, never the page that poll was sent.
        An approval on a page the bridge has not applied yet is still voided by stop everything."""
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        sent = self.confirm()
        self.post(bridge, (job_id, "confirm", sent))
        applied = self.store.down_events(bridge, 0)["next"]
        self.approve(job_id, sent["ref"])
        page = self.store.down_events(bridge, applied)   # the approve goes out on this page; not applied yet
        self.assertEqual([event["type"] for event in page["events"]], ["approve"])
        self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})
        approvals = [event["body"] for event in self.downs(bridge) if event["type"] == "approve"]
        self.assertEqual(approvals, [{"ref": sent["ref"], "decision": "deny", "voided": "stop_all"}])

    def test_an_after_above_downseq_acknowledges_only_downseq(self):
        """B6 and WIRE sections 5 and 13: an inbox poll whose after is above the workspace's downSeq gets next downSeq
        and acknowledges only downSeq, never more, so downAck never covers a seq that is not written yet. An allow-once
        the phone decides after that poll takes such a seq; it stays above downAck, and stop everything voids it. Both
        an after just above downSeq and a far one."""
        for above in (1, 10 ** 6):
            with self.subTest(above=above):
                ws = hashlib.sha256(("ack-above|%d" % above).encode("ascii")).hexdigest()
                bridge = self.ready(ws)
                job_id = self.running(bridge, ws=ws, kind="errand")
                sent = self.confirm()
                self.post(bridge, (job_id, "confirm", sent))
                top = self.stored(ws)["head"]["downSeq"]
                page = self.store.down_events(bridge, top + above)
                self.assertEqual((page["events"], page["next"], page["halted"]), ([], top, False))
                acknowledged = self.stored(ws)["head"]["downAck"]
                self.approve(job_id, sent["ref"], ws=ws)   # down top + 1: at or below that poll's after
                self.store.stop_all(ws, {"clientId": cid(), "source": "phone"})
                approvals = [event["body"] for event in self.downs(bridge) if event["type"] == "approve"]
                self.assertEqual((acknowledged, approvals),
                                 (top, [{"ref": sent["ref"], "decision": "deny", "voided": "stop_all"}]),
                                 "downAck stops at downSeq, so the approval decided after the poll is still voided")

    def test_a_held_poll_with_an_after_above_downseq_skips_nothing(self):
        """B6 and WIRE section 5: an inbox long-poll (wait up to 25) whose after is above the workspace's downSeq comes
        back at once, empty, with next the downSeq it read; it is never held. Held, its later pages would read from that
        after, so an allow-once the phone approved during the hold, at a seq that after covers, would be skipped: the
        reply's next would pass it, the bridge's next poll would acknowledge it unseen, and stop everything would leave
        it allow-once. Here the phone approves while the poll is out (on another instance, so its write wakes no poll
        here; right after the reply when that comes at once): the approval comes on the follow-up page from that next,
        and stop everything still voids it. The long-poll of the test above, with both an after just above downSeq and
        a far one."""
        for above in (1, 10 ** 6):
            with self.subTest(above=above):
                ws = hashlib.sha256(("held-above|%d" % above).encode("ascii")).hexdigest()
                bridge = self.ready(ws)
                job_id = self.running(bridge, ws=ws, kind="errand")
                sent = self.confirm()
                self.post(bridge, (job_id, "confirm", sent))
                top = self.stored(ws)["head"]["downSeq"]
                other, written = self.make_store(), []

                def approve():   # the phone's allow-once, on another instance
                    written.append(other.decide(ws, {"jobId": job_id, "ref": sent["ref"], "kind": "confirm",
                                                     "decision": "approve", "source": "lens", "shownMs": 2400,
                                                     "clientId": cid()}))

                def approve_while_waiting(condition, timeout):
                    if not written:
                        approve()
                    self.mono[0] += timeout
                    return False

                poller, info = self.make_store(wait=approve_while_waiting), {}
                page = poller.wait_down(bridge, top + above, 25, info=info)
                if not written:   # it came back at once: the phone approves while that reply is on its way
                    approve()
                follow = self.store.down_events(bridge, page["next"])   # the bridge goes on from next
                delivered = [(event["type"], event["body"]["decision"]) for event in follow["events"]]
                self.store.stop_all(ws, {"clientId": cid(), "source": "phone"})
                approvals = [event["body"] for event in self.downs(bridge) if event["type"] == "approve"]
                self.assertEqual((page["events"], page["next"], page["halted"], info["woke"], delivered, approvals),
                                 ([], top, False, "now", [("approve", "allow-once")],
                                  [{"ref": sent["ref"], "decision": "deny", "voided": "stop_all"}]),
                                 "answered at once with next the downSeq read: the approval comes on the follow-up "
                                 "page, and stop everything still voids it")

    def test_stop_all_voids_at_most_the_8_newest_approvals(self):
        """Stop everything rewrites at most the 8 newest allow-once approvals the bridge has not acknowledged, so with
        5 queued jobs to close as well its transaction stays within 25 writes. An older approval only reaches a bridge
        that has stopped polling its inbox, and the bridge drops every event before a page's stop_all (WIRE section
        9)."""
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        refs = []
        for _ in range(HandsLimits.APPROVALS_KEPT + 1):
            sent = self.confirm()
            self.post(bridge, (job_id, "confirm", sent))
            self.approve(job_id, sent["ref"])
            self.post(bridge, (job_id, "resolved", {"ref": sent["ref"], "outcome": "approved", "by": "aster"}))
            refs.append(sent["ref"])
        self.post(bridge, (job_id, "result", RESULT))
        for _ in range(HandsLimits.MAX_OPEN):
            self.job(kind="errand")
        self.assertEqual(self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"}),
                         {"ok": True, "jobs": HandsLimits.MAX_OPEN, "halted": True})
        approvals = [event["body"] for event in self.downs(bridge) if event["type"] == "approve"]
        self.assertEqual(approvals, [{"ref": refs[0], "decision": "allow-once", "voided": None}] +
                         [{"ref": ref, "decision": "deny", "voided": "stop_all"} for ref in refs[1:]])
        self.assertLessEqual(self.max_writes(), HandsLimits.WRITES_PER_TRANSACTION)

    def test_steer_extend_once_updates_limits(self):
        bridge = self.ready()
        job_id = self.running(bridge)
        client = cid()
        self.assertEqual(self.store.steer(self.WS, {"jobId": job_id, "text": "under £100", "extend": False, "clientId": cid()}),
                         {"ok": True, "hardSec": 60})
        self.assertEqual(self.store.steer(self.WS, {"jobId": job_id, "text": "keep looking", "extend": True, "clientId": client}),
                         {"ok": True, "hardSec": 180})
        self.assertEqual(self.view(job_id)["limits"], {"softSec": 20, "wrapSec": 165, "hardSec": 180, "extended": True})
        self.assertEqual(self.store.steer(self.WS, {"jobId": job_id, "text": "keep looking", "extend": True, "clientId": cid()}),
                         {"ok": True, "hardSec": 180}, "a later extend is a plain steer")
        self.assertEqual(self.store.steer(self.WS, {"jobId": job_id, "text": "keep looking", "extend": True, "clientId": client}),
                         {"ok": True, "hardSec": 180}, "a retry")
        steers = [event["body"] for event in self.downs(bridge) if event["type"] == "steer"]
        plain = {"softSec": 20, "wrapSec": 45, "hardSec": 60, "extended": False}
        extended = {"softSec": 20, "wrapSec": 165, "hardSec": 180, "extended": True}
        self.assertEqual(steers, [{"text": "under £100", "extend": False, "limits": plain},
                                  {"text": "keep looking", "extend": True, "limits": extended},
                                  {"text": "keep looking", "extend": False, "limits": extended}])
        for kind, wrap, hard in (("errand", 870, 900), ("other", 450, 480)):
            other = self.running(bridge, kind=kind)
            self.assertEqual(self.store.steer(self.WS, {"jobId": other, "text": "keep going", "extend": True,
                                                        "clientId": cid()})["hardSec"], hard)
            self.assertEqual(self.view(other)["limits"], {"softSec": None, "wrapSec": wrap, "hardSec": hard, "extended": True})
        self.fails(lambda: self.store.steer(self.WS, {"jobId": "j_" + "3" * 16, "text": "x y", "extend": False,
                                                      "clientId": cid()}), 404, "job_not_found")
        self.post(bridge, (job_id, "result", RESULT))
        self.fails(lambda: self.store.steer(self.WS, {"jobId": job_id, "text": "more", "extend": False, "clientId": cid()}),
                   409, "job_closed")

    # -- clocks -----------------------------------------------------------------------------------------------------

    def test_server_backstop_fails_job_after_hard_plus_30s(self):
        bridge = self.ready()
        job_id = self.running(bridge)
        self.tick(HandsLimits.KINDS["prices"]["hardSec"] + HandsLimits.BACKSTOP_GRACE)
        self.beat(bridge)
        self.assertEqual(self.state(job_id), "running", "exactly hard + 30 s is not over it")
        self.tick(1)
        self.beat(bridge)
        backstop = {"code": "timeout", "text": "Your machine stopped answering, so the job was ended."}
        view = self.view(job_id)
        self.assertEqual((view["state"], view["error"]), ("failed", backstop))
        last = self.ups()[-1]
        self.assertEqual((last["type"], last["body"], last["bridgeAt"]), ("failed", backstop, None))
        late = self.post(bridge, (job_id, "result", RESULT))
        self.assertEqual((late["accepted"], late["closed"]), (0, [job_id]), "a late result after the backstop is dropped")
        # Keep looking moves the backstop to 180 + 30 s; errands get 600 + 30 s.
        extended = self.running(bridge)
        self.store.steer(self.WS, {"jobId": extended, "text": "keep looking", "extend": True, "clientId": cid()})
        errand = self.running(bridge, kind="errand")
        self.tick(91)
        self.beat(bridge)
        self.assertEqual([self.state(extended), self.state(errand)], ["running", "running"])
        self.tick(120)
        self.beat(bridge)
        self.assertEqual([self.state(extended), self.state(errand)], ["failed", "running"])
        self.tick(420)
        self.beat(bridge)
        self.assertEqual(self.state(errand), "failed")

    def test_backstop_excludes_needs_you(self):
        bridge = self.ready()
        job_id = self.running(bridge)
        self.tick(10)
        asked = self.question(expires=900)
        self.post(bridge, (job_id, "question", asked))
        for _ in range(10):  # 200 s while he reads the card
            self.tick(20)
            self.beat(bridge)
        self.assertEqual(self.state(job_id), "needs_you", "the clock stops while he is asked")
        self.post(bridge, (job_id, "resolved", {"ref": asked["ref"], "outcome": "answered", "by": "elsewhere"}))
        self.tick(79)
        self.beat(bridge)
        self.assertEqual(self.state(job_id), "running", "10 s + 79 s of running time")
        self.tick(2)
        self.beat(bridge)
        self.assertEqual(self.state(job_id), "failed", "10 s + 81 s is past 60 + 30 s")
        # The clock also stops for a confirm, and runs again from the decision.
        other = self.running(bridge)
        self.tick(30)
        sent = self.confirm(expires=600)
        self.post(bridge, (other, "confirm", sent))
        self.tick(300)
        self.beat(bridge)
        self.approve(other, sent["ref"], decision="deny")
        self.tick(59)
        self.beat(bridge)
        self.assertEqual(self.state(other), "running")
        self.tick(2)
        self.beat(bridge)
        self.assertEqual(self.state(other), "failed")

    def test_pending_item_resolved_by_the_server_after_grace(self):
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        asked = self.question(expires=60)
        self.post(bridge, (job_id, "question", asked))
        self.tick(60 + HandsLimits.PENDING_GRACE)
        self.beat(bridge)
        self.assertEqual(self.state(job_id), "needs_you")
        self.tick(1)
        self.beat(bridge)
        view = self.view(job_id)
        self.assertEqual((view["state"], view["pending"]), ("running", None))
        last = self.ups()[-1]
        self.assertEqual((last["type"], last["body"], last["bridgeAt"]),
                         ("resolved", {"ref": asked["ref"], "outcome": "expired", "by": "timeout"}, None))
        late = self.post(bridge, (job_id, "resolved", {"ref": asked["ref"], "outcome": "expired", "by": "timeout"}))
        self.assertEqual(late["accepted"], 0, "the bridge's own resolved for the same item is dropped")

    def test_pending_grace_also_clears_a_decided_item(self):
        """A bridge that dies after his decision never sends resolved: 30 s after the item's expiresAt the server
        resolves it, decided or not, so the job never keeps a stale item."""
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        sent = self.confirm(expires=60)
        self.post(bridge, (job_id, "confirm", sent))
        self.approve(job_id, sent["ref"], decision="deny")
        self.tick(60 + HandsLimits.PENDING_GRACE)
        self.beat(bridge)
        view = self.view(job_id)
        self.assertEqual((view["state"], view["pending"]["decided"]), ("running", True))
        self.tick(1)
        self.beat(bridge)
        view = self.view(job_id)
        self.assertEqual((view["state"], view["pending"]), ("running", None))
        last = self.ups()[-1]
        self.assertEqual((last["type"], last["body"], last["bridgeAt"]),
                         ("resolved", {"ref": sent["ref"], "outcome": "expired", "by": "timeout"}, None))
        self.fails(lambda: self.approve(job_id, sent["ref"], decision="deny"), 409, "already_resolved")

    def test_time_rules_run_before_the_request(self):
        """WIRE section 10: the time rules that are due run at the start of the next lane request, before it is
        applied. A result posted as the first request after the backstop is dropped; a decision that comes first after
        the pending grace finds the item already resolved by the server."""
        bridge = self.ready()
        job_id = self.running(bridge)
        self.tick(HandsLimits.KINDS["prices"]["hardSec"] + HandsLimits.BACKSTOP_GRACE + 1)
        late = self.post(bridge, (job_id, "result", RESULT))
        self.assertEqual((late["accepted"], late["closed"]), (0, [job_id]))
        view = self.view(job_id)
        self.assertEqual((view["state"], view["error"]["code"], view["result"]), ("failed", "timeout", None))
        asking = self.running(bridge, kind="errand")
        asked = self.question(expires=60)
        self.post(bridge, (asking, "question", asked))
        self.tick(60 + HandsLimits.PENDING_GRACE + 1)
        self.fails(lambda: self.answer(asking, asked["ref"], choice=1), 409, "already_resolved")
        last = self.ups()[-1]
        self.assertEqual((last["jobId"], last["type"], last["body"]),
                         (asking, "resolved", {"ref": asked["ref"], "outcome": "expired", "by": "timeout"}))
        self.assertEqual([event["type"] for event in self.downs(bridge)].count("answer"), 0)

    def test_stalled_after_90s_without_heartbeat(self):
        bridge = self.ready()
        running = self.running(bridge, kind="errand")
        asking = self.running(bridge, kind="errand")
        self.post(bridge, (asking, "question", self.question(expires=3600)))
        queued = self.job(kind="errand")
        # A job cancelled at 29 s closes at 89 s, so the time rules run at 89 s too: that is still not 90 s.
        cancelled = self.running(bridge, kind="errand")
        self.tick(HandsLimits.STALLED_AFTER - 1 - HandsLimits.CANCEL_WITHOUT_BRIDGE)
        self.store.cancel(self.WS, {"jobId": cancelled, "clientId": cid()})
        self.tick(HandsLimits.CANCEL_WITHOUT_BRIDGE)
        self.store.status(self.WS)
        self.assertEqual(self.state(cancelled), "cancelled")
        self.assertEqual([self.state(job) for job in (running, asking, queued)], ["running", "needs_you", "queued"])
        self.tick(1)
        self.store.status(self.WS)
        self.assertEqual([self.state(job) for job in (running, asking, queued)], ["stalled", "stalled", "queued"])
        self.beat(bridge)
        self.assertEqual([self.state(job) for job in (running, asking)], ["running", "needs_you"], "a heartbeat revives them")
        self.tick(HandsLimits.STALLED_AFTER)
        self.store.status(self.WS)
        self.assertEqual(self.state(running), "stalled")
        self.post(bridge, (running, "log", LOG))
        self.assertEqual([self.state(job) for job in (running, asking)], ["running", "needs_you"], "so does any event")
        self.tick(HandsLimits.STALLED_AFTER - 1)
        self.store.status(self.WS)
        self.assertEqual(self.state(running), "running", "an event counts as a sign of life")

    def test_stalled_job_revives_by_its_item(self):
        """WIRE section 10: a stalled job goes back to needs_you only while its item is still undecided; after his
        decision it runs again."""
        bridge = self.ready()
        undecided, decided = self.running(bridge, kind="errand"), self.running(bridge, kind="errand")
        refs = {}
        for job_id in (undecided, decided):
            refs[job_id] = self.question(expires=3600)
            self.post(bridge, (job_id, "question", refs[job_id]))
        self.answer(decided, refs[decided]["ref"], choice=1)
        self.tick(HandsLimits.STALLED_AFTER)
        self.store.status(self.WS)
        self.assertEqual([self.state(undecided), self.state(decided)], ["stalled", "stalled"])
        self.beat(bridge)
        self.assertEqual([self.state(undecided), self.state(decided)], ["needs_you", "running"])
        self.assertEqual(self.view(decided)["pending"]["decided"], True)

    def test_queued_errand_expires_after_6h(self):
        bridge = self.ready()
        prices = self.job()
        self.tick(61)
        errand = self.job(kind="errand", heard=["sign me up for a free trial at that gym"])
        other = self.job(kind="other")
        self.tick(HandsLimits.KINDS["errand"]["queuedMaxSec"] - 1)
        self.store.status(self.WS)
        self.assertEqual([self.state(job) for job in (prices, errand, other)], ["queued"] * 3)
        self.tick(1)
        self.store.status(self.WS)
        self.assertEqual([self.state(job) for job in (prices, errand, other)], ["queued", "failed", "failed"])
        view = self.view(errand)
        self.assertEqual(view["error"], {"code": "machine_offline",
                                         "text": "Your machine was offline for 6 hours, so the job never started."})
        failures = [event for event in self.ups() if event["type"] == "failed"]
        self.assertEqual({event["jobId"] for event in failures}, {errand, other})
        self.assertTrue(all(event["bridgeAt"] is None for event in failures))
        job_event = next(event for event in self.downs(bridge) if event["jobId"] == errand)
        self.assertEqual(job_event["body"]["heard"], [], "a job that closes without starting forgets his words")
        self.tick(7 * DAY)
        self.store.status(self.WS)
        self.assertEqual(self.view(prices)["error"]["code"], "expired", "any open job fails expired after 7 days")

    def test_open_job_expires_at_exactly_7_days(self):
        """WIRE section 10: any open job fails expired 7 days after create, at that moment."""
        self.ready()
        job_id = self.job()   # prices has no queue limit, so it can wait in the queue the whole 7 days
        self.tick(HandsLimits.OPEN_JOB_TTL - 1)
        self.store.status(self.WS)
        self.assertEqual(self.state(job_id), "queued")
        self.tick(1)
        self.store.status(self.WS)
        expired = {"code": "expired", "text": "This job was open for 7 days, so it was closed."}
        view = self.view(job_id)
        self.assertEqual((view["state"], view["error"]), ("failed", expired))
        last = self.ups()[-1]
        self.assertEqual((last["jobId"], last["type"], last["body"], last["bridgeAt"]), (job_id, "failed", expired, None))

    def test_sweep_deletes_closed_after_24h(self):
        bridge = self.ready()
        done = self.running(bridge, kind="errand")
        self.post(bridge, (done, "progress", {"step": "Reading", "found": [], "slot": "running"}), (done, "result", RESULT))
        self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})
        self.store.resume(self.WS, {"clientId": cid()})
        self.post(bridge, (None, "notice", {"code": "resumed", "header": None, "aborted": None, "cronPaused": None}))
        self.tick(DAY - 120)
        self.beat(bridge)
        kept = self.running(bridge, kind="errand")
        stored = self.stored(self.WS)
        self.assertIn(done, stored["jobs"])
        self.tick(119)
        self.store.status(self.WS)
        self.assertIn(done, self.stored(self.WS)["jobs"], "not yet 24 h after it closed")
        self.tick(2)
        self.store.status(self.WS)
        self.assertIn(done, self.stored(self.WS)["jobs"], "at most one sweep every 10 minutes")
        self.assertNotIn(done, [view["jobId"] for view in self.store.list_jobs(self.WS, open_only=False)["jobs"]])
        self.tick(HandsLimits.SWEEP_EVERY)
        self.store.status(self.WS)
        stored = self.stored(self.WS)
        self.assertNotIn(done, stored["jobs"])
        self.assertIn(kept, stored["jobs"])
        self.assertFalse([event for event in stored["up"].values() if event["jobId"] == done])
        self.assertFalse([event for event in stored["down"].values() if event["jobId"] in (done, None)],
                         "the job's events and the workspace events older than 24 h are gone")
        self.assertFalse([event for event in stored["up"].values() if event["jobId"] is None])
        self.assertTrue([event for event in stored["up"].values() if event["jobId"] == kept], "a younger job keeps its events")
        self.assertTrue([event for event in stored["down"].values() if event["jobId"] == kept])

    def test_retention_edges_to_the_millisecond(self):
        """WIRE section 13 retention at each cutoff and 1 ms either side, on both backends (the local filters and the
        Firestore range queries): a closed job and its events go once it has been closed exactly 24 h, a workspace event
        once it is exactly 24 h old, and a pairing document once it expired exactly 10 minutes ago. Each is kept 1 ms
        before that, and gone 1 ms after."""
        bridge = self.ready()
        start = int(round(self.now[0] * 1000))
        closed = []
        for offset in range(3):   # at start, start + 1 ms and start + 2 ms: a job closes, a stop and a resume come, and
            self.now[0] = (start + offset) / 1000   # the bridge's workspace notice acknowledges the resume
            job_id = self.job(kind="errand")
            self.store.cancel(self.WS, {"jobId": job_id, "clientId": cid()})   # a queued job closes at once
            self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})
            self.store.resume(self.WS, {"clientId": cid()})
            self.post(bridge, (None, "notice", {"code": "resumed", "header": None, "aborted": None, "cronPaused": None}))
            closed.append(job_id)
        stored = self.stored(self.WS)
        self.assertEqual(sorted(view["closedAt"] for view in stored["jobs"].values()), [start, start + 1, start + 2])
        self.assertEqual(sorted(doc["at"] for doc in stored["up"].values() if doc["jobId"] is None),
                         [start, start + 1, start + 2])
        # The next request, exactly 24 h after the second close, sweeps (the last sweep was over 10 minutes ago).
        self.now[0] = (start + 1 + HandsLimits.CLOSED_JOB_TTL * 1000) / 1000
        self.store.status(self.WS)
        stored = self.stored(self.WS)
        self.assertEqual(sorted(stored["jobs"]), [closed[2]], "closed 24 h + 1 ms and exactly 24 h ago: gone")
        self.assertEqual({doc["jobId"] for doc in stored["up"].values()}, {closed[2], None}, "its events go with the job")
        self.assertEqual({doc["jobId"] for doc in stored["down"].values()}, {closed[2], None})
        self.assertEqual([doc["at"] for doc in stored["up"].values() if doc["jobId"] is None], [start + 2],
                         "workspace events 24 h + 1 ms and exactly 24 h old: gone; 24 h - 1 ms old: kept")
        self.assertEqual([doc["at"] for doc in stored["down"].values() if doc["jobId"] is None], [start + 2] * 2,
                         "the same for the stop_all and resume down events")
        # Pairing documents go 10 minutes after they expire: codes that expire at 1 ms apart, swept by the next start.
        begin = int(round(self.now[0] * 1000))
        codes = []
        for offset in range(3):
            self.now[0] = (begin + offset) / 1000
            codes.append(self.store.pair_start({"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0",
                                                "tokenHash": new_token()[1]})["code"])
        expired = [self.stored_global()["pairings"][code]["expiresAt"] for code in codes]
        self.assertEqual(expired, [begin + HandsLimits.PAIRING_EXPIRES * 1000 + offset for offset in range(3)])
        self.now[0] = (expired[1] + HandsLimits.PAIRING_AFTER_EXPIRY * 1000) / 1000
        self.store.pair_start({"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0",
                               "tokenHash": new_token()[1]})
        pairings = self.stored_global()["pairings"]
        self.assertEqual([code in pairings for code in codes], [False, False, True],
                         "expired 10 min + 1 ms and exactly 10 min ago: gone; 10 min - 1 ms ago: kept")

    # -- up events --------------------------------------------------------------------------------------------------

    def test_question_event_allows_zero_options(self):
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        free = self.question(options=())
        free["other"] = False
        self.assertEqual(self.post(bridge, (job_id, "question", free))["accepted"], 1)
        pending = self.view(job_id)["pending"]
        self.assertEqual((pending["options"], pending["other"], pending["kind"], pending["decided"]), ([], True, "question", False))
        self.answer(job_id, free["ref"], text="within two miles", source="voice")
        self.assertEqual(self.downs(bridge)[-1]["body"], {"ref": free["ref"], "choice": None, "label": None,
                                                          "text": "within two miles"})
        self.post(bridge, (job_id, "resolved", {"ref": free["ref"], "outcome": "answered", "by": "aster"}))
        one = self.question(options=("Within 1 mile",))
        one["other"] = False
        self.post(bridge, (job_id, "question", one))
        self.assertEqual(self.view(job_id)["pending"]["other"], True, "0 or 1 options: always free text")
        self.answer(job_id, one["ref"], choice=1, source="phone")
        self.assertEqual(self.downs(bridge)[-1]["body"]["label"], "Within 1 mile")
        self.post(bridge, (job_id, "resolved", {"ref": one["ref"], "outcome": "answered", "by": "aster"}))
        many = self.question(options=("One", "Two", "Three", "Four", "Five"))
        self.post(bridge, (job_id, "question", many))
        self.assertEqual(self.view(job_id)["pending"]["options"], ["One", "Two", "Three", "Four"], "extra options dropped")

    def test_job_doc_has_no_heard(self):
        bridge = self.ready()
        words = "sign me up for the zebra trial please"
        job_id = self.job(kind="errand", heard=[words], request="Prepare a free trial sign-up at the gym near Islington.")
        stored = self.stored(self.WS)
        self.assertNotIn("heard", stored["jobs"][job_id])
        self.assertNotIn(words, json.dumps(stored["jobs"][job_id], ensure_ascii=False))
        self.assertNotIn(words, json.dumps(stored["head"], ensure_ascii=False))
        self.assertEqual(self.dump_text().count(words), 1, "his words live only in the down job event")
        self.assertEqual(self.downs(bridge)[0]["body"]["heard"], [words])
        view = self.view(job_id)
        self.assertNotIn("heard", view)
        self.assertNotIn("request", view)
        self.post(bridge, (job_id, "started", STARTED))
        self.assertNotIn(words, self.dump_text(), "emptied when the bridge posts started")
        self.assertEqual(self.downs(bridge)[0]["body"]["heard"], [])
        queued = self.job(kind="errand", heard=[words])
        self.store.cancel(self.WS, {"jobId": queued, "clientId": cid()})
        self.assertNotIn(words, self.dump_text(), "or when the job closes without starting")

    def test_up_event_limits_and_types(self):
        bridge = self.ready()
        job_id = self.running(bridge)
        good = {"id": cid(), "jobId": job_id, "type": "log", "bridgeAt": self.stamp(), "body": LOG}
        bad = [
            {**good, "type": "screenshot", "body": {"blobId": "s_1"}},       # unknown type
            {**good, "body": {}},                                           # missing key
            {**good, "type": "progress", "body": {"step": 3, "found": [], "slot": "running"}},  # wrong JSON type
            {**good, "type": "progress", "body": {"step": "Reading", "found": [], "slot": "sleeping"}},  # outside its set
            {**good, "id": "not-a-uuid"},
            {**good, "jobId": "j_123"},
            {**good, "jobId": None},                                        # only halted/resumed notices have no job
            {**good, "bridgeAt": "yesterday"},
            {**good, "type": "notice", "jobId": job_id, "body": {"code": "halted", "header": None, "aborted": 1, "cronPaused": 0}},
        ]
        for event in bad:
            with self.subTest(event=event):
                self.fails(lambda: self.store.post_up(bridge, {"events": [dict(good, id=cid()), event]}), 400, "invalid_request")
        self.fails(lambda: self.store.post_up(bridge, {"events": [], "extra": 1}), 400, "invalid_request")
        self.fails(lambda: self.store.post_up(bridge, {"events": "x"}), 400, "invalid_request")
        self.assertEqual(len([event for event in self.ups() if event["type"] == "log"]), 0, "a refused batch stores nothing")
        too_many = [dict(good, id=cid()) for _ in range(HandsLimits.BRIDGE_EVENTS + 1)]
        self.fails(lambda: self.store.post_up(bridge, {"events": too_many}), 413, "request_too_large")
        huge = [dict(good, id=cid(), body={"text": "x " * 2000}) for _ in range(20)]
        self.fails(lambda: self.store.post_up(bridge, {"events": huge}), 413, "request_too_large")
        self.assertEqual(self.post(bridge, *[(job_id, "log", LOG)] * HandsLimits.BRIDGE_EVENTS)["accepted"], 20)

        # Cut, never refused: a result over its limits, progress, a confirm with a newline.
        long_label = "Ryanair from London Stansted to Warsaw Chopin on Monday morning"
        result = {**RESULT, "hero": "£84 return each way", "label": long_label,
                  "rows": [{"label": "easyJet 9:40 Gatwick North", "value": "£91"}, {"label": "Wizz 06:00", "value": "£95"},
                           {"label": "LOT 12:00", "value": "£120"}, {"label": "BA 15:00", "value": "£180"}, "bad row"],
                  "summary": "Cheap " * 80,
                  "sources": [{"name": "Plain", "url": "http://example.org/a"}] +
                             [{"name": f"Site {n}", "url": f"https://www.google.com/{n}"} for n in range(6)] +
                             [{"name": "Long", "url": "https://www.google.com/" + "a" * 300}],
                  "unknownKey": "dropped"}
        step = "Google Flights · reading every single fare on the page"
        progress = {"step": step, "found": ["one", "two", "three", "four", "five"], "slot": "running", "extra": 1}
        sent = {**self.confirm(), "preview": "Line one\nLine two\u0007 end", "title": "Send email to Sam Patel right now?"}
        other = self.running(bridge, kind="errand")
        self.post(bridge, (other, "progress", progress), (other, "confirm", sent))
        self.post(bridge, (job_id, "result", result))
        stored = {event["type"]: event["body"] for event in self.ups() if event["jobId"] in (job_id, other)}
        clean = stored["result"]
        self.assertEqual(clean["hero"], "")
        self.assertTrue(clean["summary"].startswith("£84 return each way. Cheap"))
        self.assertLessEqual(len(clean["summary"]), 300)
        self.assertEqual(clean["label"], "Ryanair from London Stansted to Warsaw")
        self.assertEqual(clean["rows"], [{"label": "easyJet 9:40", "value": "£91"}, {"label": "Wizz 06:00", "value": "£95"},
                                         {"label": "LOT 12:00", "value": "£120"}])
        self.assertEqual([source["url"] for source in clean["sources"]], [f"https://www.google.com/{n}" for n in range(5)])
        self.assertNotIn("unknownKey", clean)
        self.assertEqual(set(clean), set(RESULT))
        self.assertEqual(stored["progress"], {"step": "Google Flights · reading every single", "found": ["three", "four", "five"],
                                              "slot": "running"})
        self.assertEqual(stored["confirm"]["preview"], "Line one\nLine two end")
        self.assertEqual(stored["confirm"]["title"], "Send email to Sam Patel")
        self.assertEqual(self.view(other)["lastStep"], "Google Flights · reading every single")

    def test_duplicate_bridge_event_id(self):
        bridge = self.ready()
        job_id = self.running(bridge)
        event = {"id": cid(), "jobId": job_id, "type": "progress", "bridgeAt": self.stamp(),
                 "body": {"step": "Reading", "found": [], "slot": "running"}}
        self.assertEqual(self.store.post_up(bridge, {"events": [event]})["accepted"], 1)
        again = self.store.post_up(bridge, {"events": [event]})
        self.assertEqual((again["accepted"], again["duplicates"], again["closed"]), (0, 1, []))
        twice = dict(event, id=cid())
        reply = self.store.post_up(bridge, {"events": [twice, twice]})
        self.assertEqual((reply["accepted"], reply["duplicates"]), (1, 1))
        self.assertEqual(len([e for e in self.ups() if e["type"] == "progress"]), 2)
        self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})
        self.store.resume(self.WS, {"clientId": cid()})   # the workspace notice below acknowledges this resume
        notice = {"id": cid(), "jobId": None, "type": "notice", "bridgeAt": self.stamp(),
                  "body": {"code": "resumed", "header": None, "aborted": None, "cronPaused": None}}
        self.assertEqual(self.store.post_up(bridge, {"events": [notice]})["accepted"], 1)
        self.assertEqual(self.store.post_up(bridge, {"events": [notice]})["duplicates"], 1)
        closing = {"id": cid(), "jobId": job_id, "type": "result", "bridgeAt": self.stamp(), "body": RESULT}
        self.assertEqual(self.store.post_up(bridge, {"events": [closing]})["accepted"], 1)
        retry = self.store.post_up(bridge, {"events": [closing]})
        self.assertEqual((retry["accepted"], retry["duplicates"], retry["closed"]), (0, 1, [job_id]))
        self.assertEqual(retry["upSeq"], self.store.status(self.WS)["upSeq"])

    def test_workspace_notices_one_per_state_change(self):
        """WIRE sections 8 and 13: a workspace notice (halted or resumed, jobId null) acknowledges a stop everything or a
        resume, so the server takes exactly one halted after each stop everything and one resumed after each resume. Any
        other is dropped, neither stored nor a duplicate: one with nothing to acknowledge, a repeat, the other code, or a
        halted that a resume overtook. A bridge that loops on them stores one (it stored 600 of 600 into a workspace that
        was never halted), and a resent event id is still a duplicate."""
        bridge = self.ready()

        def notices(*bodies):
            reply = self.post(bridge, *[(None, "notice", body) for body in bodies])
            self.assertEqual(reply["duplicates"], 0)
            return reply["accepted"]

        def stop():
            self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})

        def resume():
            self.store.resume(self.WS, {"clientId": cid()})

        def looping():   # 30 posts of 20 notices with fresh ids: 600
            return sum(notices(*[HALTED] * HandsLimits.BRIDGE_EVENTS) for _ in range(30))

        self.assertEqual(notices(HALTED, RESUMED), 0, "nothing to acknowledge")
        stray = {"id": cid(), "jobId": None, "type": "notice", "bridgeAt": self.stamp(), "body": HALTED}
        for _ in range(2):   # a dropped notice's id is not remembered: sent again, it is dropped again
            reply = self.store.post_up(bridge, {"events": [stray]})
            self.assertEqual((reply["accepted"], reply["duplicates"]), (0, 0))
        self.assertEqual(looping(), 0, "a looping bridge, never halted")
        stop()
        first = {"id": cid(), "jobId": None, "type": "notice", "bridgeAt": self.stamp(), "body": HALTED}
        repeats = [dict(first, id=cid(), body={**HALTED, "aborted": 7}) for _ in range(HandsLimits.BRIDGE_EVENTS - 1)]
        reply = self.store.post_up(bridge, {"events": [first] + repeats})
        self.assertEqual((reply["accepted"], reply["duplicates"]), (1, 0), "one halted per stop everything")
        self.assertEqual(self.store.post_up(bridge, {"events": [first]})["duplicates"], 1, "a resent id is a duplicate")
        self.assertEqual(looping(), 0, "a looping bridge, halted")
        self.assertEqual(notices(RESUMED), 0, "no resume to acknowledge")
        stop()   # already halted: nothing changes, so nothing more to acknowledge
        self.assertEqual(notices(HALTED), 0)
        resume()
        self.assertEqual(notices(HALTED, RESUMED, RESUMED), 1, "one resumed per resume; a late halted is dropped")
        # An acknowledgement the bridge never sent is not taken later: stop, resume and stop again, then one halted.
        stop()
        resume()
        stop()
        self.assertEqual(notices(RESUMED, HALTED, HALTED), 1)
        self.assertEqual([(event["body"]["code"], event["body"]["aborted"]) for event in self.ups() if event["jobId"] is None],
                         [("halted", 2), ("resumed", None), ("halted", 2)])

    def test_per_job_event_cap_keeps_result(self):
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        logs = self.post(bridge, *[(job_id, "log", LOG)] * 20)["accepted"]
        logs += self.post(bridge, *[(job_id, "log", LOG)] * 20)["accepted"]
        logs += self.post(bridge, *[(job_id, "log", LOG)] * 20)["accepted"]
        self.assertEqual(logs, HandsLimits.LOG_PER_JOB, "at most 50 log lines per job")
        count = 1 + HandsLimits.LOG_PER_JOB
        n = 0
        while count < HandsLimits.UP_PER_JOB:
            batch = min(20, HandsLimits.UP_PER_JOB - count)
            reply = self.post(bridge, *[(job_id, "progress", {"step": f"Step {n + i}", "found": [], "slot": "running"})
                                        for i in range(batch)])
            self.assertEqual(reply["accepted"], batch)
            count += batch
            n += batch
        reply = self.post(bridge, (job_id, "progress", {"step": "One more", "found": [], "slot": "running"}))
        self.assertEqual(reply["accepted"], 0, "progress past 600 events is dropped")
        reply = self.post(bridge, (job_id, "result", RESULT))
        self.assertEqual(reply["accepted"], 1, "a result is always taken")
        self.assertEqual(self.state(job_id), "done")
        self.assertEqual(len([e for e in self.ups() if e["jobId"] == job_id]), HandsLimits.UP_PER_JOB + 1)

    def fill(self, bridge, job_id, count, slot="running"):
        """Posts progress until the job holds `count` up events."""
        held = len(self.held(job_id))
        while held < count:
            batch = min(HandsLimits.BRIDGE_EVENTS, count - held)
            reply = self.post(bridge, *[(job_id, "progress", {"step": f"Step {held + i}", "found": [], "slot": slot})
                                        for i in range(batch)])
            self.assertEqual(reply["accepted"], batch)
            held += batch

    def held(self, job_id):
        return [event["type"] for event in self.ups() if event["jobId"] == job_id]

    def test_event_cap_drops_notices_and_questions_keeps_result(self):
        """WIRE section 8: past 600 up events a job takes only its one-way moves. A bridge that turns every secret
        request into a notice, or keeps asking, no longer grows the job's events, its writes or the phone's pages."""
        bridge = self.ready()
        job_id, other = self.running(bridge, kind="errand"), self.running(bridge, kind="errand")
        self.fill(bridge, job_id, HandsLimits.UP_PER_JOB)
        self.fill(bridge, other, HandsLimits.UP_PER_JOB)
        secret = {"code": "secret_requested", "header": "GITHUB_TOKEN", "aborted": None, "cronPaused": None}
        # The confirm goes to the other job, so a stored question can't hide it behind the one-open-item rule.
        for target, kind, body in ((job_id, "notice", secret), (job_id, "notice", NOTICE),
                                   (job_id, "question", self.question()), (other, "confirm", self.confirm()),
                                   (job_id, "log", LOG), (job_id, "progress", {"step": "One more", "found": [], "slot": "running"})):
            with self.subTest(kind=kind):
                reply = self.post(bridge, (target, kind, body))
                self.assertEqual((reply["accepted"], reply["duplicates"], reply["closed"]), (0, 0, []), "dropped")
        looping = self.post(bridge, *[(job_id, "notice", secret)] * HandsLimits.BRIDGE_EVENTS)
        self.assertEqual(looping["accepted"], 0, "a looping bridge's notices")
        views = [self.view(job) for job in (job_id, other)]
        self.assertEqual([(view["state"], view["pending"], view["lastStep"]) for view in views],
                         [("running", None, f"Step {HandsLimits.UP_PER_JOB - 1}")] * 2)
        self.assertEqual(self.post(bridge, (job_id, "result", RESULT))["accepted"], 1, "a result is always taken")
        self.assertEqual(self.post(bridge, (other, "cancelled", {"by": "elsewhere"}))["accepted"], 1, "and a cancel")
        self.assertEqual([self.state(job_id), self.state(other)], ["done", "cancelled"])
        self.assertEqual([len(self.held(job)) for job in (job_id, other)], [HandsLimits.UP_PER_JOB + 1] * 2)

    def test_event_cap_takes_the_resolved_that_closes_the_item_not_a_rejected_one(self):
        """WIRE section 8: past 600 a resolved that closes the open item is still taken: his answer, or the bridge's
        fail-closed deny of a confirm (B5). A rejected one opens the item again instead, so a bridge could send it
        without end: it is dropped, like a new question."""
        bridge = self.ready()
        for kind, item, closing in (("question", self.question(), {"outcome": "answered", "by": "aster"}),
                                    ("confirm", self.confirm(), {"outcome": "denied", "by": "timeout"})):
            with self.subTest(kind=kind):
                job_id = self.running(bridge, kind="errand")
                self.fill(bridge, job_id, HandsLimits.UP_PER_JOB - 1)
                ref = item["ref"]
                self.assertEqual(self.post(bridge, (job_id, kind, item))["accepted"], 1, "the 600th event")
                if kind == "question":
                    self.answer(job_id, ref, choice=1)
                else:
                    self.approve(job_id, ref)
                rejected = {"ref": ref, "outcome": "rejected", "by": "aster"}
                self.assertEqual(self.post(bridge, *[(job_id, "resolved", rejected)] * 5)["accepted"], 0)
                pending = self.view(job_id)["pending"]
                self.assertEqual((self.state(job_id), pending["ref"], pending["decided"]), ("running", ref, True))
                self.assertEqual(self.post(bridge, (job_id, "resolved", {"ref": ref, **closing}))["accepted"], 1)
                self.assertEqual((self.state(job_id), self.view(job_id)["pending"]), ("running", None))
                again = self.question()
                withdrawn = {"ref": again["ref"], "outcome": "cancelled", "by": "elsewhere"}
                reply = self.post(bridge, (job_id, "question", again), (job_id, "resolved", withdrawn))
                self.assertEqual(reply["accepted"], 0, "no new item opens past 600")
                self.assertEqual(self.post(bridge, (job_id, "failed", FAILED))["accepted"], 1, "a failure is taken")
                self.assertEqual(self.state(job_id), "failed")
                held = self.held(job_id)
                self.assertEqual((len(held), held[-3:]), (HandsLimits.UP_PER_JOB + 2, [kind, "resolved", "failed"]))

    def test_event_cap_still_starts_a_queued_job(self):
        """WIRE section 8: started can come only once, so it is taken past 600 too. Dropped, it would leave a running
        job shown as queued, with no backstop and his heard words kept until the job closes (B16)."""
        bridge = self.ready()
        job_id = self.job()   # prices: hard stop 60 s, backstop 90 s
        self.fill(bridge, job_id, HandsLimits.UP_PER_JOB, slot="waiting")
        self.assertEqual(self.state(job_id), "queued")
        self.assertEqual(self.post(bridge, (job_id, "notice", NOTICE))["accepted"], 0)
        self.assertEqual(self.post(bridge, (job_id, "started", STARTED))["accepted"], 1)
        self.assertEqual(self.state(job_id), "running")
        self.assertEqual([event["body"]["heard"] for event in self.downs(bridge)], [[]], "started forgets heard")
        self.tick(HandsLimits.KINDS["prices"]["hardSec"] + HandsLimits.BACKSTOP_GRACE + 1)
        self.beat(bridge)
        view = self.view(job_id)
        self.assertEqual((view["state"], view["error"]["code"]), ("failed", "timeout"), "the backstop still runs")
        held = self.held(job_id)
        self.assertEqual((len(held), held[-2:]), (HandsLimits.UP_PER_JOB + 2, ["started", "failed"]))

    def test_up_event_bodies_follow_their_kind(self):
        """WIRE sections 2 and 8: a notice keeps header only for secret_requested and the counts only for halted; a
        resolved outcome must fit its ref's kind; a hero of exactly 14 stays (only a longer one moves)."""
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        self.post(bridge, (job_id, "notice", {"code": "secret_requested", "header": "GITHUB_TOKEN", "aborted": 3, "cronPaused": 1}),
                  (job_id, "notice", {"code": "payment_denied", "header": "Shop checkout", "aborted": 1, "cronPaused": 1}))
        self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})   # the halted notice acknowledges it
        self.post(bridge, (None, "notice", {"code": "halted", "header": "Stopped", "aborted": 2, "cronPaused": 1}))
        self.assertEqual([event["body"] for event in self.ups() if event["type"] == "notice"],
                         [{"code": "secret_requested", "header": "GITHUB_TOKEN", "aborted": None, "cronPaused": None},
                          {"code": "payment_denied", "header": None, "aborted": None, "cronPaused": None},
                          {"code": "halted", "header": None, "aborted": 2, "cronPaused": 1}])
        for ref, outcome in (("q_" + "1" * 12, "approved"), ("q_" + "1" * 12, "denied"), ("c_" + "1" * 12, "answered")):
            with self.subTest(ref=ref, outcome=outcome):
                self.fails(lambda: self.post(bridge, (job_id, "resolved", {"ref": ref, "outcome": outcome, "by": "aster"})),
                           400, "invalid_request")
        hero = "£1,234.56 each"
        self.assertEqual(len(hero), HandsLimits.WIRE["result"]["hero"])
        self.post(bridge, (job_id, "result", {**RESULT, "hero": hero}))
        result = self.view(job_id)["result"]
        self.assertEqual((result["hero"], result["summary"]), (hero, RESULT["summary"]))

    def test_resolved_must_name_the_open_item(self):
        """WIRE section 8: a resolved clears the open item only when it names that item's ref; any other is dropped."""
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        asked = self.question()
        self.post(bridge, (job_id, "question", asked))
        stray = self.post(bridge, (job_id, "resolved", {"ref": "q_" + "9" * 12, "outcome": "answered", "by": "elsewhere"}))
        self.assertEqual((stray["accepted"], stray["duplicates"], stray["closed"]), (0, 0, []))
        view = self.view(job_id)
        self.assertEqual((view["state"], view["pending"]["ref"]), ("needs_you", asked["ref"]))

    def test_empty_log_line_is_dropped(self):
        """A log line that is empty after cleaning is dropped: counted neither as stored nor as a duplicate."""
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        reply = self.post(bridge, (job_id, "log", {"text": ""}), (job_id, "log", {"text": " \u0007 "}), (job_id, "log", LOG))
        self.assertEqual((reply["accepted"], reply["duplicates"], reply["closed"]), (1, 0, []))
        self.assertEqual([event["body"] for event in self.ups() if event["type"] == "log"], [LOG])

    def test_full_batch_stays_within_25_writes(self):
        """A batch is applied 10 events per transaction: 20 events that start 5 queued jobs (each start also rewrites
        the job's down event to forget heard) stay within 25 writes per transaction."""
        bridge = self.ready()
        jobs = [self.job(kind="errand") for _ in range(HandsLimits.MAX_OPEN)]
        events = [(job_id, "started", STARTED) for job_id in jobs]
        events += [(jobs[n % len(jobs)], "progress", {"step": f"Step {n}", "found": [], "slot": "running"}) for n in range(15)]
        reply = self.post(bridge, *events)
        self.assertEqual((reply["accepted"], reply["duplicates"], reply["closed"]), (20, 0, []))
        self.assertEqual([self.state(job_id) for job_id in jobs], ["running"] * len(jobs))
        self.assertEqual([event["body"]["heard"] for event in self.downs(bridge)], [[]] * len(jobs))
        self.assertLessEqual(self.max_writes(), HandsLimits.WRITES_PER_TRANSACTION)

    # -- polls ------------------------------------------------------------------------------------------------------

    def test_events_cursor_resume_no_gaps_no_dupes(self):
        bridge = self.ready()
        jobs = [self.running(bridge, kind="errand") for _ in range(3)]
        for round_ in range(4):
            for job_id in jobs:
                self.post(bridge, *[(job_id, "progress", {"step": f"Step {round_} {i}", "found": [], "slot": "running"})
                                    for i in range(20)])
        total = self.store.status(self.WS)["upSeq"]
        self.assertGreater(total, 2 * HandsLimits.PAGE)
        seen, cursor, pages = [], 0, 0
        while True:
            page = self.store.up_events(self.WS, cursor)
            self.assertEqual(set(page), {"events", "next", "resync", "halted", "machine", "retryAfterMs"})
            self.assertLessEqual(len(page["events"]), HandsLimits.PAGE)
            if not page["events"]:
                self.assertEqual(page["next"], cursor, "an empty page keeps the cursor")
                break
            self.assertEqual(page["next"], page["events"][-1]["seq"])
            seen.extend(event["seq"] for event in page["events"])
            cursor = page["next"]
            pages += 1
            if pages == 1:  # events arrive between pages
                self.post(bridge, (jobs[0], "log", LOG))
                total += 1
        self.assertEqual(seen, list(range(1, total + 1)))
        event = self.store.up_events(self.WS, 0)["events"][0]
        self.assertEqual(set(event), {"seq", "jobId", "type", "at", "bridgeAt", "body"})

    def test_resync_when_cursor_too_old(self):
        bridge = self.ready()
        job_id = self.running(bridge, kind="errand")
        self.post(bridge, (job_id, "result", RESULT))
        upseq = self.store.status(self.WS)["upSeq"]
        self.assertFalse(self.store.up_events(self.WS, 0)["resync"])
        self.tick(DAY + HandsLimits.SWEEP_EVERY + 1)
        self.store.status(self.WS)
        page = self.store.up_events(self.WS, 0)
        self.assertEqual((page["events"], page["next"], page["resync"]), ([], upseq, True))
        self.assertFalse(self.store.up_events(self.WS, upseq)["resync"])
        page = self.store.up_events(self.WS, upseq + 5)
        self.assertEqual((page["events"], page["next"], page["resync"]), ([], upseq, True), "newer than upSeq")
        # The bridge has no resync: a cursor above downSeq goes on from downSeq (one job event was ever written).
        page = self.store.down_events(bridge, 10 ** 6)
        self.assertEqual((page["events"], page["next"]), ([], 1))
        self.assertEqual(self.store.down_events(bridge, 0)["events"], [], "the swept job's down events are gone")

    def test_long_poll_answers_resync_at_once(self):
        """WIRE section 4: a resync page comes back at once; it is never held for the wait."""
        bridge = self.ready()
        self.running(bridge)
        waits = []

        def wait(condition, timeout):
            waits.append(timeout)
            self.mono[0] += timeout
            return False
        store = self.make_store(wait=wait)
        upseq = store.status(self.WS)["upSeq"]
        info = {}
        page = store.wait_up(self.WS, upseq + 5, 20, info=info)
        self.assertEqual((page["events"], page["next"], page["resync"]), ([], upseq, True))
        self.assertEqual((info["woke"], waits), ("now", []))

    def test_long_poll_wakes_locally(self):
        bridge = self.ready()
        job_id = self.running(bridge)
        after = self.store.status(self.WS)["upSeq"]
        waiting = threading.Event()

        def wait(condition, timeout):
            waiting.set()
            return condition.wait(timeout)
        store = self.make_store(monotonic=time.monotonic, wait=wait)
        results, info = {}, {}
        waiter = threading.Thread(target=lambda: results.update(page=store.wait_up(self.WS, after, 20, info=info)))
        waiter.start()
        self.assertTrue(waiting.wait(5))
        store.post_up(bridge, {"events": [{"id": cid(), "jobId": job_id, "type": "log", "bridgeAt": self.stamp(), "body": LOG}]})
        waiter.join(5)
        self.assertFalse(waiter.is_alive())
        self.assertEqual([event["type"] for event in results["page"]["events"]], ["log"])
        self.assertEqual(info["woke"], "local")
        # The bridge's inbox wakes on a decision the same way.
        asked = self.question()
        store.post_up(bridge, {"events": [{"id": cid(), "jobId": job_id, "type": "question", "bridgeAt": self.stamp(),
                                           "body": asked}]})
        downseq = store.down_events(bridge, 0)["next"]
        waiting.clear()
        info = {}
        waiter = threading.Thread(target=lambda: results.update(page=store.wait_down(bridge, downseq, 25, info=info)))
        waiter.start()
        self.assertTrue(waiting.wait(5))
        store.decide(self.WS, {"jobId": job_id, "ref": asked["ref"], "kind": "question", "choice": 1, "text": None,
                               "source": "lens", "clientId": cid()})
        waiter.join(5)
        self.assertFalse(waiter.is_alive())
        self.assertEqual([event["type"] for event in results["page"]["events"]], ["answer"])
        self.assertEqual(info["woke"], "local")

    def test_long_poll_rereads_head(self):
        bridge = self.ready()
        job_id = self.running(bridge)
        after = self.store.status(self.WS)["upSeq"]
        other = self.make_store()  # another instance over the same storage: its writes wake nobody here
        waits, written = [], []

        def wait(condition, timeout):
            waits.append(timeout)
            if len(waits) == 2 and not written:
                written.append(other.post_up(bridge, {"events": [{"id": cid(), "jobId": job_id, "type": "log",
                                                                  "bridgeAt": self.stamp(), "body": LOG}]}))
            self.mono[0] += timeout
            return False
        store = self.make_store(wait=wait)
        info = {}
        page = store.wait_up(self.WS, after, 20, info=info)
        self.assertEqual([event["type"] for event in page["events"]], ["log"])
        self.assertEqual(info["woke"], "reread")
        self.assertEqual(waits, [HandsLimits.DEVICE_REREAD] * 2, "seen within 2 s of the write")
        # With nothing new the poll ends at its wait, empty.
        waits.clear()
        info = {}
        page = store.wait_up(self.WS, page["next"], 20, info=info)
        self.assertEqual((page["events"], info["woke"]), ([], "timeout"))
        self.assertAlmostEqual(sum(waits), 20)
        self.assertTrue(all(timeout <= HandsLimits.DEVICE_REREAD for timeout in waits))
        # The bridge re-reads every 2 s.
        waits.clear()
        downseq = store.down_events(bridge, 0)["next"]
        store.wait_down(bridge, downseq, 4, info={})
        self.assertEqual(waits, [HandsLimits.BRIDGE_REREAD] * 2)

    def test_long_poll_ends_when_peer_gone(self):
        bridge = self.ready()
        self.running(bridge)
        after = self.store.status(self.WS)["upSeq"]
        gone = [False]

        def wait(condition, timeout):
            self.mono[0] += timeout
            gone[0] = True
            return False
        slots = threading.BoundedSemaphore(1)
        store = self.make_store(wait=wait, slots=slots)
        info = {}
        page = store.wait_up(self.WS, after, 20, peer_gone=lambda: gone[0], info=info)
        self.assertEqual((page["events"], info["woke"]), ([], "gone"))
        self.assertTrue(slots.acquire(blocking=False), "an abandoned poll frees its slot")
        # No slot free: an immediate empty reply that asks the caller to come back in 1 s.
        page = store.wait_up(self.WS, after, 20, info={})
        self.assertEqual((page["events"], page["retryAfterMs"]), ([], HandsLimits.BUSY_RETRY_MS))
        page = store.wait_down(bridge, 0, 25, info={})
        self.assertEqual(page["retryAfterMs"], None, "events waiting: no slot needed")
        slots.release()
        # A newer poll from the same caller ends the older one with an empty reply.
        waiting = threading.Event()

        def real_wait(condition, timeout):
            waiting.set()
            return condition.wait(timeout)
        store = self.make_store(monotonic=time.monotonic, wait=real_wait)
        results, first = {}, {}
        older = threading.Thread(target=lambda: results.update(
            page=store.wait_up(self.WS, after, 20, caller="phone-1", info=first)))
        older.start()
        self.assertTrue(waiting.wait(5))
        newer = store.wait_up(self.WS, after, 0, caller="phone-1", info={})
        older.join(5)
        self.assertFalse(older.is_alive())
        self.assertEqual((results["page"]["events"], first["woke"]), ([], "replaced"))
        self.assertEqual(newer["events"], [])

    def test_replaced_bridge_poll_is_refused(self):
        """WIRE section 5: a replaced or revoked bridge gets 401 bridge_revoked on every call, also from an inbox poll
        that was already waiting when the phone approved the next machine. It never receives that machine's job, with
        his request and heard words (B16). The phone's requests land on another instance here, as on Cloud Run."""
        _, old = self.pair(name="mac-standin", runtime="standin")
        self.beat(old, runtime="standin")
        after = self.store.down_events(old, 0)["next"]
        other = self.make_store()
        heard = "find me the cheapest direct flight to Warsaw on the 2nd"
        new, waits = [], []

        def replace_and_create(condition, timeout):
            waits.append(timeout)
            if not new:   # while the stand-in waits: the phone pairs the VM, which replaces it, and asks for a job
                _, bridge = self.pair(name="aster-machine", store=other)
                other.heartbeat(bridge, deepcopy(HEARTBEAT))
                other.create_job(self.WS, {"clientJobId": cid(), "kind": "prices", "label": "Flights WAW",
                                           "understood": "LON → WAW · Mon 2 Nov · direct",
                                           "request": "Find the cheapest direct flight from London to Warsaw on 2 November.",
                                           "heard": [heard], "context": {"timezone": "Europe/London",
                                                                         "local": "2026-10-24T09:12:05+01:00", "city": None},
                                           "offRecord": False})
                new.append(bridge)
            self.mono[0] += timeout
            return False
        store = self.make_store(wait=replace_and_create)
        self.fails(lambda: store.wait_down(old, after, 25, info={}), 401, "bridge_revoked")
        self.assertEqual(len(waits), 1, "refused at the first look after the replace")
        # The page itself checks too, so a replace that another instance commits between a poll's re-read and its
        # page read is refused on that page (white-box: the later-page read that every re-read leads to).
        self.fails(lambda: store._down_page(old, after, acknowledge=False), 401, "bridge_revoked")
        self.assertEqual([event["type"] for event in other.down_events(new[0], 0)["events"]], ["job"])
        self.assertEqual(other.down_events(new[0], 0)["events"][0]["body"]["heard"], [heard], "the new machine gets it")

        # A revoke from the phone ends a waiting poll at its next look too, with no new down event to read.
        cursor = other.down_events(new[0], 0)["next"]
        waits.clear()

        def revoke(condition, timeout):
            waits.append(timeout)
            if len(waits) == 1:
                other.revoke_bridge(self.WS, {"bridgeId": new[0]["bridgeId"]})
            self.mono[0] += timeout
            return False
        store = self.make_store(wait=revoke)
        self.fails(lambda: store.wait_down(new[0], cursor, 25, info={}), 401, "bridge_revoked")
        self.assertEqual(len(waits), 1, "not held for the rest of its 25 s")

    def test_replace_between_head_and_page_read_is_refused(self):
        """WIRE section 5 and B16: an inbox page is read after the head that its bridge check used. A replacement and a
        create that another instance commits exactly between those two reads (the phone pairs the VM, which replaces the
        stand-in, or removes the stand-in and pairs the VM, then asks for a job) never hand the replaced bridge the new
        job's request and heard words: a page that holds events is checked again against a fresh head read before it is
        returned. Both paths: the first page of an inbox call (which acknowledges its cursor) and a later page of a poll
        that was already waiting."""
        heard = "find me the cheapest direct flight to Warsaw on the 2nd"
        request = "Find the cheapest direct flight from London to Warsaw on 2 November."
        for move in ("replace", "revoke_then_pair"):
            for path in ("first_page", "later_page"):
                with self.subTest(move=move, path=path):
                    ws = hashlib.sha256(("gap|%s|%s" % (move, path)).encode("ascii")).hexdigest()
                    _, old = self.pair(ws, name="mac-standin", runtime="standin")
                    self.beat(old, runtime="standin")
                    own = self.job(ws=ws, kind="errand")   # the stand-in's own job: its page is never empty
                    other, new = self.make_store(), []

                    def replace_and_create():
                        if move == "revoke_then_pair":
                            other.revoke_bridge(ws, {"bridgeId": old["bridgeId"]})
                        _, bridge = self.pair(ws, name="aster-machine", store=other)
                        other.heartbeat(bridge, deepcopy(HEARTBEAT))
                        other.create_job(ws, {"clientJobId": cid(), "kind": "prices", "label": "Flights WAW",
                                              "understood": "LON → WAW · Mon 2 Nov · direct", "request": request,
                                              "heard": [heard], "context": {"timezone": "Europe/London",
                                                                            "local": "2026-10-24T09:12:05+01:00",
                                                                            "city": None},
                                              "offRecord": False})
                        new.append(bridge)

                    def steer_own(condition, timeout):   # while the poll waits: a down event for its own job
                        if not new:
                            other.steer(ws, {"jobId": own, "text": "also check Luton", "extend": False, "clientId": cid()})
                        self.mono[0] += timeout
                        return False

                    if path == "first_page":
                        poller, after = self.store, 0
                        call = lambda: poller.down_events(old, after)
                    else:
                        poller, after = self.make_store(wait=steer_own), self.store.down_events(old, 0)["next"]
                        call = lambda: poller.wait_down(old, after, 25, info={})
                    read_page = poller.backend.down_page

                    def gap(target, cursor, limit):   # between the head read (bridge checked) and the page read
                        if not new:
                            replace_and_create()
                        return read_page(target, cursor, limit)

                    with mock.patch.object(poller.backend, "down_page", gap):
                        self.fails(call, 401, "bridge_revoked")
                    self.assertEqual(len(new), 1, "the replace and the create landed between the two reads")
                    self.fails(lambda: self.store.down_events(old, after), 401, "bridge_revoked")
                    jobs = [event for event in other.down_events(new[0], 0)["events"]
                            if event["type"] == "job" and event["body"]["request"] == request]
                    self.assertEqual([event["body"]["heard"] for event in jobs], [[heard]], "the new machine gets it")

    def test_inbox_halted_is_never_older_than_the_page(self):
        """WIRE section 5: the bridge applies an inbox page, then reconciles to the reply's halted, so halted is never
        older than the page. A page holds only down events at or below the downSeq of the head that halted was read
        from: a stop everything (or a resume) that another instance commits between that head read and the page read
        comes on the next poll, with halted as it is then, so no reply pairs that stop_all with halted false, or that
        resume with halted true. Both paths: the first page of an inbox call, and a later page of a poll that was
        already waiting."""
        for move in ("stop_all", "resume"):
            for path in ("first_page", "later_page"):
                with self.subTest(move=move, path=path):
                    ws = hashlib.sha256(("halted|%s|%s" % (move, path)).encode("ascii")).hexdigest()
                    bridge = self.ready(ws)
                    job_id = self.running(bridge, ws=ws, kind="errand")
                    after = self.store.down_events(bridge, 0)["next"]   # the bridge applied its job event
                    other, moved, written = self.make_store(), [], []

                    def stop():
                        return other.stop_all(ws, {"clientId": cid(), "source": "phone"})

                    def steer():
                        return other.steer(ws, {"jobId": job_id, "text": "also check Luton", "extend": False,
                                                "clientId": cid()})

                    def resume():
                        return other.resume(ws, {"clientId": cid()})

                    # The event already waiting at the head read, the move that lands in the gap, and the two pages.
                    if move == "stop_all":
                        waiting, gap_move, pages = steer, stop, [(["steer"], False), (["stop_all"], True)]
                    else:
                        waiting, gap_move, pages = stop, resume, [(["stop_all"], True), (["resume"], False)]

                    def write_while_waiting(condition, timeout):   # another instance writes while the poll waits
                        if not written:
                            written.append(waiting())
                        self.mono[0] += timeout
                        return False

                    if path == "first_page":
                        waiting()
                        poller = self.store
                        call = lambda: poller.down_events(bridge, after)
                    else:
                        poller = self.make_store(wait=write_while_waiting)
                        call = lambda: poller.wait_down(bridge, after, 25, info={})
                    read_page = poller.backend.down_page

                    def gap(target, cursor, limit):   # between the head read (halted) and the page read
                        if not moved:
                            moved.append(gap_move())
                        return read_page(target, cursor, limit)

                    with mock.patch.object(poller.backend, "down_page", gap):
                        page = call()
                    self.assertEqual(len(moved), 1, "the move landed between the two reads")
                    types = [event["type"] for event in page["events"]]
                    self.assertFalse(("stop_all" in types and not page["halted"]) or ("resume" in types and page["halted"]),
                                     (types, page["halted"]))
                    self.assertEqual((types, page["halted"]), pages[0])
                    page = self.store.down_events(bridge, page["next"])
                    self.assertEqual(([event["type"] for event in page["events"]], page["halted"]), pages[1],
                                     "the move comes on the next poll")

    def test_events_halted_is_never_older_than_the_page(self):
        """WIRE section 4: an events page holds only up events at or below the upSeq of the head that its halted and
        machine come from, so halted is never older than the page. A stop everything and the bridge's notice halted
        that land between that head read and the page read come on the next poll, with halted true; a resume and its
        notice resumed likewise, with halted false. So the phone never meets that notice halted with halted false, or
        that notice resumed with halted true. Both paths: the first page of an events call, and a later page of a poll
        that was already waiting."""
        for move in ("stop_all", "resume"):
            for path in ("first_page", "later_page"):
                with self.subTest(move=move, path=path):
                    ws = hashlib.sha256(("events|%s|%s" % (move, path)).encode("ascii")).hexdigest()
                    bridge = self.ready(ws)
                    job_id = self.running(bridge, ws=ws, kind="errand")
                    if move == "resume":
                        self.store.stop_all(ws, {"clientId": cid(), "source": "phone"})
                        self.post(bridge, (None, "notice", HALTED))
                    after = self.store.status(ws)["upSeq"]
                    other, moved, written = self.make_store(), [], []
                    notice = HALTED if move == "stop_all" else RESUMED

                    def post(job, kind, body):
                        return other.post_up(bridge, {"events": [{"id": cid(), "jobId": job, "type": kind,
                                                                  "bridgeAt": self.stamp(), "body": deepcopy(body)}]})

                    def gap_move():   # the phone's stop (or resume), then the bridge's notice that acknowledges it
                        if move == "stop_all":
                            other.stop_all(ws, {"clientId": cid(), "source": "phone"})
                        else:
                            other.resume(ws, {"clientId": cid()})
                        return post(None, "notice", notice)

                    def write_while_waiting(condition, timeout):   # the bridge posts a log line while the poll waits
                        if not written:
                            written.append(post(job_id, "log", LOG))
                        self.mono[0] += timeout
                        return False

                    if path == "first_page":
                        post(job_id, "log", LOG)
                        poller = self.store
                        call = lambda: poller.up_events(ws, after)
                    else:
                        poller = self.make_store(wait=write_while_waiting)
                        call = lambda: poller.wait_up(ws, after, 20, info={})
                    read_page = poller.backend.up_page

                    def gap(target, cursor, limit):   # between the head read (halted, machine) and the page read
                        if not moved:
                            moved.append(gap_move())
                        return read_page(target, cursor, limit)

                    with mock.patch.object(poller.backend, "up_page", gap):
                        page = call()
                    self.assertEqual(len(moved), 1, "the move landed between the two reads")
                    self.assertEqual(moved[0]["accepted"], 1, "the notice was stored")
                    codes = [event["body"].get("code") for event in page["events"]]
                    self.assertFalse(("halted" in codes and not page["halted"]) or ("resumed" in codes and page["halted"]),
                                     (codes, page["halted"]))
                    self.assertEqual(([event["type"] for event in page["events"]], page["halted"]),
                                     (["log"], move == "resume"))
                    page = self.store.up_events(ws, page["next"])
                    self.assertEqual(([(event["type"], event["body"]["code"]) for event in page["events"]], page["halted"]),
                                     ([("notice", notice["code"])], move == "stop_all"), "the move comes on the next poll")

    def test_a_replaced_bridge_poll_moves_no_cursor(self):
        """WIRE sections 4 and 13: downAck is what the workspace's bridge has applied, and stop everything voids every
        allow-once approval above it (B6). A replaced bridge's inbox poll, however high its after, is refused before it
        moves anything: downAck and approveSeqs stay as the next machine left them, so its approval is still voided."""
        _, old = self.pair(name="mac-standin", runtime="standin")
        _, new = self.pair()
        self.beat(new)
        job_id = self.running(new, kind="errand")
        sent = self.confirm()
        self.post(new, (job_id, "confirm", sent))
        applied = self.store.down_events(new, 0)["next"]
        self.store.down_events(new, applied)   # the new machine applied its job event
        self.approve(job_id, sent["ref"])      # an allow-once it has not fetched yet
        head = self.stored(self.WS)["head"]
        before = (head["downAck"], list(head["approveSeqs"]))
        self.assertEqual(before, (applied, [applied + 1]))
        for after in (applied + 1, 10 ** 6):
            self.fails(lambda: self.store.down_events(old, after), 401, "bridge_revoked")
        head = self.stored(self.WS)["head"]
        self.assertEqual((head["downAck"], head["approveSeqs"]), before, "the replaced bridge moved nothing")
        self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})
        approvals = [event["body"] for event in self.downs(new) if event["type"] == "approve"]
        self.assertEqual(approvals, [{"ref": sent["ref"], "decision": "deny", "voided": "stop_all"}])

    # -- pairing ----------------------------------------------------------------------------------------------------

    def test_pairing_flow_token_hash_only(self):
        token, token_hash = new_token()
        started = self.store.pair_start({"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0", "tokenHash": token_hash})
        self.assertEqual(set(started), {"code", "words", "expiresIn"})
        self.assertRegex(started["code"], r"^\d{6}$")
        self.assertEqual((started["words"], started["expiresIn"]), (words_for(token_hash), 600))
        code = started["code"]
        self.assertEqual(self.store.pair_poll(token, {"code": code}), example("pair_poll", 0)["reply"])
        self.fails(lambda: self.store.pair_poll(new_token()[0], {"code": code}), 401, "bridge_unknown")
        self.fails(lambda: self.store.pair_poll("short", {"code": code}), 401, "bridge_unknown")
        self.fails(lambda: self.store.pair_poll(token, {"code": "000000" if code != "000000" else "000001"}), 404,
                   "pairing_not_found")
        self.fails(lambda: self.store.pair_approve(self.WS, {"code": code, "approve": True}), 404, "pairing_not_found")
        claimed = self.store.pair_claim(self.WS, {"code": code})
        self.assertEqual(claimed, {"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0",
                                   "words": started["words"], "replaces": None, "expiresIn": 600})
        self.fails(lambda: self.store.pair_claim(self.OTHER, {"code": code}), 404, "pairing_not_found")
        approved = self.store.pair_approve(self.WS, {"code": code, "approve": True})
        self.assertEqual(set(approved), {"bridge", "declined"})
        self.assertEqual(approved["declined"], False)
        self.assertEqual(approved["bridge"]["name"], "aster-machine")
        self.assertRegex(approved["bridge"]["bridgeId"], r"^b_[0-9a-f]{12}$")
        self.assertEqual(self.store.pair_approve(self.WS, {"code": code, "approve": True}), approved, "a retry")
        self.assertEqual(self.store.pair_poll(token, {"code": code}),
                         {"status": "approved", "bridgeId": approved["bridge"]["bridgeId"], "fromSeq": 0})
        self.fails(lambda: self.store.pair_poll(token, {"code": code}), 404, "pairing_not_found")
        bridge = self.store.bridge_for_token(token)
        self.assertEqual((bridge["ws"], bridge["bridgeId"]), (self.WS, approved["bridge"]["bridgeId"]))
        self.fails(lambda: self.store.bridge_for_token(new_token()[0]), 401, "bridge_unknown")
        self.fails(lambda: self.store.bridge_for_token("x" * 42), 401, "bridge_unknown")
        self.assertEqual(self.store.bridges(self.WS)["bridges"][0]["bridgeId"], approved["bridge"]["bridgeId"])
        text = self.dump_text()
        self.assertIn(token_hash, text)
        self.assertNotIn(token, text, "the token never reaches storage")
        # Declined.
        token2, hash2 = new_token()
        code2 = self.store.pair_start({"name": "aster-machine", "runtime": "standin", "version": "1.0.0", "tokenHash": hash2})["code"]
        self.store.pair_claim(self.OTHER, {"code": code2})
        self.assertEqual(self.store.pair_approve(self.OTHER, {"code": code2, "approve": False}), example("pair_approve", 1)["reply"])
        self.assertEqual(self.store.pair_poll(token2, {"code": code2}), example("pair_poll", 2)["reply"])
        self.fails(lambda: self.store.pair_approve(self.OTHER, {"code": code2, "approve": True}), 404, "pairing_not_found")
        self.fails(lambda: self.store.bridge_for_token(token2), 401, "bridge_unknown")
        self.assertNotIn(token2, self.dump_text())

    def test_pairing_words_from_token_hash(self):
        fixture_hash = example("pair_start")["body"]["tokenHash"]
        self.assertEqual(words_for(fixture_hash), "maple river candle north")
        words = pairing._WORDS
        self.assertEqual((len(words), len(set(words))), (256, 256))
        self.assertTrue(all(word.isalpha() and word.islower() and len(word) <= 8 for word in words))
        other = words_for(new_token()[1])
        self.assertEqual(len(other.split(" ")), 4)
        self.assertTrue(all(word in words for word in other.split(" ")))
        self.assertNotEqual(words_for("0" * 64), words_for("1" * 64))
        self.assertEqual(words_for(fixture_hash), words_for(fixture_hash))
        started = self.store.pair_start(example("pair_start")["body"])
        self.assertEqual(started["words"], "maple river candle north")
        self.assertEqual(self.store.pair_claim(self.WS, {"code": started["code"]})["words"], "maple river candle north")

    def test_pairing_expires_10_min(self):
        token, token_hash = new_token()
        code = self.store.pair_start({"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0", "tokenHash": token_hash})["code"]
        self.tick(HandsLimits.PAIRING_EXPIRES - 1)
        self.assertEqual(self.store.pair_claim(self.WS, {"code": code})["expiresIn"], 1)
        self.tick(1)
        self.fails(lambda: self.store.pair_claim(self.WS, {"code": code}), 410, "pairing_expired")
        self.fails(lambda: self.store.pair_approve(self.WS, {"code": code, "approve": True}), 410, "pairing_expired")
        self.assertEqual(self.store.pair_poll(token, {"code": code}), example("pair_poll", 3)["reply"])
        self.tick(HandsLimits.PAIRING_AFTER_EXPIRY)
        self.store.pair_start({"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0", "tokenHash": new_token()[1]})
        self.assertNotIn(code, self.stored_global()["pairings"], "deleted 10 minutes after it expired")
        self.fails(lambda: self.store.pair_poll(token, {"code": code}), 404, "pairing_not_found")

    def test_code_collision_retries(self):
        """WIRE section 5: a new code that collides with a live one is drawn again, up to 5 times: 1 draw and 5
        retries, then 429 pair_rate_limited. An expired code may be drawn again."""
        drawn = []

        def drawing(*codes):
            pending = iter(codes)

            def draw():
                drawn.append(next(pending))
                return drawn[-1]
            return draw

        def start():
            return self.store.pair_start({"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0",
                                          "tokenHash": new_token()[1]})
        self.store._draw_code = drawing("111111", "111111", "222222")
        self.assertEqual(start()["code"], "111111")
        self.assertEqual(start()["code"], "222222")
        drawn.clear()
        self.store._draw_code = drawing(*["111111", "222222"] * 2, "111111", "333333", "444444")
        self.assertEqual(start()["code"], "333333", "the 5th retry still counts")
        self.assertEqual(len(drawn), 6)
        drawn.clear()
        self.store._draw_code = drawing(*["111111", "222222", "333333"] * 2, "555555")
        self.fails(start, 429, "pair_rate_limited")
        self.assertEqual(len(drawn), 6, "1 draw and 5 retries, then 429")
        self.tick(HandsLimits.PAIRING_EXPIRES)
        self.store._draw_code = drawing("111111")
        self.assertEqual(start()["code"], "111111", "an expired code is drawn again")

    def test_approve_replaces_previous_bridge(self):
        old_token, old = self.pair(name="mac-standin", runtime="standin")
        self.beat(old, runtime="standin")
        running = self.running(old, kind="errand")
        queued = self.job(kind="errand")
        token, token_hash = new_token()
        code = self.store.pair_start({"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0", "tokenHash": token_hash})["code"]
        self.assertEqual(self.store.pair_claim(self.WS, {"code": code})["replaces"], "mac-standin")
        approved = self.store.pair_approve(self.WS, {"code": code, "approve": True})
        replaced = {"code": "machine_replaced", "text": "Your machine was replaced, so this job stopped."}
        self.assertEqual([self.view(job)["error"] for job in (running, queued)], [replaced] * 2)
        failures = [event for event in self.ups() if event["type"] == "failed"]
        self.assertEqual([(event["jobId"], event["body"], event["bridgeAt"]) for event in failures],
                         [(running, replaced, None), (queued, replaced, None)])
        self.fails(lambda: self.store.bridge_for_token(old_token), 401, "bridge_revoked")
        self.fails(lambda: self.beat(old), 401, "bridge_revoked")
        self.fails(lambda: self.post(old, (running, "log", LOG)), 401, "bridge_revoked")
        self.fails(lambda: self.store.down_events(old, 0), 401, "bridge_revoked")
        status = self.store.status(self.WS)
        self.assertEqual((status["machine"]["state"], status["machine"]["bridgeId"], status["machine"]["name"]),
                         ("offline", approved["bridge"]["bridgeId"], "aster-machine"))
        self.assertEqual(status["open"], 0)
        bridge = self.store.bridge_for_token(token)
        self.assertEqual(self.beat(bridge)["ok"], True)
        self.assertEqual(self.store.status(self.WS)["machine"]["state"], "online")
        # Revoking the bridge from the phone fails its open jobs as removed.
        job_id = self.running(bridge, kind="errand")
        self.assertEqual(self.store.revoke_bridge(self.WS, {"bridgeId": bridge["bridgeId"]}), {"ok": True})
        self.assertEqual(self.view(job_id)["error"],
                         {"code": "machine_removed", "text": "Your machine was removed, so this job stopped."})
        self.fails(lambda: self.store.bridge_for_token(token), 401, "bridge_revoked")
        self.assertEqual(self.store.bridges(self.WS), {"bridges": []})
        self.assertEqual(self.store.revoke_bridge(self.WS, {"bridgeId": bridge["bridgeId"]}), {"ok": True}, "idempotent")

    def test_a_new_bridge_starts_at_its_pairing(self):
        """WIRE sections 5 and 13: the approve keeps the workspace's downSeq on the new bridge (fromSeq), the approved
        pair poll returns it, and the inbox treats an after below it as fromSeq. A new machine that polls from 0 never
        replays the replaced machine's retained down events (an old job's request, an old stop_all that would abort every
        run on it); a job the phone creates between the approve and that first poll is delivered; and such a poll
        acknowledges no more than fromSeq, so an approval on its page is still voided by stop everything (B6)."""
        _, old = self.pair(name="mac-standin", runtime="standin")
        self.beat(old, runtime="standin")
        self.job(kind="errand", request="An errand from the stand-in's time, before the new pairing.")   # down 1
        self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})                            # down 2
        self.store.resume(self.WS, {"clientId": cid()})                                                 # down 3
        self.job(kind="errand")                                                                          # down 4
        token, token_hash = new_token()
        code = self.store.pair_start({"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0",
                                      "tokenHash": token_hash})["code"]
        self.store.pair_claim(self.WS, {"code": code})
        approved = self.store.pair_approve(self.WS, {"code": code, "approve": True})
        # Right after the approve, before the machine's first poll (it shows offline), the phone asks for an errand.
        errand = self.job(kind="errand", request="Fill in the gym's trial sign-up form for Saturday morning.")   # down 5
        polled = self.store.pair_poll(token, {"code": code})
        self.assertEqual(polled, {"status": "approved", "bridgeId": approved["bridge"]["bridgeId"], "fromSeq": 4})
        new = self.store.bridge_for_token(token)
        for after in (0, 2, polled["fromSeq"]):
            page = self.store.down_events(new, after)
            self.assertEqual([(event["seq"], event["jobId"], event["type"]) for event in page["events"]],
                             [(5, errand, "job")], "after=%d: only the errand, nothing from before the pairing" % after)
            self.assertEqual((page["next"], page["halted"]), (5, False))
            self.assertEqual(self.stored(self.WS)["head"]["downAck"], 4, "an after below fromSeq acknowledges fromSeq")
        self.assertEqual(page["events"][0]["body"]["heard"], ["find me the cheapest direct flight to Warsaw on the 2nd"])
        self.beat(new)
        self.post(new, (errand, "started", STARTED))
        sent = self.confirm()
        self.post(new, (errand, "confirm", sent))
        self.approve(errand, sent["ref"])
        self.assertEqual([event["type"] for event in self.store.down_events(new, 0)["events"]], ["job", "approve"])
        self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})                            # down 7
        self.assertEqual([event["body"] for event in self.downs(new) if event["type"] == "approve"],
                         [{"ref": sent["ref"], "decision": "deny", "voided": "stop_all"}],
                         "a poll from 0 acknowledged fromSeq, not the approval on its page")
        # A machine paired with nothing newer gets an empty page from 0, its cursor moved on to its fromSeq, and the
        # stop everything it never saw as an event comes as halted.
        _, newest = self.pair(name="aster-machine")
        page = self.store.down_events(newest, 0)
        self.assertEqual((page["events"], page["next"], page["halted"]), ([], 7, True))

    # -- the shared fixture -----------------------------------------------------------------------------------------

    def test_fixture_shapes_round_trip(self):
        """Every body in IOS_FIXTURES/hands-wire-v1.json passes the validators unchanged, and replaying the fixture's
        synthetic day through the store gives back the fixture's streams and replies, exactly as the phone expects."""
        for name, validator in (("create", validate_create), ("decide", validate_decide), ("steer", validate_steer),
                                ("heartbeat", validate_heartbeat), ("pair_start", validate_pair_start)):
            for item in ROUTES[name]["examples"]:
                with self.subTest(route=name):
                    self.assertEqual(validator(deepcopy(item["body"])), item["body"])
        for item in ROUTES["bridge_events"]["examples"]:
            self.assertEqual(validate_up_batch(deepcopy(item["body"])), item["body"]["events"])
        posted = [{"id": cid(), "jobId": event["jobId"], "type": event["type"],
                   "bridgeAt": event["bridgeAt"] or event["at"], "body": event["body"]} for event in FX["up"]]
        for start in range(0, len(posted), HandsLimits.BRIDGE_EVENTS):
            chunk = posted[start:start + HandsLimits.BRIDGE_EVENTS]
            self.assertEqual(validate_up_batch({"events": deepcopy(chunk)}), chunk)
        self.fails(lambda: validate_up_batch({"events": [dict(posted[0], type=FX["unknown"]["up"]["type"],
                                                               body=FX["unknown"]["up"]["body"])]}), 400, "invalid_request")
        self.replay_fixture_day()

    def replay_fixture_day(self):
        jobs = {}  # fixture job id -> this store's job id

        def mapped(value):
            text = json.dumps(value, ensure_ascii=False)
            for fixture_id, real in jobs.items():
                text = text.replace(fixture_id, real)
            return json.loads(text)

        def unmapped(value):
            text = json.dumps(value, ensure_ascii=False)
            for fixture_id, real in jobs.items():
                text = text.replace(real, fixture_id)
            return json.loads(text)

        def create(seq, body=None, expect=None):
            event = DOWN[seq]
            self.at(event["at"])
            if body is None:
                body = {"clientJobId": cid(), **{key: event["body"][key] for key in
                                                ("kind", "label", "understood", "request", "heard", "context", "offRecord")}}
            status, reply = self.store.create_job(self.WS, body)
            jobs[event["jobId"]] = reply["job"]["jobId"]
            self.assertEqual(reply["job"]["no"], event["body"]["no"])
            if expect is not None:
                self.assertEqual((status, unmapped(reply)), (expect["status"], expect["reply"]))
            return status

        def up(*seqs, reply=None):
            events = [UP[seq] for seq in seqs]
            self.at(events[-1]["at"])
            answer = self.store.post_up(bridge, {"events": [mapped({"id": cid(), "jobId": event["jobId"], "type": event["type"],
                                                                    "bridgeAt": event["bridgeAt"], "body": event["body"]})
                                                            for event in events]})
            self.assertEqual(answer["accepted"], len(seqs), seqs)
            if reply is not None:
                self.assertEqual(unmapped(answer), reply)

        def decide(seq, source="phone", body=None):
            event = DOWN[seq]
            self.at(event["at"])
            if body is None:
                if event["type"] == "answer":
                    body = {"jobId": event["jobId"], "ref": event["body"]["ref"], "kind": "question",
                            "choice": event["body"]["choice"], "text": event["body"]["text"], "source": source, "clientId": cid()}
                else:
                    body = {"jobId": event["jobId"], "ref": event["body"]["ref"], "kind": "confirm",
                            "decision": "deny" if event["body"]["decision"] == "deny" and not event["body"]["voided"] else "approve",
                            "source": source, "shownMs": 3000, "clientId": cid()}
            self.assertEqual(self.store.decide(self.WS, mapped(body)), {"ok": True})

        # Pairing: a desk stand-in first, then the VM, which replaces it.
        self.at("2026-10-24T07:50:00.000Z")
        self.pair(name="mac-standin", runtime="standin")
        self.at("2026-10-24T07:54:00.000Z")
        self.store._draw_code = lambda: "482913"
        self.assertEqual(self.store.pair_start(example("pair_start")["body"]), example("pair_start")["reply"])
        self.at("2026-10-24T07:55:28.000Z")
        self.assertEqual(self.store.pair_claim(self.WS, example("pair_claim")["body"]), example("pair_claim")["reply"])
        self.at("2026-10-24T07:55:40.000Z")
        self.store._new_bridge_id = lambda: "b_6a1c9e3f0d27"
        self.assertEqual(self.store.pair_approve(self.WS, example("pair_approve")["body"]), example("pair_approve")["reply"])
        bridge = self.store.bridge_for_token_hash(example("pair_start")["body"]["tokenHash"])
        self.assertEqual(self.store.status(self.OTHER), example("status", 1)["reply"])

        # Job 1: flights, with a four-option question.
        self.at("2026-10-24T08:12:00.100Z")
        self.store.heartbeat(bridge, example("heartbeat")["body"])
        create(1, example("create", 0)["body"], example("create", 0))
        self.at("2026-10-24T08:12:05.500Z")
        self.assertEqual(unmapped(self.store.down_events(bridge, 0)), example("inbox", 0)["reply"])
        self.assertEqual(self.store.bridges(self.WS), example("bridges")["reply"])
        up(1)
        self.at("2026-10-24T08:12:07.000Z")
        status, reply = self.store.create_job(self.WS, example("create", 1)["body"])
        self.assertEqual((status, unmapped(reply)), (200, example("create", 1)["reply"]))
        up(2)
        self.at("2026-10-24T08:12:10.000Z")
        self.assertEqual(self.store.status(self.WS), example("status", 0)["reply"])
        up(3)
        self.at("2026-10-24T08:12:15.000Z")
        self.assertEqual(unmapped(self.store.list_jobs(self.WS, open_only=True)), example("jobs", 0)["reply"])
        self.at("2026-10-24T08:12:20.050Z")
        self.assertEqual(self.store.heartbeat(bridge, example("heartbeat")["body"]), example("heartbeat")["reply"])
        decide(2, body=example("decide", 0)["body"])
        for seq in (4, 5, 6, 7, 8):
            up(seq)
        self.at("2026-10-24T08:12:39.000Z")
        page = unmapped(self.store.up_events(self.WS, 3))
        expected = example("events", 0)["reply"]
        page.pop("machine"), expected.pop("machine")
        self.assertEqual(page, expected)

        # Job 2: an email, approved on the lens. Job 3: a public post nobody approved (the bridge failed closed).
        create(3)
        up(9)
        up(10)
        up(11)
        decide(4, body=example("decide", 2)["body"])
        up(12)
        up(13)
        create(5)
        for seq in (14, 15, 16, 17):
            up(seq)

        # Job 4: a delete he declined, then cancelled; a late log for it is dropped.
        create(6)
        up(18)
        up(19)
        decide(7)
        up(20)
        self.at(DOWN[8]["at"])
        self.assertEqual(self.store.cancel(self.WS, mapped(example("cancel")["body"])), example("cancel")["reply"])
        up(21)
        self.at("2026-10-24T09:05:41.900Z")
        reply = self.store.post_up(bridge, mapped(example("bridge_events", 1)["body"]))
        self.assertEqual(unmapped(reply), example("bridge_events", 1)["reply"])

        # Job 5: a one-option question, a rejected answer, then his own words.
        self.at("2026-10-24T09:59:55.000Z")
        self.store.heartbeat(bridge, example("heartbeat")["body"])
        create(9)
        up(22)
        up(23)
        decide(10)
        up(24)
        decide(11, body=example("decide", 1)["body"])
        for seq in (25, 26, 27):
            up(seq)

        # Job 6: a free-text question, keep looking, a plugin approval, then stop everything voids it.
        self.at("2026-10-24T11:29:55.000Z")
        self.store.heartbeat(bridge, example("heartbeat")["body"])
        create(12)
        up(28)
        up(29)
        decide(13, source="voice")
        for seq in (30, 31, 32):
            up(seq)
        self.at(DOWN[14]["at"])
        self.assertEqual(self.store.steer(self.WS, mapped(example("steer")["body"])), example("steer")["reply"])
        self.at("2026-10-24T11:30:36.000Z")
        self.store.down_events(bridge, 14)
        up(33)
        decide(15, source="lens")
        self.at(DOWN[16]["at"])
        self.assertEqual(self.store.stop_all(self.WS, example("stop_all")["body"]), example("stop_all")["reply"])
        self.at("2026-10-24T11:30:51.000Z")
        self.assertEqual(unmapped(self.store.down_events(bridge, 14)), example("inbox", 1)["reply"])
        self.at("2026-10-24T11:30:52.100Z")
        reply = self.store.post_up(bridge, mapped(example("bridge_events", 0)["body"]))
        self.assertEqual(unmapped(reply), example("bridge_events", 0)["reply"])
        self.at(DOWN[17]["at"])
        self.assertEqual(self.store.resume(self.WS, example("resume")["body"]), example("resume")["reply"])
        up(37)

        # Job 7: Skyscanner blocks the machine. Job 8: an errand while the machine is offline, failed after 6 hours.
        self.at("2026-10-24T12:09:55.000Z")
        self.store.heartbeat(bridge, example("heartbeat")["body"])
        create(18)
        for seq in (38, 39, 40, 41):
            up(seq)
        self.at("2026-10-24T12:29:50.000Z")
        self.store.heartbeat(bridge, example("heartbeat")["body"])
        create(19, example("create", 2)["body"], example("create", 2))
        self.at(UP[42]["at"])
        self.assertEqual(self.store.status(self.WS), example("status", 2)["reply"])
        self.at("2026-10-24T19:00:01.000Z")
        self.assertEqual(unmapped(self.store.list_jobs(self.WS, open_only=False)), example("jobs", 1)["reply"])
        self.assertEqual(self.store.up_events(self.WS, 120), example("events", 2)["reply"])

        # Both streams, whole: the up stream as the phone reads it, the down stream as the bridge first fetched it
        # (the server empties a job's heard once it starts or closes).
        self.assertEqual(unmapped(self.ups()), FX["up"])
        downs = unmapped(self.store.down_events(bridge, 0)["events"])
        for event in downs:
            if event["type"] == "job":
                self.assertEqual(event["body"]["heard"], [])
                event["body"]["heard"] = DOWN[event["seq"]]["body"]["heard"]
        self.assertEqual(downs, FX["down"])
        self.assertEqual(self.store.revoke_bridge(self.WS, example("revoke")["body"]), example("revoke")["reply"])


class LocalHandsRulesTests(HandsRules, unittest.TestCase):
    def setUp(self):
        self.backend = LocalHandsBackend()
        self.begin()

    def tearDown(self):
        self.assertLessEqual(self.max_writes(), HandsLimits.WRITES_PER_TRANSACTION, "at most 25 writes in one transaction")

    def new_store(self, **kwargs):
        return HandsStore(self.backend, **kwargs)

    def max_writes(self):
        return self.backend.max_writes

    def stored(self, ws):
        space = self.backend.dump()["spaces"].get(ws) or {"head": None, "jobs": {}, "up": {}, "down": {}}
        return space

    def stored_global(self):
        dump = self.backend.dump()
        return {"bridges": dump["bridges"], "pairings": dump["pairings"]}

    def test_reads_come_before_writes_in_every_transaction(self):
        # Firestore refuses a read after a write inside a transaction; the local backend refuses it too.
        def callback(tx):
            tx.set_head(self.WS, {"upSeq": 0})
            tx.head(self.WS)
        with self.assertRaises(AssertionError):
            self.backend.transact(callback)
        self.assertIsNone(self.stored(self.WS)["head"], "a failed transaction writes nothing")

    def test_open_id_without_a_job_document_is_dropped(self):
        """Transactional writes never leave an open id without its job document. If one ever did, the work
        transaction drops the id once, up front, so stop everything, a replacement and a revoke never fail on it."""
        for move in ("stop_all", "pair_approve", "revoke"):
            with self.subTest(move=move):
                ws = hashlib.sha256(move.encode()).hexdigest()
                bridge = self.ready(ws)
                lost, kept = self.job(ws=ws, kind="errand"), self.job(ws=ws, kind="errand")
                self.backend.delete(ws, jobs=[lost])
                if move == "stop_all":
                    self.assertEqual(self.store.stop_all(ws, {"clientId": cid(), "source": "phone"}),
                                     {"ok": True, "jobs": 1, "halted": True})
                elif move == "pair_approve":
                    self.pair(ws)
                else:
                    self.assertEqual(self.store.revoke_bridge(ws, {"bridgeId": bridge["bridgeId"]}), {"ok": True})
                self.assertEqual(self.store.status(ws)["open"], 0)
                self.assertEqual(self.state(kept, ws), "stopped" if move == "stop_all" else "failed")


# -- Firestore (step P11): every rule again on FirestoreHandsBackend, over test_memory_store's MemFirestore -----------

def firestore_refuses(value, in_array=False):
    """Why real Firestore would refuse this stored value or give it back changed, or None. MemFirestore keeps any
    Python value, so this checks what the fake cannot: no array directly inside an array, map keys that are non-empty,
    unreserved strings, 64-bit integers, valid UTF-8, and no tuple (Firestore gives a list back)."""
    if value is None or isinstance(value, (bool, float, bytes)):
        return None
    if isinstance(value, str):
        try:
            value.encode("utf-8")
        except UnicodeEncodeError:
            return "a string that is not valid UTF-8"
        return None
    if isinstance(value, int):
        return None if -2 ** 63 <= value < 2 ** 63 else "an integer beyond 64 bits"
    if isinstance(value, list):
        if in_array:
            return "an array inside an array"
        return next(filter(None, (firestore_refuses(item, in_array=True) for item in value)), None)
    if isinstance(value, dict):
        for key, item in value.items():
            if not isinstance(key, str) or not key or re.fullmatch(r"__.*__", key):
                return "the map key %r" % (key,)
            reason = firestore_refuses(item)
            if reason:
                return reason
        return None
    return "a %s, which Firestore does not keep as it is" % type(value).__name__


class _CountingTx(_Tx):
    """MemFirestore's transaction, also recording every document an attempt sets or deletes."""

    def __init__(self, db):
        super().__init__(db)
        self.wrote = []

    def set(self, reference, value):
        self.wrote.append(reference.key)
        self.db.inspect(reference.key, value)
        super().set(reference, value)

    def delete(self, reference):
        self.wrote.append(reference.key)
        super().delete(reference)


class _CountingBatch(_Batch):
    def commit(self):
        super().commit()
        self.db.batches.append(len(self.ops))


class _CountingDoc(_Doc):
    def collection(self, name):
        return _CountingCol(self._db, self.key + "/" + name)

    def get(self, transaction=None):
        if transaction is None and getattr(self._db.local, "in_transaction", False):
            self._db.bypassed.append(self.key)   # a read inside a transaction that does not go through it
        return super().get(transaction)


class _CountingCol(_Col):
    def document(self, name):
        return _CountingDoc(self._db, self._path + "/" + name)


class CountingFirestore(MemFirestore):
    """A counting wrapper around MemFirestore's transactions (test_memory_store.py is imported, not edited).
    MemFirestore counts one write per transaction; this keeps the paths each committed transaction wrote, so the
    25-write bound and "one transaction per change" can be checked, and the size of every committed batch. It also
    records what the fake cannot show: each stored value that real Firestore would refuse or give back changed, and
    each document read inside a transaction that bypassed it (which on Firestore loses the transaction's isolation
    from other instances, a race this fake serialises away)."""

    def __init__(self):
        super().__init__()
        self.committed = []   # per committed transaction: the paths it set or deleted
        self.batches = []     # per committed batch: its number of writes
        self.refused = []     # (path, reason)
        self.bypassed = []    # paths read inside a transaction without it
        self.local = threading.local()

    def collection(self, name):
        return _CountingCol(self, name)

    def transaction(self):
        return _CountingTx(self)

    def batch(self):
        return _CountingBatch(self)

    def transactional(self, callback):
        execute = super().transactional(callback)

        def counted(transaction):
            transaction.wrote = []
            self.local.in_transaction = True
            try:
                result = execute(transaction)
            finally:
                self.local.in_transaction = False
            self.committed.append(list(transaction.wrote))
            return result
        return counted

    def inspect(self, path, value):
        reason = firestore_refuses(value)
        if reason:
            self.refused.append((path, reason))


class FirestoreHandsRulesTests(HandsRules, unittest.TestCase):
    """The whole HandsRules mixin on FirestoreHandsBackend over MemFirestore, plus what only the cloud backend has: its
    layout on the relay's namespace, 503 connection_unavailable without metadata, one transaction per change within 25
    writes, reads before writes, deletes in batches Firestore accepts, and transactions that Firestore runs again."""
    NAMESPACE = "aster-runtime-hands"
    FIRESTORE_BATCH_MAX = 500   # Firestore's most writes in one commit

    def setUp(self):
        self.db = CountingFirestore()
        self.begin()

    def tearDown(self):
        self.assertLessEqual(self.max_writes(), HandsLimits.WRITES_PER_TRANSACTION, "at most 25 writes in one transaction")
        self.assertTrue(all(0 < size <= self.FIRESTORE_BATCH_MAX for size in self.db.batches), self.db.batches)
        self.assertEqual(self.db.refused, [], "every stored value is one Firestore keeps as it is")
        self.assertEqual(self.db.bypassed, [], "every read inside a transaction goes through it")

    def cloud(self, runner=None):
        return FirestoreHandsBackend(self.db, self.NAMESPACE, runner or self.db.transactional)

    def new_store(self, **kwargs):
        return HandsStore(self.cloud(), **kwargs)   # each store its own backend on the one database, like instances

    def max_writes(self):
        return max(map(len, self.db.committed), default=0)

    def stored(self, ws):
        root = "%s/%s" % (self.NAMESPACE, ws)
        space = {"head": deepcopy(self.db.data.get(root)), "jobs": {}, "up": {}, "down": {}}
        for path, doc in self.db.data.items():
            parts = path[len(root) + 1:].split("/") if path.startswith(root + "/") else []
            if len(parts) == 2 and parts[0] in ("jobs", "up", "down"):
                space[parts[0]][parts[1] if parts[0] == "jobs" else int(parts[1])] = deepcopy(doc)
        return space

    def stored_global(self):
        tables = {self.NAMESPACE + "-bridges": "bridges", self.NAMESPACE + "-pairing": "pairings"}
        found = {"bridges": {}, "pairings": {}}
        for path, doc in self.db.data.items():
            collection, _, name = path.partition("/")
            if collection in tables and "/" not in name:
                found[tables[collection]][name] = deepcopy(doc)
        return found

    def test_layout_on_the_relay_namespace(self):
        """WIRE section 13: the head at <ns>-hands/{ws} with the jobs by id and the up/down events named by zero-padded
        seq under it, bridges by token hash and pairing codes in collections of their own; on the hosted relay's client
        and namespace, never inside pairing-v1. The relay makes this backend, and only while the lane is on."""
        relay = FirestorePairingRelay(client=self.db, transaction_runner=self.db.transactional, clock=lambda: self.now[0])
        self.assertIsNone(make_hands_store(relay, {}))
        self.assertIsNone(make_hands_store(relay, {"ASTER_HANDS_LANE": "true"}))
        self.store = make_hands_store(relay, {"ASTER_HANDS_LANE": "on"})
        self.assertIsInstance(self.store.backend, FirestoreHandsBackend)
        relay_doc = deepcopy(self.db.data["aster-runtime/pairing-v1"])
        token, bridge = self.pair()
        self.beat(bridge)
        job_id = self.running(bridge, kind="errand")
        self.post(bridge, (job_id, "progress", {"step": "Reading", "found": [], "slot": "running"}))
        code = self.store.pair_start({"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0",
                                      "tokenHash": new_token()[1]})["code"]
        token_hash = hashlib.sha256(token.encode("ascii")).hexdigest()
        root = "aster-runtime-hands/" + self.WS
        self.assertEqual(set(self.db.data), {"aster-runtime/pairing-v1", root, root + "/jobs/" + job_id,
                                             root + "/up/0000000001", root + "/up/0000000002", root + "/down/0000000001",
                                             "aster-runtime-hands-bridges/" + token_hash,
                                             "aster-runtime-hands-pairing/" + code})
        for path, doc in self.db.data.items():
            if "/up/" in path or "/down/" in path:
                self.assertEqual(path.rsplit("/", 1)[1], "%010d" % doc["seq"])
        self.assertEqual([event["type"] for event in self.ups()], ["started", "progress"])
        self.assertEqual(self.db.data["aster-runtime-hands-bridges/" + token_hash]["ws"], self.WS)
        self.assertEqual(self.db.data["aster-runtime/pairing-v1"], relay_doc, "the relay document is untouched")

    def test_cloud_errors_hide_metadata(self):
        """Every cloud error becomes 503 connection_unavailable with the lane's own message: no project, no request
        metadata and no chained cause, from the store and through HandsRoutes, for a failing transaction, document
        read, query or batch delete, also in the middle of a long-poll (which still frees its slot). Once the cloud is
        back, the lane goes on, and a sweep whose deletes failed runs again 10 minutes later."""
        token, bridge = self.pair()
        self.beat(bridge)
        job_id = self.running(bridge, kind="errand")
        self.post(bridge, (job_id, "result", RESULT))
        message = pairing._HANDS_MESSAGES["connection_unavailable"]
        unavailable = (503, {"error": {"code": "connection_unavailable", "message": message}})
        failing = {
            "transaction": (lambda: self.create(kind="errand"),
                            lambda: self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"})),
            "get": (lambda: self.store.status(self.WS), lambda: self.store.bridge_for_token(token)),
            "stream": (lambda: self.store.up_events(self.WS, 0), lambda: self.store.list_jobs(self.WS, open_only=False)),
        }
        before = deepcopy(self.db.data)
        for operation, calls in failing.items():
            self.db.fail = {operation}
            for call in calls:
                error = self.fails(call, 503, "connection_unavailable")
                self.assertEqual(error.message, message)
                self.assertIsNone(error.__cause__)
                self.assertTrue(error.__suppress_context__, "the cloud error is not chained")
                self.assertEqual(error.cause, "RuntimeError", "only the class name of the cloud error is kept")
        routes = HandsRoutes(self.store)
        body = dict(example("create", 0)["body"], kind="errand")
        start = {"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0", "tokenHash": new_token()[1]}
        for operation, call in (("get", lambda: routes.device("GET", "/api/device/hands/status", self.WS)),
                                ("get", lambda: routes.bridge("POST", "/api/bridge/heartbeat", token, deepcopy(HEARTBEAT))),
                                ("transaction", lambda: routes.device("POST", "/api/device/hands/jobs", self.WS, deepcopy(body))),
                                ("stream", lambda: routes.device("GET", "/api/device/hands/events", self.WS,
                                                                 query="after=0&wait=0", info={})),
                                # pair start's first read is pairings_before, the expired-codes query
                                ("stream", lambda: routes.bridge("POST", "/api/bridge/pair/start", None, deepcopy(start)))):
            self.db.fail = {operation}
            self.assertEqual(call(), unavailable, operation)
        self.db.fail = set()
        self.assertEqual(self.db.data, before, "nothing was written by a failed call")
        # A store bug inside a transaction is a 503 too. Its error keeps only the class name (never the message), so the
        # server's log line tells it apart from an outage (here RuntimeError; on Cloud Run a google.api_core error).
        def bug(tx):
            tx.head(self.WS)
            return {}["no such key"]
        error = self.fails(lambda: self.cloud().transact(bug), 503, "connection_unavailable")
        self.assertEqual((error.cause, error.message, error.__cause__), ("KeyError", message, None))
        self.assertIsNone(HandsError(409, "already_resolved").cause, "a lane refusal has no cause")
        self.assertEqual(self.db.data, before)
        # A batch delete: the sweep 24 h after the job closed.
        self.tick(DAY + HandsLimits.SWEEP_EVERY)
        self.db.fail = {"commit"}
        self.fails(lambda: self.store.status(self.WS), 503, "connection_unavailable")
        # A long-poll whose head re-read fails still frees its wait slot.
        self.db.fail = set()
        slots = threading.BoundedSemaphore(1)

        def wait(condition, timeout):
            self.db.fail = {"get"}
            self.mono[0] += timeout
            return False
        poller = self.make_store(wait=wait, slots=slots)
        after = poller.status(self.WS)["upSeq"]
        self.fails(lambda: poller.wait_up(self.WS, after, 20, caller="phone-1"), 503, "connection_unavailable")
        self.assertTrue(slots.acquire(blocking=False), "the failed poll freed its slot")
        # The cloud is back.
        self.db.fail = set()
        self.assertEqual(self.store.status(self.WS)["open"], 0)
        self.assertIn(job_id, self.stored(self.WS)["jobs"], "the failed sweep deleted nothing")
        self.tick(HandsLimits.SWEEP_EVERY)
        self.store.status(self.WS)
        self.assertNotIn(job_id, self.stored(self.WS)["jobs"], "the next sweep deletes it")

    def test_one_transaction_per_mutation_and_25_write_bound(self):
        """Each lane change is one Firestore transaction, nothing is written outside it, each document is written once,
        and no transaction writes more than 25 documents. MemFirestore counts one write per transaction, so
        CountingFirestore records the paths every committed transaction set or deleted. A bridge batch is the one
        exception, by design: 10 events per transaction, so 20 events are two."""
        token, bridge = self.pair()
        self.beat(bridge)   # the first touch after pairing sweeps once; with the clock standing still nothing else is due
        root = "%s/%s" % (self.NAMESPACE, self.WS)

        def once(label, call, transactions=1):
            before, start = deepcopy(self.db.data), len(self.db.committed)
            result = call()
            runs = self.db.committed[start:]
            self.assertEqual(len(runs), transactions, label)
            changed = {path for path in set(before) | set(self.db.data) if before.get(path) != self.db.data.get(path)}
            self.assertLessEqual(changed, {path for run in runs for path in run}, label + ": a write outside the transaction")
            for run in runs:
                self.assertLessEqual(len(run), HandsLimits.WRITES_PER_TRANSACTION, label)
                self.assertEqual(len(run), len(set(run)), label + ": one write per document")
            return result, runs

        body = example("create", 0)["body"]
        (status, created), runs = once("create", lambda: self.store.create_job(self.WS, deepcopy(body)))
        job_id = created["job"]["jobId"]
        self.assertEqual(status, 201)
        self.assertEqual(sorted(runs[0]), sorted([root, root + "/jobs/" + job_id, root + "/down/0000000001"]),
                         "a new job writes its document, its down event and the head")
        (status, _), runs = once("create retried", lambda: self.store.create_job(self.WS, deepcopy(body)))
        self.assertEqual((status, runs), (200, [[]]), "a retry writes nothing")
        once("started", lambda: self.post(bridge, (job_id, "started", STARTED)))
        asked = self.question()
        once("question", lambda: self.post(bridge, (job_id, "question", asked)))
        once("answer", lambda: self.answer(job_id, asked["ref"], choice=1))
        once("inbox", lambda: self.store.down_events(bridge, 0))
        once("resolved", lambda: self.post(bridge, (job_id, "resolved", {"ref": asked["ref"], "outcome": "answered",
                                                                          "by": "aster"})))
        sent = self.confirm()
        once("confirm", lambda: self.post(bridge, (job_id, "confirm", sent)))
        once("approve", lambda: self.approve(job_id, sent["ref"]))
        once("steer", lambda: self.store.steer(self.WS, {"jobId": job_id, "text": "keep looking", "extend": True,
                                                         "clientId": cid()}))
        once("heartbeat", lambda: self.beat(bridge))
        once("20 events", lambda: self.post(bridge, *[(job_id, "log", LOG)] * HandsLimits.BRIDGE_EVENTS), transactions=2)
        once("cancel", lambda: self.store.cancel(self.WS, {"jobId": job_id, "clientId": cid()}))
        for _ in range(HandsLimits.MAX_OPEN - 1):
            once("create", lambda: self.create(kind="errand"))
        once("stop everything", lambda: self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"}))
        once("resume", lambda: self.store.resume(self.WS, {"clientId": cid()}))
        token2, hash2 = new_token()
        started, _ = once("pair start", lambda: self.store.pair_start({"name": "aster-machine", "runtime": "openclaw",
                                                                        "version": "1.0.0", "tokenHash": hash2}))
        once("pair claim", lambda: self.store.pair_claim(self.WS, {"code": started["code"]}))
        approved, _ = once("pair approve", lambda: self.store.pair_approve(self.WS, {"code": started["code"], "approve": True}))
        once("pair poll", lambda: self.store.pair_poll(token2, {"code": started["code"]}))
        once("revoke", lambda: self.store.revoke_bridge(self.WS, {"bridgeId": approved["bridge"]["bridgeId"]}))
        self.assertEqual(self.store.status(self.WS)["machine"]["state"], "never")

    def test_reads_come_before_writes_in_every_transaction(self):
        """Firestore refuses a read after a write inside a transaction (the SDK's ReadAfterWriteError); the backend
        refuses it first, as the local one does, and the transaction writes nothing."""
        def callback(tx):
            tx.set_head(self.WS, {"upSeq": 0})
            tx.head(self.WS)
        with self.assertRaises(AssertionError):
            self.cloud().transact(callback)
        self.assertIsNone(self.stored(self.WS)["head"], "a failed transaction writes nothing")
        self.assertEqual(self.db.committed, [])

    def test_a_write_is_the_document_as_set(self):
        """As in the local backend, a transaction writes each document as it was when the store set it (Firestore
        encodes a set at once), and once: a later write to the same document replaces the earlier one."""
        def callback(tx):
            head = {"upSeq": 1, "open": ["j_0000000000000001"]}
            tx.set_head(self.WS, head)
            head["upSeq"], head["open"][0] = 2, "j_0000000000000002"
            tx.set_pairing("123456", {"code": "123456"})
            tx.delete_pairing("123456")
        self.cloud().transact(callback)
        self.assertEqual(self.stored(self.WS)["head"], {"upSeq": 1, "open": ["j_0000000000000001"]})
        self.assertEqual(self.stored_global()["pairings"], {})
        self.assertEqual(sorted(self.db.committed[-1]), sorted([self.NAMESPACE + "/" + self.WS,
                                                                self.NAMESPACE + "-pairing/123456"]))

    def test_deletes_go_in_batches_firestore_accepts(self):
        """A sweep may delete 200 jobs and 200 events of each kind at once (600 documents). The backend splits them into
        batches Firestore accepts (at most 500 writes in one commit) and commits no empty batch."""
        backend = self.cloud()
        root = "%s/%s" % (self.NAMESPACE, self.WS)
        batch = HandsLimits.SWEEP_BATCH
        jobs = ["j_%016x" % number for number in range(batch)]
        for number, job_id in enumerate(jobs):
            self.db.data["%s/jobs/%s" % (root, job_id)] = {"jobId": job_id, "closedAt": number}
        for name in ("up", "down"):
            for seq in range(1, batch + 1):
                self.db.data["%s/%s/%010d" % (root, name, seq)] = {"seq": seq, "jobId": None, "at": seq}
        backend.delete(self.WS)
        backend.delete_pairings([])
        self.assertEqual(self.db.batches, [], "nothing to delete: no commit")
        backend.delete(self.WS, jobs=jobs, up=list(range(1, batch + 1)), down=list(range(1, batch + 1)))
        self.assertEqual(self.stored(self.WS), {"head": None, "jobs": {}, "up": {}, "down": {}})
        self.assertEqual(sum(self.db.batches), 3 * batch)
        self.assertGreater(len(self.db.batches), 1)

    def test_retried_transaction_applies_once(self):
        """Firestore runs a transaction function again when an attempt aborts on contention. Each attempt reads its
        documents afresh and only the attempt that commits writes, so a retried change is applied once: no event
        twice, no job number skipped, the same replies."""
        def retrying(callback):
            execute = self.db.transactional(callback)

            def run(transaction):
                aborted = self.db.transaction()
                aborted.pending = deepcopy(self.db.data)
                callback(aborted)   # a first attempt that Firestore aborts: its writes are thrown away
                return execute(transaction)
            return run
        self.store = HandsStore(self.cloud(retrying), clock=lambda: self.now[0], monotonic=lambda: self.mono[0])
        token, bridge = self.pair()
        self.beat(bridge)
        job_id = self.running(bridge, kind="errand")
        asked = self.question()
        self.post(bridge, (job_id, "question", asked))
        self.answer(job_id, asked["ref"], choice=2)
        self.post(bridge, (job_id, "resolved", {"ref": asked["ref"], "outcome": "answered", "by": "aster"}),
                  (job_id, "result", RESULT))
        second = self.job(kind="errand")
        self.assertEqual(self.store.stop_all(self.WS, {"clientId": cid(), "source": "phone"}),
                         {"ok": True, "jobs": 1, "halted": True})
        self.assertEqual([event["type"] for event in self.ups()], ["started", "question", "resolved", "result", "cancelled"])
        self.assertEqual([event["type"] for event in self.downs(bridge)], ["job", "answer", "job", "stop_all"])
        self.assertEqual([self.view(job)["no"] for job in (job_id, second)], [1, 2])
        self.assertEqual((self.state(job_id), self.state(second)), ("done", "stopped"))
        self.assertEqual(self.store.bridge_for_token(token)["bridgeId"], bridge["bridgeId"])


class HandsPureTests(unittest.TestCase):
    def test_lane_flag_on_only_for_exact_on(self):
        self.assertTrue(hands_lane_enabled({"ASTER_HANDS_LANE": "on"}))
        for value in (None, "", "off", "1", "true", "ON", "ON ", "On", "on ", " on", "yes"):
            env = {} if value is None else {"ASTER_HANDS_LANE": value}
            self.assertFalse(hands_lane_enabled(env), repr(value))

    def test_limits_equal_the_wire_contract(self):
        self.assertEqual(HandsLimits.WIRE, FX["limits"])
        block = [json.loads(text) for text in re.findall(r"^```json\n(.*?)^```", WIRE.read_text(encoding="utf-8"), re.S | re.M)
                 if '"limits"' in text]
        self.assertEqual(block, [{"limits": HandsLimits.WIRE}])

    def test_make_hands_store(self):
        relay = pairing.PairingRelay()
        self.assertIsNone(make_hands_store(relay, {}))
        self.assertIsNone(make_hands_store(relay, {"ASTER_HANDS_LANE": "off"}))
        store = make_hands_store(relay, {"ASTER_HANDS_LANE": "on"})
        self.assertIsInstance(store, HandsStore)
        self.assertIsInstance(store.backend, LocalHandsBackend)

        class HostedRelay:
            def __init__(self):
                self.made = LocalHandsBackend()

            def make_hands_backend(self):
                return self.made
        hosted = HostedRelay()
        self.assertIs(make_hands_store(hosted, {"ASTER_HANDS_LANE": "on"}).backend, hosted.made)
        self.assertIsNone(make_hands_store(hosted, {"ASTER_HANDS_LANE": "true"}))

    def test_text_is_cut_at_a_word(self):
        cut = pairing._hands_cut
        self.assertEqual(cut("LON → WAW · Mon 2 Nov · direct", 12), "LON → WAW")
        self.assertEqual(cut("Google Flights · reading fares", 40), "Google Flights · reading fares")
        self.assertEqual(cut("Ryanair 07:10 STN, then easyJet", 18), "Ryanair 07:10 STN")
        self.assertEqual(cut("£84 Ryanair", 5), "£84")
        self.assertEqual(cut("Supercalifragilistic", 10), "", "no space inside the limit: nothing")
        self.assertEqual(cut("one two; three", 8), "one two")
        self.assertEqual(cut("one - two", 6), "one")

    def test_path_sets(self):
        self.assertEqual(HANDS_DEVICE_GETS, {"/api/device/hands/status", "/api/device/hands/jobs",
                                             "/api/device/hands/events", "/api/device/hands/bridges"})
        self.assertEqual(HANDS_DEVICE_POSTS, {"/api/device/hands/jobs", "/api/device/hands/decide",
                                              "/api/device/hands/steer", "/api/device/hands/cancel",
                                              "/api/device/hands/stop_all", "/api/device/hands/resume",
                                              "/api/device/hands/pair/claim", "/api/device/hands/pair/approve",
                                              "/api/device/hands/bridges/revoke"})
        self.assertEqual(HANDS_BRIDGE_GETS, {"/api/bridge/inbox"})
        self.assertEqual(HANDS_BRIDGE_POSTS, {"/api/bridge/events", "/api/bridge/heartbeat", "/api/bridge/pair/start",
                                              "/api/bridge/pair/poll"})
        self.assertEqual(HANDS_PAIR_POSTS, {"/api/bridge/pair/start", "/api/bridge/pair/poll"})
        fixture = {(route["method"], route["path"]) for route in FX["routes"]}
        ours = ({("GET", path) for path in HANDS_DEVICE_GETS | HANDS_BRIDGE_GETS}
                | {("POST", path) for path in HANDS_DEVICE_POSTS | HANDS_BRIDGE_POSTS})
        self.assertEqual(ours, fixture)


class HandsRoutesTests(unittest.TestCase):
    """HandsRoutes: (status, json) for every route, the error envelope with the fixture's codes, strict queries."""
    WS = "c" * 64

    def setUp(self):
        self.now = [T0]
        self.store = HandsStore(LocalHandsBackend(), clock=lambda: self.now[0], monotonic=lambda: 0.0)
        self.routes = HandsRoutes(self.store)

    def test_every_route_answers_status_and_json(self):
        token, token_hash = new_token()
        status, started = self.routes.bridge("POST", "/api/bridge/pair/start", None,
                                             {"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0", "tokenHash": token_hash})
        self.assertEqual(status, 200)
        code = started["code"]
        self.assertEqual(self.routes.device("POST", "/api/device/hands/pair/claim", self.WS, {"code": code})[0], 200)
        status, approved = self.routes.device("POST", "/api/device/hands/pair/approve", self.WS, {"code": code, "approve": True})
        self.assertEqual(status, 200)
        self.assertEqual(self.routes.bridge("POST", "/api/bridge/pair/poll", token, {"code": code}),
                         (200, {"status": "approved", "bridgeId": approved["bridge"]["bridgeId"], "fromSeq": 0}))
        self.assertEqual(self.routes.bridge("POST", "/api/bridge/heartbeat", token, deepcopy(HEARTBEAT))[0], 200)
        status, created = self.routes.device("POST", "/api/device/hands/jobs", self.WS, example("create", 0)["body"])
        self.assertEqual(status, 201)
        job_id = created["job"]["jobId"]
        self.assertEqual(self.routes.device("POST", "/api/device/hands/jobs", self.WS, example("create", 0)["body"])[0], 200)
        self.assertEqual(self.routes.device("GET", "/api/device/hands/status", self.WS)[1]["open"], 1)
        self.assertEqual(len(self.routes.device("GET", "/api/device/hands/jobs", self.WS, query="open=1")[1]["jobs"]), 1)
        self.assertEqual(len(self.routes.device("GET", "/api/device/hands/jobs", self.WS, query="open=0")[1]["jobs"]), 1)
        status, inbox = self.routes.bridge("GET", "/api/bridge/inbox", token, query="after=0&wait=0")
        self.assertEqual((status, [event["type"] for event in inbox["events"]]), (200, ["job"]))
        status, posted = self.routes.bridge("POST", "/api/bridge/events", token, {"events": [
            {"id": cid(), "jobId": job_id, "type": "started", "bridgeAt": pairing.rfc3339_ms(int(T0 * 1000)), "body": STARTED}]})
        self.assertEqual((status, posted["accepted"]), (200, 1))
        status, events = self.routes.device("GET", "/api/device/hands/events", self.WS, query="after=0&wait=0", info={})
        self.assertEqual((status, [event["type"] for event in events["events"]]), (200, ["started"]))
        self.assertEqual(self.routes.device("POST", "/api/device/hands/steer", self.WS,
                                            {"jobId": job_id, "text": "under £100", "extend": False, "clientId": cid()}),
                         (200, {"ok": True, "hardSec": 60}))
        self.assertEqual(self.routes.device("POST", "/api/device/hands/cancel", self.WS, {"jobId": job_id, "clientId": cid()}),
                         (200, {"ok": True, "state": "cancelling"}))
        self.assertEqual(self.routes.device("POST", "/api/device/hands/stop_all", self.WS, {"clientId": cid(), "source": "phone"}),
                         (200, {"ok": True, "jobs": 1, "halted": True}))
        self.assertEqual(self.routes.device("POST", "/api/device/hands/resume", self.WS, {"clientId": cid()}),
                         (200, {"ok": True, "halted": False}))
        self.assertEqual(self.routes.device("GET", "/api/device/hands/bridges", self.WS)[1]["bridges"][0]["bridgeId"],
                         approved["bridge"]["bridgeId"])
        self.assertEqual(self.routes.device("POST", "/api/device/hands/bridges/revoke", self.WS,
                                            {"bridgeId": approved["bridge"]["bridgeId"]}), (200, {"ok": True}))
        status, error = self.routes.bridge("POST", "/api/bridge/heartbeat", token, deepcopy(HEARTBEAT))
        self.assertEqual((status, error["error"]["code"]), (401, "bridge_revoked"))

    def test_errors_use_the_envelope_and_the_fixture_messages(self):
        messages = {entry["code"]: entry["reply"]["error"]["message"] for entry in FX["errors"] if entry["server"] == "lane"}
        status, reply = self.routes.device("POST", "/api/device/hands/jobs", self.WS, example("create", 0)["body"])
        self.assertEqual((status, reply), (409, {"error": {"code": "machine_not_paired", "message": messages["machine_not_paired"]}}))
        status, reply = self.routes.device("POST", "/api/device/hands/decide", self.WS, {"jobId": "x"})
        self.assertEqual((status, reply["error"]["code"]), (400, "invalid_request"))
        self.assertEqual(reply["error"]["message"], messages["invalid_request"])
        for method, path in (("GET", "/api/device/hands/nope"), ("DELETE", "/api/device/hands/status"),
                             ("POST", "/api/device/hands/status")):
            status, reply = self.routes.device(method, path, self.WS, {})
            self.assertEqual((status, reply["error"]["code"]), (404, "not_found"), path)
        self.assertEqual(self.routes.bridge("GET", "/api/bridge/inbox", None, query="after=0")[0], 401)
        self.assertEqual(self.routes.bridge("GET", "/api/bridge/inbox", new_token()[0], query="after=0")[1]["error"]["code"],
                         "bridge_unknown")
        self.assertEqual(self.routes.device("POST", "/api/device/hands/jobs", self.WS, ["not", "an", "object"])[0], 400)
        self.assertEqual(self.routes.device("POST", "/api/device/hands/jobs", self.WS, None)[0], 400)

    def test_every_lane_error_message_matches_the_fixture(self):
        lane = {entry["code"]: entry["reply"]["error"]["message"] for entry in FX["errors"] if entry["server"] == "lane"}
        self.assertEqual(pairing._HANDS_MESSAGES, lane)
        self.assertEqual(HandsError(409, "already_resolved").envelope(),
                         {"error": {"code": "already_resolved", "message": "That was already answered."}})

    def test_queries_are_strict(self):
        for query in ("", "after=0&wait=21", "after=-1", "after=x", "after=0&after=1", "after=0&extra=1", "wait=1"):
            status, reply = self.routes.device("GET", "/api/device/hands/events", self.WS, query=query)
            self.assertEqual((status, reply["error"]["code"]), (400, "invalid_request"), query)
        self.assertEqual(self.routes.device("GET", "/api/device/hands/events", self.WS, query="after=0")[0], 200)
        self.assertEqual(self.routes.device("GET", "/api/device/hands/events", self.WS, query="after=0&wait=0")[0], 200)
        for query in ("open=2", "open=", "closed=1"):
            self.assertEqual(self.routes.device("GET", "/api/device/hands/jobs", self.WS, query=query)[0], 400, query)
        self.assertEqual(self.routes.device("GET", "/api/device/hands/jobs", self.WS, query="")[0], 200)
        self.assertEqual(self.routes.device("GET", "/api/device/hands/status", self.WS, query="x=1")[0], 400)


if __name__ == "__main__":
    unittest.main()
