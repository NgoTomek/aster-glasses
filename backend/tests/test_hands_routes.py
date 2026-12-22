"""Hands lane routes in server.py (cloud-bridge plan, step P12; docs/cloud-bridge/WIRE.md sections 1-7, design 3.12).

Real HTTP against a local AsterServer (and hosted ones), with the in-memory pairing relay and the lane's in-memory
backend, or the hosted relay on test_memory_store's MemFirestore fake. Every body is synthetic. Nothing reaches a
provider, Firestore or anything beyond 127.0.0.1, and nothing is deployed. The lane is switched on per server through
ASTER_HANDS_LANE, exactly as Cloud Run would set it.
"""
import collections
from copy import deepcopy
import http.client
import json
import os
import re
import secrets
import socket
import threading
import time
import unittest
from unittest import mock

import pairing
from cloud_pairing import FirestoreHandsBackend, FirestorePairingRelay
from pairing import (HANDS_BRIDGE_GETS, HANDS_BRIDGE_POSTS, HANDS_DEVICE_GETS, HANDS_DEVICE_POSTS, HANDS_PAIR_POSTS,
                     HandsLimits, HandsRoutes, HandsStore, LocalHandsBackend, PairingRelay, make_hands_store)
import server as server_module
from server import AsterServer, ROOT
from test_hands_lane import FX, HEARTBEAT, RESULT, STARTED, T0, cid, example, new_token
from test_memory_store import MemFirestore

HOSTED_ORIGIN = "https://aster-fixture.web.app"
HOSTED_HOST = "backend.run.app"
DEVICE_ROUTES = sorted([("GET", path) for path in HANDS_DEVICE_GETS] + [("POST", path) for path in HANDS_DEVICE_POSTS])
BRIDGE_ROUTES = sorted([("GET", path) for path in HANDS_BRIDGE_GETS] + [("POST", path) for path in HANDS_BRIDGE_POSTS])
TOKEN_ROUTES = [(method, path) for method, path in BRIDGE_ROUTES if path not in HANDS_PAIR_POSTS]
QUERIES = {"/api/device/hands/events": "?after=0&wait=0", "/api/bridge/inbox": "?after=0&wait=0"}
LANE_MESSAGES = {entry["code"]: entry["reply"]["error"]["message"] for entry in FX["errors"] if entry["server"] == "lane"}
RATES = HandsLimits.WIRE["rates"]
SLOTS = HandsLimits.WAIT_SLOTS


def lane_env(value):
    """os.environ for one AsterServer construction: ASTER_HANDS_LANE set to value, or unset for None."""
    environ = {name: text for name, text in os.environ.items() if name != "ASTER_HANDS_LANE"}
    if value is not None:
        environ["ASTER_HANDS_LANE"] = value
    return mock.patch.dict(os.environ, environ, clear=True)


def target(path):
    return path + QUERIES.get(path, "")


class Reply:
    def __init__(self, status, headers, data):
        self.status, self.headers, self.data = status, headers, data

    @property
    def error(self):
        return (self.data.get("error") or {}) if isinstance(self.data, dict) else {}

    @property
    def code(self):
        return self.error.get("code")

    @property
    def message(self):
        return self.error.get("message")


class HandsHTTPCase(unittest.TestCase):
    """A server with the lane on, an owner with two assistant devices and one display-only device, and helpers that
    speak the wire over HTTP. The server's bucket and cache clock is self.mono; the lane's wall clock is self.now."""
    HOSTED = False

    def setUp(self):
        self.now = [T0]
        self.mono = [10_000.0]
        self.logs = []
        self.hands_calls = 0
        self.relay = PairingRelay(clock=lambda: self.now[0])
        self.server = self.boot()
        self.owner = secrets.token_urlsafe(32)
        self.relay.attach(self.owner)
        self.token = self.device_token()
        self.second = self.device_token()
        self.legacy = self.device_token(assistant=False)
        self.public = self.headers_for(self.server)
        self.device = {**self.public, "X-Aster-Device": self.token}
        self.other = {**self.public, "X-Aster-Device": self.second}
        self.owner_headers = {**self.public, "X-Aster-Token": self.server.token, "X-Aster-Owner": self.owner}

    # -- servers and devices -----------------------------------------------------------------------------------------

    def boot(self, lane="on", relay=None, hosted=None):
        hosted = self.HOSTED if hosted is None else hosted
        extra = ({"hosted": True, "allowed_origins": [HOSTED_ORIGIN], "allowed_hosts": [HOSTED_HOST],
                  "owner_setup_code": "a" * 43} if hosted else {})
        with lane_env(lane):
            server = AsterServer(ROOT, 0, mock.Mock(), pairing=relay or self.relay, **extra)
        server.voice_log = self.logs.append
        server._hourly_clock = lambda: self.mono[0]
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        thread.start()
        self.addCleanup(self.stop, server, thread)
        return server

    @staticmethod
    def stop(server, thread):
        server.shutdown()
        server.server_close()
        thread.join(2)

    def device_token(self, assistant=True, relay=None):
        relay = relay or self.relay
        pending = relay.start()
        relay.claim(self.owner, pending["code"], assistant)
        return relay.approve(pending["pairSecret"], True)["deviceToken"]

    @staticmethod
    def headers_for(server):
        if server.hosted:
            return {"Host": HOSTED_HOST, "Origin": HOSTED_ORIGIN, "Content-Type": "application/json"}
        return {"Origin": "http://127.0.0.1:%d" % server.server_port, "Content-Type": "application/json"}

    def bridge_headers(self, token, server=None):
        return {**self.headers_for(server or self.server), "X-Aster-Bridge": token}

    # -- requests ----------------------------------------------------------------------------------------------------

    def call(self, method, path, body=None, headers=None, server=None, raw=None, timeout=10):
        server = server or self.server
        if path.startswith(("/api/device/hands/", "/api/bridge/")):
            self.hands_calls += 1
        connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=timeout)
        payload = raw if raw is not None else (json.dumps(body).encode("utf-8") if body is not None else None)
        connection.request(method, path, body=payload, headers=self.device if headers is None else headers)
        response = connection.getresponse()
        status, response_headers, data = response.status, dict(response.getheaders()), response.read()
        connection.close()
        if data and "application/json" in response_headers.get("Content-Type", ""):
            data = json.loads(data)
        return Reply(status, response_headers, data)

    def ok(self, method, path, body=None, headers=None, server=None, status=200):
        reply = self.call(method, path, body, headers, server)
        self.assertEqual(reply.status, status, reply.data)
        return reply.data

    def raw_request(self, method, path, headers, body=b"", server=None):
        """One request written by hand (repeated headers, no Content-Length, chunked): (status, json)."""
        server = server or self.server
        if path.startswith(("/api/device/hands/", "/api/bridge/")):
            self.hands_calls += 1
        lines = ["%s %s HTTP/1.1" % (method, path), "Host: 127.0.0.1:%d" % server.server_port]
        lines += ["%s: %s" % (name, value) for name, value in headers]
        with socket.create_connection(("127.0.0.1", server.server_port), timeout=10) as client:
            client.sendall(("\r\n".join(lines) + "\r\n\r\n").encode("latin-1") + body)
            data = b""
            while True:
                chunk = client.recv(65536)
                if not chunk:
                    break
                data += chunk
        head, _, payload = data.partition(b"\r\n\r\n")
        return int(head.split(b" ")[1]), json.loads(payload)

    # -- the lane ----------------------------------------------------------------------------------------------------

    def pair_bridge(self, device=None, server=None, name="aster-machine"):
        """Pairing over HTTP: the bridge starts with its token's hash, the phone claims and approves, the bridge polls
        with the token itself. Returns (token, bridgeId)."""
        server = server or self.server
        device = device or {**self.headers_for(server), "X-Aster-Device": self.token}
        token, token_hash = new_token()
        started = self.ok("POST", "/api/bridge/pair/start",
                          {"name": name, "runtime": "openclaw", "version": "1.0.0", "tokenHash": token_hash},
                          self.headers_for(server), server)
        self.ok("POST", "/api/device/hands/pair/claim", {"code": started["code"]}, device, server)
        approved = self.ok("POST", "/api/device/hands/pair/approve", {"code": started["code"], "approve": True},
                           device, server)
        polled = self.ok("POST", "/api/bridge/pair/poll", {"code": started["code"]}, self.bridge_headers(token, server),
                         server)
        self.assertEqual({key: polled[key] for key in ("status", "bridgeId")},
                         {"status": "approved", "bridgeId": approved["bridge"]["bridgeId"]})
        self.assertEqual((set(polled), type(polled["fromSeq"])), ({"status", "bridgeId", "fromSeq"}, int))
        return token, approved["bridge"]["bridgeId"]

    def online(self, device=None, server=None):
        token, bridge_id = self.pair_bridge(device, server)
        self.ok("POST", "/api/bridge/heartbeat", deepcopy(HEARTBEAT), self.bridge_headers(token, server), server)
        return token, bridge_id

    def create(self, device=None, server=None, **fields):
        body = example("create", 0)["body"]
        body["clientJobId"] = cid()
        body.update(fields)
        return self.call("POST", "/api/device/hands/jobs", body, device or self.device, server)

    def post_events(self, token, *events, server=None):
        stamp = pairing.rfc3339_ms(int(round(self.now[0] * 1000)))
        batch = [{"id": cid(), "jobId": job_id, "type": kind, "bridgeAt": stamp, "body": deepcopy(body)}
                 for job_id, kind, body in events]
        return self.ok("POST", "/api/bridge/events", {"events": batch}, self.bridge_headers(token, server), server)

    def held(self, server=None):
        """How many of the server's hands wait slots a long-poll holds right now (test-only peek)."""
        return SLOTS - (server or self.server)._hands_wait_slots._value

    def until(self, condition, seconds=5.0):
        deadline = time.monotonic() + seconds
        while not condition():
            if time.monotonic() > deadline:
                self.fail("timed out waiting")
            time.sleep(0.005)

    def in_thread(self, call):
        result = {}
        thread = threading.Thread(target=lambda: result.update(reply=call()), daemon=True)
        thread.start()
        return thread, result


class HandsRouteTests(HandsHTTPCase):
    """Local mode: Host 127.0.0.1:<port> and Origin http://127.0.0.1:<port>, as the bridge's local end-to-end runs."""

    def test_device_routes_need_assistant_device(self):
        """WIRE section 4, in order, on every device route (GET and POST): no Sec-Fetch-* header (native_only), no
        token, owner or bridge header (device_scope), exactly one device header (device_required), then the
        workspace: a display-only device is assistant_pair_required, an unknown or malformed one device_disconnected.
        The lane's codes and messages; a refusal stores nothing."""
        bridge_token = new_token()[0]
        cases = [
            ({**self.device, "Sec-Fetch-Site": "same-origin"}, 403, "native_only"),
            ({**self.device, "Sec-Fetch-Mode": "cors"}, 403, "native_only"),
            ({**self.device, "Sec-Fetch-Dest": "empty"}, 403, "native_only"),
            ({**self.device, "Sec-Fetch-Mode": "cors", "X-Aster-Owner": self.owner}, 403, "native_only"),
            ({**self.device, "X-Aster-Owner": self.owner}, 403, "device_scope"),
            ({**self.device, "X-Aster-Token": self.server.token}, 403, "device_scope"),
            ({**self.device, "X-Aster-Bridge": bridge_token}, 403, "device_scope"),
            ({**self.public, "X-Aster-Owner": self.owner}, 403, "device_scope"),
            (self.public, 403, "device_required"),
            ({**self.public, "X-Aster-Device": self.legacy}, 403, "assistant_pair_required"),
            ({**self.public, "X-Aster-Device": "x" * 43}, 401, "device_disconnected"),
            ({**self.public, "X-Aster-Device": "not a device token"}, 401, "device_disconnected"),
            ({**self.public, "X-Aster-Device": "é" * 43}, 401, "device_disconnected"),
        ]
        for method, path in DEVICE_ROUTES:
            body = {} if method == "POST" else None
            for headers, status, code in cases:
                reply = self.call(method, target(path), body, headers)
                self.assertEqual((reply.status, reply.code), (status, code), (method, path, code))
                self.assertEqual(reply.message, LANE_MESSAGES[code], code)
            status, reply = self.raw_request(method, target(path), [("Origin", self.public["Origin"]),
                                                                   ("Content-Type", "application/json"),
                                                                   ("Content-Length", "2" if body is not None else "0"),
                                                                   ("X-Aster-Device", self.token),
                                                                   ("X-Aster-Device", self.second)],
                                             b"{}" if body is not None else b"")
            self.assertEqual((status, reply["error"]["code"]), (403, "device_required"), path)
        self.assertEqual(self.server.hands.backend.transactions, 0, "no refusal reached the store")
        self.assertEqual(self.ok("GET", "/api/device/hands/status")["machine"]["state"], "never")

    def test_bridge_routes_need_bridge_token(self):
        """WIRE section 5: a device, token or owner header on any bridge route is 403 bridge_scope (pair start and poll
        too). The token routes need exactly one X-Aster-Bridge: none, two, malformed or unpaired is 401
        bridge_unknown, and a token revoked by the phone or replaced by a new pairing is 401 bridge_revoked. Pair start
        takes no token; pair poll needs the one whose hash was sent."""
        token, bridge_id = self.online()
        bodies = {"/api/bridge/events": {"events": []}, "/api/bridge/heartbeat": deepcopy(HEARTBEAT),
                  "/api/bridge/pair/start": {"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0",
                                             "tokenHash": new_token()[1]},
                  "/api/bridge/pair/poll": {"code": "123456"}}
        for method, path in BRIDGE_ROUTES:
            body = bodies.get(path)
            for extra in ({"X-Aster-Device": self.token}, {"X-Aster-Owner": self.owner},
                          {"X-Aster-Token": self.server.token}):
                reply = self.call(method, target(path), body, {**self.bridge_headers(token), **extra})
                self.assertEqual((reply.status, reply.code), (403, "bridge_scope"), (path, extra))
                self.assertEqual(reply.message, LANE_MESSAGES["bridge_scope"])
        for method, path in TOKEN_ROUTES:
            body = bodies.get(path)
            for headers in (self.public, self.bridge_headers("short"), self.bridge_headers(new_token()[0]),
                            self.bridge_headers("é" * 43)):
                reply = self.call(method, target(path), body, headers)
                self.assertEqual((reply.status, reply.code), (401, "bridge_unknown"), (path, headers))
                self.assertEqual(reply.message, LANE_MESSAGES["bridge_unknown"])
            status, reply = self.raw_request(method, target(path), [("Origin", self.public["Origin"]),
                                                                   ("Content-Type", "application/json"),
                                                                   ("Content-Length", "2" if body is not None else "0"),
                                                                   ("X-Aster-Bridge", token), ("X-Aster-Bridge", token)],
                                             b"{}" if body is not None else b"")
            self.assertEqual((status, reply["error"]["code"]), (401, "bridge_unknown"), path)
            self.assertEqual(self.call(method, target(path), body, self.bridge_headers(token)).status, 200, path)
        # Pair start takes no token, and ignores one; pair poll compares the token with the pairing.
        self.assertEqual(self.call("POST", "/api/bridge/pair/start", bodies["/api/bridge/pair/start"], self.public).status, 200)
        mine, mine_hash = new_token()
        code = self.ok("POST", "/api/bridge/pair/start", {"name": "spare", "runtime": "standin", "version": "1.0.0",
                                                           "tokenHash": mine_hash}, self.bridge_headers(token))["code"]
        self.assertEqual(self.call("POST", "/api/bridge/pair/poll", {"code": code}, self.public).code, "bridge_unknown")
        self.assertEqual(self.call("POST", "/api/bridge/pair/poll", {"code": code}, self.bridge_headers(token)).code,
                         "bridge_unknown")
        self.assertEqual(self.ok("POST", "/api/bridge/pair/poll", {"code": code}, self.bridge_headers(mine)),
                         {"status": "pending", "bridgeId": None, "fromSeq": None})
        # Replaced by a new pairing, then revoked by the phone: 401 bridge_revoked at once, on every token route.
        newer, newer_id = self.pair_bridge(name="aster-machine-2")
        for method, path in TOKEN_ROUTES:
            reply = self.call(method, target(path), bodies.get(path), self.bridge_headers(token))
            self.assertEqual((reply.status, reply.code), (401, "bridge_revoked"), path)
            self.assertEqual(reply.message, LANE_MESSAGES["bridge_revoked"])
        self.ok("POST", "/api/device/hands/bridges/revoke", {"bridgeId": newer_id})
        for method, path in TOKEN_ROUTES:
            self.assertEqual(self.call(method, target(path), bodies.get(path), self.bridge_headers(newer)).code,
                             "bridge_revoked", path)
        self.assertNotEqual(bridge_id, newer_id)

    def test_post_bodies(self):
        """WIRE sections 2 and 7 on every hands POST: one JSON Content-Type (415 invalid_content_type), exactly one
        Content-Length (411 length_required), no chunked body (400), the route's byte cap (413 request_too_large: 16 KB
        for the phone, 64 KB for bridge events, 4 KB for the bridge's other posts) and a JSON object without duplicate
        keys or non-finite numbers (400 invalid_request). Nothing is stored by a refusal."""
        token, _ = self.pair_bridge()
        caps = {"/api/bridge/events": HandsLimits.WIRE["bodies"]["bridgeEventsBytes"]}
        call, raw_request = self.call, self.raw_request

        def fresh(send):
            def sent(*args, **kwargs):
                self.mono[0] += 3601   # every bucket refilled: this test pins bodies, test_rate_limits the buckets
                return send(*args, **kwargs)
            return sent

        self.call, self.raw_request = fresh(call), fresh(raw_request)
        self.addCleanup(setattr, self, "call", call)
        self.addCleanup(setattr, self, "raw_request", raw_request)
        for path in sorted(HANDS_DEVICE_POSTS | HANDS_BRIDGE_POSTS):
            device = path.startswith("/api/device/")
            headers = self.device if device else self.bridge_headers(token)
            cap = (HandsLimits.WIRE["bodies"]["deviceBytes"] if device
                   else caps.get(path, HandsLimits.WIRE["bodies"]["bridgeOtherBytes"]))
            reply = self.call("POST", path, raw=b"{}", headers={**headers, "Content-Type": "text/plain"})
            self.assertEqual((reply.status, reply.code), (415, "invalid_content_type"), path)
            self.assertEqual(reply.message, LANE_MESSAGES["invalid_content_type"])
            reply = self.call("POST", path, raw=b" " * (cap + 1), headers=headers)
            self.assertEqual((reply.status, reply.code), (413, "request_too_large"), path)
            self.assertEqual(reply.message, LANE_MESSAGES["request_too_large"])
            self.assertNotEqual(self.call("POST", path, raw=b" " * (cap - 2) + b"{}", headers=headers).status, 413, path)
            for raw in (b"{not json", b'{"code": "1", "code": "2"}', b"[]", b'"text"', b'{"x": NaN}', b"\xff\xfe"):
                reply = self.call("POST", path, raw=raw, headers=headers)
                self.assertEqual((reply.status, reply.code), (400, "invalid_request"), (path, raw))
                self.assertEqual(reply.message, LANE_MESSAGES["invalid_request"])
            named = [(name, value) for name, value in headers.items()]
            status, reply = self.raw_request("POST", path, named)
            self.assertEqual((status, reply["error"]["code"]), (411, "length_required"), path)
            self.assertEqual(reply["error"]["message"], LANE_MESSAGES["length_required"])
            status, reply = self.raw_request("POST", path, named + [("Content-Length", "2"), ("Content-Length", "2")],
                                             b"{}")
            self.assertEqual((status, reply["error"]["code"]), (411, "length_required"), path)
            status, reply = self.raw_request("POST", path, named + [("Transfer-Encoding", "chunked")],
                                             b"2\r\n{}\r\n0\r\n\r\n")
            self.assertEqual((status, reply["error"]["code"]), (400, "invalid_request"), path)
        # A repeated key is refused even when either value alone would be a valid body.
        client = cid()
        for path, raw, alone in (("/api/device/hands/resume", b'{"clientId": "%s", "clientId": "%s"}' % (client.encode(), client.encode()), 200),
                                 ("/api/device/hands/pair/claim", b'{"code": "000000", "code": "000001"}', 404)):
            self.assertEqual(self.call("POST", path, raw=raw).code, "invalid_request", path)
            self.assertEqual(self.call("POST", path, raw=raw.split(b", ")[0] + b"}").status, alone, path)
        self.assertEqual(self.ok("GET", "/api/device/hands/status")["open"], 0)

    def test_lane_off_404_everywhere(self):
        """WIRE section 1: with ASTER_HANDS_LANE unset or anything but exactly "on", every hands route, GET and POST,
        device and bridge, answers 404 not_found, never 403 device_scope (the POST paths skip the companion-token check
        whether or not the lane is on), whatever headers come with it: the lane check comes before every other one
        (WIRE section 4 steps 2-3), so even browser-marked Sec-Fetch-* headers that _guard lets through get 404, not
        403 native_only."""
        for value in (None, "", "off", "ON ", "On", "true", "1"):
            server = self.boot(lane=value)
            self.assertIsNone(server.hands, repr(value))
            public = self.headers_for(server)
            variants = ({**public, "X-Aster-Device": self.token}, {**public, "X-Aster-Bridge": new_token()[0]},
                        {**public, "X-Aster-Device": self.token, "X-Aster-Owner": self.owner}, public,
                        {**public, "X-Aster-Device": self.token, "Sec-Fetch-Site": "same-origin", "Sec-Fetch-Mode": "cors",
                         "Sec-Fetch-Dest": "empty"})
            for method, path in DEVICE_ROUTES + BRIDGE_ROUTES:
                for headers in variants:
                    reply = self.call(method, target(path), {} if method == "POST" else None, headers, server)
                    self.assertEqual((reply.status, reply.code), (404, "not_found"), (value, method, path))
                    self.assertEqual(reply.message, LANE_MESSAGES["not_found"])
        self.assertEqual(self.ok("GET", "/api/device/hands/status")["lane"], 1, "exactly 'on' runs the lane")

    def test_only_the_lanes_methods_and_paths(self):
        """The lane answers only its own (method, path) pairs. HEAD is not a hands method (404), a GET on a POST-only
        path is the server's 404, and a POST to a hands path that is not one of the lane's still goes through the
        companion-token check (403 device_scope with a device header), as today."""
        self.assertEqual(self.call("HEAD", "/api/device/hands/status").status, 404)
        self.assertEqual(self.call("GET", "/api/device/hands/decide").code, "not_found")
        self.assertEqual(self.call("GET", "/api/bridge/heartbeat", headers=self.public).code, "not_found")
        for path in ("/api/device/hands/status", "/api/device/hands/events", "/api/device/hands/nope",
                     "/api/device/hands/jobs/", "/api/device/hands"):
            self.assertEqual(self.call("POST", path, {}).code, "device_scope", path)
        self.assertEqual(self.call("POST", "/api/bridge/inbox", {}, self.public).code, "invalid_token")

    def test_scope_cache_cleared_on_revoke(self):
        """WIRE section 4 step 8: the device's workspace comes from _memory_scope, cached 30 s on this instance, and
        every revoke path (the owner's disconnect, the device's own unpair) drops it at once through
        hangup_revoked_calls."""
        calls = []
        real = self.relay._memory_scope
        self.relay._memory_scope = lambda device, notes=False: calls.append(device) or real(device, notes)

        def status(headers=None):
            return self.call("GET", "/api/device/hands/status", headers=headers or self.device)

        self.assertEqual((status().status, status().status), (200, 200))
        self.assertEqual(len(calls), 1, "cached")
        self.mono[0] += 29
        self.assertEqual(status().status, 200)
        self.assertEqual(len(calls), 1, "still cached at 29 s")
        self.mono[0] += 2
        self.assertEqual(status().status, 200)
        self.assertEqual(len(calls), 2, "looked up again after 30 s")
        self.assertEqual(status(self.other).status, 200)
        before = len(calls)
        self.assertEqual(self.call("POST", "/api/device/unpair", {}, self.other).status, 200)
        reply = status(self.other)
        self.assertEqual((reply.status, reply.code), (401, "device_disconnected"))
        self.assertEqual(len(calls), before + 1, "the unpaired device's workspace was not served from the cache")
        self.assertEqual(self.call("POST", "/api/pair/revoke", {}, self.owner_headers).status, 200)
        self.assertEqual(status().code, "device_disconnected")
        self.assertEqual(self.server.hangup_revoked_calls([pairing._hash(self.token)]), 0, "no voice call was open")

    def test_scope_lookup_raced_by_a_revoke_is_not_kept(self):
        """A revoke that lands while a workspace lookup is in flight wins: the result answers that one request but is
        not cached for the next 30 s."""
        real = self.relay._memory_scope

        def racing(device, notes=False):
            scope = real(device, notes)
            self.server.hangup_revoked_calls([pairing._hash(device)])
            return scope

        self.relay._memory_scope = racing
        ws = self.server.hands_workspace(self.token)
        calls = []
        self.relay._memory_scope = lambda device, notes=False: calls.append(device) or real(device, notes)
        self.assertEqual(self.server.hands_workspace(self.token), ws)
        self.assertEqual(len(calls), 1)
        self.assertEqual(self.server.hands_workspace(self.token), ws)
        self.assertEqual(len(calls), 1, "an undisturbed lookup is cached")

    def test_bridge_token_lookup_cached_60s_and_never_past_a_revoke(self):
        """WIRE section 5: the token's record is cached 60 s on this instance. The phone's revoke or a replacing
        approval forgets it here, and another instance's cached record never outlives a revoke there: the store refuses
        a revoked bridge on every change and poll."""
        token, bridge_id = self.pair_bridge()
        lookups = []
        real = self.server.hands.bridge_for_token
        self.server.hands.bridge_for_token = lambda value: lookups.append(value) or real(value)

        def beat(server=None):
            return self.call("POST", "/api/bridge/heartbeat", deepcopy(HEARTBEAT), self.bridge_headers(token, server),
                             server)

        self.assertEqual((beat().status, beat().status), (200, 200))
        self.assertEqual(len(lookups), 1, "cached")
        self.mono[0] += 59
        self.assertEqual(self.call("GET", "/api/bridge/inbox?after=0&wait=0", headers=self.bridge_headers(token)).status, 200)
        self.assertEqual(len(lookups), 1, "still cached at 59 s, for every token route")
        self.mono[0] += 2
        self.assertEqual(beat().status, 200)
        self.assertEqual(len(lookups), 2, "looked up again after 60 s")
        other = self.boot()
        other.hands = HandsStore(self.server.hands.backend, clock=lambda: self.now[0], slots=other._hands_wait_slots)
        self.assertEqual(beat(other).status, 200)
        self.ok("POST", "/api/device/hands/bridges/revoke", {"bridgeId": bridge_id})
        self.assertEqual(beat().code, "bridge_revoked", "this instance forgot the record")
        self.assertEqual(len(lookups), 3)
        self.assertEqual(beat(other).code, "bridge_revoked", "the other instance's cached record is refused too")
        # A replacing approval forgets the cached record here as well.
        first, _ = self.pair_bridge()
        self.assertEqual((beat_with(self, first).status, beat_with(self, first).status), (200, 200))
        looked = len(lookups)
        self.pair_bridge(name="aster-machine-2")
        self.assertEqual(beat_with(self, first).code, "bridge_revoked")
        self.assertEqual(len(lookups), looked + 1, "looked up again after the replacing approval")

    def test_an_empty_batch_is_a_sign_of_life_and_checks_the_token(self):
        """WIRE section 5: an empty batch, {"events": []}, is valid and answers 200 with accepted 0. It still counts as
        hearing from the bridge, so stalled jobs run again, or wait for him with an undecided item open. The bridge's
        self-test sends it to check its token, so it is checked as any batch is: a replaced bridge gets 401
        bridge_revoked, also from an instance that still caches its token's record (only the store's check sees it)."""
        token, _ = self.online()
        running = self.create(kind="errand").data["job"]["jobId"]
        asking = self.create(kind="errand").data["job"]["jobId"]
        question = {"ref": "q_" + secrets.token_hex(6), "header": "Day", "question": "Which day suits you?",
                    "options": ["Saturday", "Sunday"], "multi": False, "other": False,
                    "expiresAt": pairing.rfc3339_ms(int((self.now[0] + 3600) * 1000))}
        self.post_events(token, (running, "started", STARTED), (asking, "started", STARTED),
                         (asking, "question", question))

        def states():
            return {job["jobId"]: job["state"] for job in self.ok("GET", "/api/device/hands/jobs?open=1")["jobs"]}

        self.assertEqual(states(), {running: "running", asking: "needs_you"})
        self.now[0] += HandsLimits.STALLED_AFTER   # 90 s without hearing from the bridge
        self.assertEqual(states(), {running: "stalled", asking: "stalled"})
        reply = self.call("POST", "/api/bridge/events", {"events": []}, self.bridge_headers(token))
        self.assertEqual((reply.status, reply.data), (200, {"accepted": 0, "duplicates": 0, "closed": [],
                                                            "upSeq": self.ok("GET", "/api/device/hands/status")["upSeq"]}))
        self.assertEqual(states(), {running: "running", asking: "needs_you"}, "the empty batch revived them")
        # Another instance caches the token's record from the self-test's check on; then the phone approves another
        # machine, which replaces this one.
        other = self.boot()
        other.hands = HandsStore(self.server.hands.backend, clock=lambda: self.now[0], slots=other._hands_wait_slots)
        self.assertEqual(self.ok("POST", "/api/bridge/events", {"events": []}, self.bridge_headers(token, other),
                                 other)["accepted"], 0)
        newer, _ = self.pair_bridge(name="aster-machine-2")
        for server, where in ((self.server, "here the cached record was forgotten"),
                              (other, "there it is still cached, and the store refuses it")):
            reply = self.call("POST", "/api/bridge/events", {"events": []}, self.bridge_headers(token, server), server)
            self.assertEqual((reply.status, reply.code), (401, "bridge_revoked"), where)
            self.assertEqual(reply.message, LANE_MESSAGES["bridge_revoked"])
        self.assertEqual(self.ok("POST", "/api/bridge/events", {"events": []}, self.bridge_headers(newer))["accepted"], 0)

    def test_rate_limits(self):
        """WIRE section 3 rates, in the lane's own buckets on this instance: creates 30 an hour and claims 10 an hour
        per device; actions (decide, steer, cancel, stop everything, resume, approve, revoke) 60 a minute per device;
        reads (status, jobs, bridges) and the events poll 60 a minute each per device; pair starts 10 an hour per
        instance; per bridge token 120 event posts, 10 heartbeats, 60 inbox polls and 60 pair polls a minute. A
        refusal is 429 hands_rate_limited (pair_rate_limited for pairing) with Retry-After: 60, every admitted call
        counts, another device or bridge has its own bucket, and the window rolls: from the admitted calls only (a
        refused call is not counted), and to the edge (a call exactly one window later is admitted)."""
        def exhaust(limit, send, code="hands_rate_limited"):
            for index in range(limit):
                self.assertNotEqual(send().status, 429, index)
            reply = send()
            self.assertEqual((reply.status, reply.code), (429, code))
            self.assertEqual(reply.headers.get("Retry-After"), "60")
            self.assertEqual(reply.message, LANE_MESSAGES[code])

        # Creates: 30 an hour per device (each one counts, here 409 machine_not_paired).
        exhaust(RATES["createPerHour"], lambda: self.create())
        self.assertEqual(self.create(device=self.other).code, "machine_not_paired")
        self.mono[0] += 3599
        self.assertEqual(self.create().status, 429)
        self.mono[0] += 2
        self.assertEqual(self.create().code, "machine_not_paired")
        # Actions: 60 a minute per device, one bucket for every phone decision.
        exhaust(RATES["actionsPerMinute"], lambda: self.call("POST", "/api/device/hands/decide", {}))
        for path in ("/api/device/hands/steer", "/api/device/hands/cancel", "/api/device/hands/stop_all",
                     "/api/device/hands/resume", "/api/device/hands/pair/approve", "/api/device/hands/bridges/revoke"):
            self.assertEqual(self.call("POST", path, {}).code, "hands_rate_limited", path)
        self.assertEqual(self.call("POST", "/api/device/hands/decide", {}, self.other).code, "invalid_request")
        self.assertEqual(self.call("GET", "/api/device/hands/status").status, 200, "reads have their own bucket")
        # Reads: 60 a minute per device for status, jobs and bridges together; the events poll has its own 60.
        exhaust(RATES["readsPerMinute"] - 1, lambda: self.call("GET", "/api/device/hands/jobs"))
        self.assertEqual(self.call("GET", "/api/device/hands/bridges").code, "hands_rate_limited")
        exhaust(RATES["readsPerMinute"], lambda: self.call("GET", "/api/device/hands/events?after=0&wait=0"))
        self.mono[0] += 61
        self.assertEqual(self.call("POST", "/api/device/hands/decide", {}).code, "invalid_request", "the minute rolled")
        self.assertEqual(self.call("GET", "/api/device/hands/status").status, 200)
        self.assertEqual(self.call("GET", "/api/device/hands/events?after=0&wait=0").status, 200)
        # Pair claims: 10 an hour per device; pair starts: 10 an hour per instance (pair_rate_limited).
        exhaust(RATES["pairClaimsPerHour"], lambda: self.call("POST", "/api/device/hands/pair/claim", {"code": "000000"}),
                "pair_rate_limited")
        self.assertEqual(self.call("POST", "/api/device/hands/pair/claim", {"code": "000000"}, self.other).code,
                         "pairing_not_found")
        start = lambda: self.call("POST", "/api/bridge/pair/start", {"name": "aster-machine", "runtime": "openclaw",
                                                                     "version": "1.0.0", "tokenHash": new_token()[1]},
                                  self.public)
        exhaust(RATES["pairStartsPerHour"], start, "pair_rate_limited")
        self.assertEqual(start().code, "pair_rate_limited", "per instance, whatever the token")
        # Per bridge token: event posts, heartbeats, inbox polls and pair polls (each admitted call counts, here 401).
        token, spare = new_token()[0], new_token()[0]
        for path, method, body, limit in (("/api/bridge/events", "POST", {"events": []}, RATES["bridgeEventsPerMinute"]),
                                          ("/api/bridge/heartbeat", "POST", deepcopy(HEARTBEAT), RATES["heartbeatsPerMinute"]),
                                          ("/api/bridge/inbox?after=0&wait=0", "GET", None, RATES["readsPerMinute"]),
                                          ("/api/bridge/pair/poll", "POST", {"code": "000000"}, RATES["readsPerMinute"])):
            exhaust(limit, lambda: self.call(method, path, body, self.bridge_headers(token)))
            self.assertNotEqual(self.call(method, path, body, self.bridge_headers(spare)).status, 429, path)
        self.mono[0] += 61
        self.assertEqual(self.call("POST", "/api/bridge/heartbeat", deepcopy(HEARTBEAT), self.bridge_headers(token)).code,
                         "bridge_unknown", "the minute rolled")
        # The window rolls from the admitted calls only: refused calls are not counted, so a caller that keeps hammering
        # neither extends its wait nor grows its bucket, and a call exactly one window after the first admitted ones is
        # admitted again (one moment before, it is not).
        edge, first, limit = new_token()[0], self.mono[0], RATES["heartbeatsPerMinute"]

        def beat():
            return self.call("POST", "/api/bridge/heartbeat", deepcopy(HEARTBEAT), self.bridge_headers(edge)).code

        self.assertEqual([beat() for _ in range(limit)], ["bridge_unknown"] * limit)
        self.mono[0] = first + 30
        self.assertEqual({beat() for _ in range(2 * limit)}, {"hands_rate_limited"})
        held = self.server._hands_rates.tables["hands_heartbeat"][server_module._voice_digest(b"hands-bridge", edge)]
        self.assertEqual(len(held), limit, "a refused call is not kept")
        self.mono[0] = first + 59.5
        self.assertEqual(beat(), "hands_rate_limited")
        self.mono[0] = first + 60
        self.assertEqual(beat(), "bridge_unknown", "admitted again exactly one window after the first calls")

    def test_bucket_comes_before_body_and_workspace(self):
        """WIRE section 4 order: the route's bucket (step 6) comes before the body checks (step 7) and the workspace
        (step 8). An exhausted bucket answers 429 to a text/plain POST, not 415; a device revoked after it exhausted
        its bucket gets 429 without a single _memory_scope call, then 401 device_disconnected once the minute rolls; and
        step 7 comes before step 8, so that revoked device's text/plain POST on a bucket it has not used up is 415,
        still without a _memory_scope call. The bridge routes check the bucket before the body too (WIRE section 5): a
        token that used up its heartbeats gets 429 for a text/plain POST, another token 415."""
        for _ in range(RATES["actionsPerMinute"]):
            self.assertEqual(self.call("POST", "/api/device/hands/decide", {}).code, "invalid_request")
        reply = self.call("POST", "/api/device/hands/decide", raw=b"{}", headers={**self.device, "Content-Type": "text/plain"})
        self.assertEqual((reply.status, reply.code), (429, "hands_rate_limited"))
        self.assertEqual(self.call("POST", "/api/device/hands/steer", raw=b"{}",
                                   headers={**self.other, "Content-Type": "text/plain"}).code, "invalid_content_type",
                         "another device's bucket is not empty: its body is checked")
        for _ in range(RATES["readsPerMinute"]):
            self.assertEqual(self.call("GET", "/api/device/hands/status", headers=self.other).status, 200)
        self.assertEqual(self.call("POST", "/api/device/unpair", {}, self.other).status, 200)
        scopes = []
        real = self.relay._memory_scope
        self.relay._memory_scope = lambda device, notes=False: scopes.append(device) or real(device, notes)
        reply = self.call("GET", "/api/device/hands/status", headers=self.other)
        self.assertEqual((reply.status, reply.code, scopes), (429, "hands_rate_limited", []))
        reply = self.call("POST", "/api/device/hands/steer", raw=b"{}",
                          headers={**self.other, "Content-Type": "text/plain"})
        self.assertEqual((reply.status, reply.code, scopes), (415, "invalid_content_type", []), "step 7 before step 8")
        self.mono[0] += 61
        reply = self.call("GET", "/api/device/hands/status", headers=self.other)
        self.assertEqual((reply.status, reply.code, len(scopes)), (401, "device_disconnected", 1))
        spent, fresh = new_token()[0], new_token()[0]
        for _ in range(RATES["heartbeatsPerMinute"]):   # each admitted call counts (here 401 bridge_unknown)
            reply = self.call("POST", "/api/bridge/heartbeat", deepcopy(HEARTBEAT), self.bridge_headers(spent))
            self.assertEqual(reply.code, "bridge_unknown")
        for token, status, code in ((spent, 429, "hands_rate_limited"), (fresh, 415, "invalid_content_type")):
            reply = self.call("POST", "/api/bridge/heartbeat", raw=b"{}",
                              headers={**self.bridge_headers(token), "Content-Type": "text/plain"})
            self.assertEqual((reply.status, reply.code), (status, code), "the bridge's bucket before its body")

    def test_hands_buckets_stay_bounded_under_junk_headers(self):
        """WIRE section 4 step 6 and section 5: a hands bucket is checked before the device or the bridge is known, so
        its keys come from unchecked headers. The lane's buckets keep a table of their own, apart from the server's
        _hourly and its _rate_lock: each holds at most HANDS_RATE_KEYS callers and forgets the least recently used one
        past that, and no call walks a whole table. 2,300 junk device headers and 2,000 junk bridge tokens keep each
        bucket at the cap; a caller still in use stays counted; a forgotten caller is let through, never refused; and
        real callers still get 429 at their limits."""
        self.assertEqual([name for name in self.server._hourly if name.startswith("hands_")], [],
                         "the hands buckets are not in the server's shared table")
        walks = []

        class Tracked(collections.OrderedDict):   # records every walk over a whole bucket table
            def __iter__(self):
                walks.append("iter")
                return super().__iter__()

            def keys(self):
                walks.append("keys")
                return super().keys()

            def values(self):
                walks.append("values")
                return super().values()

            def items(self):
                walks.append("items")
                return super().items()

        tables = self.server._hands_rates.tables
        self.assertEqual(set(tables), {bucket[0] for bucket in server_module._HANDS_BUCKETS.values()})
        for name in list(tables):
            tables[name] = Tracked()
        cap = server_module.HANDS_RATE_KEYS

        def junk_creates(count):
            for _ in range(count):
                reply = self.create(device={**self.public, "X-Aster-Device": secrets.token_urlsafe(32)})
                self.assertEqual((reply.status, reply.code), (401, "device_disconnected"))

        # A real phone in the middle of a flood keeps its count while fewer than the cap came since its last call: more
        # than the cap have come since its first call, so the oldest in use goes first, not the first in.
        for _ in range(10):
            self.assertEqual(self.create().code, "machine_not_paired")
        junk_creates(1000)
        for _ in range(RATES["createPerHour"] - 10):
            self.assertEqual(self.create().code, "machine_not_paired")
        junk_creates(100)
        self.assertEqual(len(tables["hands_create"]), cap)
        self.assertEqual(self.create().code, "hands_rate_limited", "still counted: used 100 callers ago")
        junk_creates(100)   # the phone was the newest caller: the next ones push out the oldest, never the newest
        self.assertEqual(self.create().code, "hands_rate_limited", "still counted after 100 more callers")
        junk_creates(1100)
        self.assertEqual(len(tables["hands_create"]), cap, "2,300 junk callers: the bucket stays at its cap")
        # 1,100 newer callers pushed the phone out: forgetting it lets it through, and it is counted afresh to its limit.
        for _ in range(RATES["createPerHour"]):
            self.assertEqual(self.create().code, "machine_not_paired")
        reply = self.create()
        self.assertEqual((reply.status, reply.code, reply.headers.get("Retry-After")), (429, "hands_rate_limited", "60"))
        # The bridge side: 2,000 junk tokens on the inbox, then a steady token gets exactly its 60 a minute.
        for _ in range(2000):
            reply = self.call("GET", "/api/bridge/inbox?after=0&wait=0", headers=self.bridge_headers(new_token()[0]))
            self.assertEqual((reply.status, reply.code), (401, "bridge_unknown"))
        self.assertEqual(len(tables["hands_inbox"]), cap)
        steady = self.bridge_headers(new_token()[0])
        for _ in range(RATES["readsPerMinute"]):
            self.assertEqual(self.call("GET", "/api/bridge/inbox?after=0&wait=0", headers=steady).code, "bridge_unknown")
        self.assertEqual(self.call("GET", "/api/bridge/inbox?after=0&wait=0", headers=steady).code, "hands_rate_limited")
        self.assertEqual(walks, [], "no call walked a whole bucket table")
        self.assertEqual({name: len(table) for name, table in tables.items() if table},
                         {"hands_create": cap, "hands_inbox": cap}, "nothing else was bucketed")

    def test_lane_round_trip_over_http(self):
        """The whole wire once over HTTP: status before pairing, pairing by code, a heartbeat, a create and its retry,
        the bridge's inbox, up events, a question answered on the lens, a result, the job lists, the bridges, stop
        everything and resume, and the phone removing the machine."""
        status = self.ok("GET", "/api/device/hands/status")
        self.assertEqual((status["lane"], status["open"], status["machine"]["state"]), (1, 0, "never"))
        self.assertEqual(status["limits"], {"maxOpen": 5, "maxRunning": 3})
        token, bridge_id = self.online()
        bridge = self.bridge_headers(token)
        body = example("create", 0)["body"]
        created = self.ok("POST", "/api/device/hands/jobs", body, status=201)
        self.assertEqual(set(created["job"]), set(example("create", 0)["reply"]["job"]))
        self.assertEqual(created["machine"]["state"], "online")
        job_id = created["job"]["jobId"]
        self.assertEqual(self.ok("POST", "/api/device/hands/jobs", body)["job"]["jobId"], job_id, "a retry is 200")
        inbox = self.ok("GET", "/api/bridge/inbox?after=0&wait=0", headers=bridge)
        self.assertEqual([(event["type"], event["jobId"]) for event in inbox["events"]], [("job", job_id)])
        question = {"ref": "q_" + secrets.token_hex(6), "header": "Airports", "question": "Which London airports are OK?",
                    "options": ["Any", "Heathrow only", "Not Luton"], "multi": False, "other": True,
                    "expiresAt": pairing.rfc3339_ms(int((self.now[0] + 900) * 1000))}
        posted = self.post_events(token, (job_id, "started", STARTED),
                                  (job_id, "progress", {"step": "Google Flights · reading fares", "found": [],
                                                        "slot": "running"}),
                                  (job_id, "question", question))
        self.assertEqual((posted["accepted"], posted["duplicates"], posted["closed"]), (3, 0, []))
        events = self.ok("GET", "/api/device/hands/events?after=0&wait=0")
        self.assertEqual([event["type"] for event in events["events"]], ["started", "progress", "question"])
        self.assertEqual(self.ok("POST", "/api/device/hands/decide", {"jobId": job_id, "ref": question["ref"],
                                                                      "kind": "question", "choice": 1, "text": None,
                                                                      "source": "lens", "clientId": cid()}), {"ok": True})
        answer = self.ok("GET", "/api/bridge/inbox?after=%d&wait=0" % inbox["next"], headers=bridge)
        self.assertEqual([event["type"] for event in answer["events"]], ["answer"])
        self.post_events(token, (job_id, "resolved", {"ref": question["ref"], "outcome": "answered", "by": "aster"}),
                         (job_id, "result", RESULT))
        jobs = self.ok("GET", "/api/device/hands/jobs?open=0")
        self.assertEqual([(job["jobId"], job["state"]) for job in jobs["jobs"]], [(job_id, "done")])
        self.assertEqual(self.ok("GET", "/api/device/hands/jobs?open=1")["jobs"], [])
        self.assertEqual([item["bridgeId"] for item in self.ok("GET", "/api/device/hands/bridges")["bridges"]], [bridge_id])
        self.assertEqual(self.ok("POST", "/api/device/hands/stop_all", {"clientId": cid(), "source": "phone"}),
                         {"ok": True, "jobs": 0, "halted": True})
        self.assertEqual(self.create().code, "hands_halted")
        self.assertEqual(self.ok("POST", "/api/device/hands/resume", {"clientId": cid()}), {"ok": True, "halted": False})
        self.assertEqual(self.ok("POST", "/api/device/hands/bridges/revoke", {"bridgeId": bridge_id}), {"ok": True})
        self.assertEqual(self.call("POST", "/api/bridge/heartbeat", deepcopy(HEARTBEAT), bridge).code, "bridge_revoked")
        self.assertEqual(self.ok("GET", "/api/device/hands/status")["machine"]["state"], "never")
        self.assertEqual(self.call("GET", "/api/device/hands/status", headers=self.other).status, 200,
                         "the other device sees the same workspace")

    def test_long_polls_wake_supersede_and_cap_their_wait(self):
        """WIRE sections 4-5: a held poll is woken by a write on this instance, a newer poll from the same device (or
        bridge) ends the older one with no events, and the waits are capped at 20 s for the phone and 25 s for the
        bridge (400 above)."""
        token, _ = self.online()
        bridge = self.bridge_headers(token)
        job_id = self.create(kind="errand").data["job"]["jobId"]
        cursor = self.ok("GET", "/api/device/hands/status")["upSeq"]
        thread, result = self.in_thread(lambda: self.call("GET", "/api/device/hands/events?after=%d&wait=20" % cursor))
        self.until(lambda: self.held() == 1)
        started = time.monotonic()
        self.post_events(token, (job_id, "started", STARTED))
        thread.join(10)
        self.assertLess(time.monotonic() - started, 5)
        self.assertEqual([event["type"] for event in result["reply"].data["events"]], ["started"])
        self.assertIn(" woke=local", [line for line in self.logs if line.startswith("hands_poll who=device")][-1])
        cursor = result["reply"].data["next"]
        thread, result = self.in_thread(lambda: self.call("GET", "/api/device/hands/events?after=%d&wait=20" % cursor))
        self.until(lambda: self.held() == 1)
        newer = self.ok("GET", "/api/device/hands/events?after=%d&wait=0" % cursor)
        thread.join(10)
        self.assertEqual((result["reply"].status, result["reply"].data["events"], result["reply"].data["next"]),
                         (200, [], cursor))
        self.assertEqual(newer["events"], [])
        self.assertTrue(any(" woke=replaced" in line for line in self.logs))
        self.until(lambda: self.held() == 0)
        down = self.ok("GET", "/api/bridge/inbox?after=0&wait=0", headers=bridge)["next"]
        thread, result = self.in_thread(lambda: self.call("GET", "/api/bridge/inbox?after=%d&wait=25" % down,
                                                          headers=bridge))
        self.until(lambda: self.held() == 1)
        second = self.create(kind="errand").data["job"]["jobId"]
        thread.join(10)
        self.assertEqual([(event["type"], event["jobId"]) for event in result["reply"].data["events"]], [("job", second)])
        self.assertEqual(self.call("GET", "/api/device/hands/events?after=0&wait=21").code, "invalid_request")
        self.assertEqual(self.call("GET", "/api/bridge/inbox?after=0&wait=26", headers=bridge).code, "invalid_request")
        self.assertEqual(self.call("GET", "/api/device/hands/events?after=0&wait=20&x=1").code, "invalid_request")

    def test_hands_waits_take_their_own_slots(self):
        """Design 3.1 and 3.8: the lane's long-polls wait on the server's own 8 hands slots, never _pair_wait_slots.
        With none free the poll answers at once, empty, with retryAfterMs 1000."""
        slots = self.server._hands_wait_slots
        taken = [slots.acquire(blocking=False) for _ in range(SLOTS)]
        self.assertTrue(all(taken))
        try:
            started = time.monotonic()
            page = self.ok("GET", "/api/device/hands/events?after=0&wait=20")
            self.assertLess(time.monotonic() - started, 5)
            self.assertEqual((page["events"], page["retryAfterMs"]), ([], HandsLimits.BUSY_RETRY_MS))
            self.assertIn(" woke=busy", self.logs[-1])
        finally:
            for _ in taken:
                slots.release()
        thread, result = self.in_thread(lambda: self.call("GET", "/api/device/hands/events?after=0&wait=20"))
        self.until(lambda: self.held() == 1)
        pair_slots = [self.server._pair_wait_slots.acquire(blocking=False) for _ in range(8)]
        for acquired in pair_slots:
            if acquired:
                self.server._pair_wait_slots.release()
        self.assertTrue(all(pair_slots), "a hands poll holds no pairing slot")
        self.ok("GET", "/api/device/hands/events?after=0&wait=0")
        thread.join(10)
        self.assertEqual(result["reply"].data["events"], [])
        self.until(lambda: self.held() == 0)

    def test_abandoned_poll_frees_its_slot(self):
        """A poll whose phone went away ends (woke=gone) and frees its slot, through the request's peer check."""
        self.server.hands = HandsStore(LocalHandsBackend(), clock=lambda: self.now[0],
                                       wait=lambda condition, timeout: condition.wait(min(timeout, 0.02)),
                                       slots=self.server._hands_wait_slots)
        client = socket.create_connection(("127.0.0.1", self.server.server_port), timeout=10)
        request = ["GET /api/device/hands/events?after=0&wait=20 HTTP/1.1", "Host: 127.0.0.1:%d" % self.server.server_port,
                   "X-Aster-Device: " + self.token]
        client.sendall(("\r\n".join(request) + "\r\n\r\n").encode("ascii"))
        self.hands_calls += 1
        self.until(lambda: self.held() == 1)
        client.close()
        self.until(lambda: self.held() == 0)
        self.until(lambda: any(" woke=gone" in line for line in self.logs))

    def test_store_failures_are_plain_errors(self):
        """A cloud failure inside the lane is 503 connection_unavailable with the lane's message; anything unexpected is
        500 internal_error with a fixed message. Neither carries what went wrong. On a 503 from the Firestore backend
        the log line adds only the class name of the error it replaced (cause=), never its message, so a store bug
        inside a transaction (cause=KeyError) is told apart from an outage."""
        class Unavailable(LocalHandsBackend):   # what FirestoreHandsBackend raises for any cloud error
            def head(self, ws):
                raise pairing.HandsError(503, "connection_unavailable")

            def transact(self, callback):
                raise pairing.HandsError(503, "connection_unavailable")

        class Broken(LocalHandsBackend):
            def head(self, ws):
                raise RuntimeError("projects/secret-project/databases request id 1234")

        self.server.hands = HandsStore(Unavailable(), clock=lambda: self.now[0], slots=self.server._hands_wait_slots)
        for method, path, body in (("POST", "/api/device/hands/resume", {"clientId": cid()}),
                                   ("GET", "/api/device/hands/status", None)):
            reply = self.call(method, path, body)
            self.assertEqual((reply.status, reply.code, reply.message), (503, "connection_unavailable",
                                                                        LANE_MESSAGES["connection_unavailable"]), path)
        self.assertTrue(self.logs[-1].startswith("hands_status status=503 code=connection_unavailable "))
        self.assertNotIn(" cause=", self.logs[-1], "a 503 that replaced no error names none")
        self.server.hands = HandsStore(Broken(), clock=lambda: self.now[0], slots=self.server._hands_wait_slots)
        reply = self.call("GET", "/api/device/hands/status")
        self.assertEqual((reply.status, reply.code), (500, "internal_error"))
        self.assertNotIn("secret-project", json.dumps(reply.data) + "\n".join(self.logs))
        self.assertTrue(self.logs[-1].startswith("hands_status status=500 code=internal_error "))
        # The Firestore backend over the fake: an outage (the fake raises RuntimeError with project metadata in its
        # message), on a device route and on a bridge route, then a store bug inside a create's transaction.
        db = MemFirestore()
        cloud = HandsStore(FirestoreHandsBackend(db, "aster-runtime-hands", db.transactional), clock=lambda: self.now[0],
                           slots=self.server._hands_wait_slots)
        self.server.hands = cloud
        db.fail = {"get"}
        for method, path, headers, line in (
                ("GET", "/api/device/hands/status", self.device, "hands_status status=503 code=connection_unavailable "
                                                                 "cause=RuntimeError ms="),
                ("GET", "/api/bridge/inbox?after=0&wait=0", self.bridge_headers(new_token()[0]),
                 "hands_poll who=bridge status=503 code=connection_unavailable cause=RuntimeError ms=")):
            reply = self.call(method, path, headers=headers)
            self.assertEqual((reply.status, reply.code, reply.message), (503, "connection_unavailable",
                                                                        LANE_MESSAGES["connection_unavailable"]), path)
            self.assertRegex(self.logs[-1], r"\A%s\d+\Z" % re.escape(line))
        db.fail = set()
        cloud._new_head = lambda now: {}["no head"]   # a store bug, inside the transaction that creates the workspace
        reply = self.call("POST", "/api/device/hands/jobs", example("create", 0)["body"])
        self.assertEqual((reply.status, reply.code), (503, "connection_unavailable"))
        self.assertRegex(self.logs[-1], r"\Ahands_job status=503 code=connection_unavailable cause=KeyError kind=prices ms=\d+\Z")
        self.assertNotIn("secret-project", json.dumps(reply.data) + "\n".join(self.logs))
        self.assertNotIn("no head", "\n".join(self.logs))

    def test_logs_have_no_text(self):
        """Design 3.12: one line per call, with the route, status, code, counts and ms only, every value a whole
        number or a word from a fixed set. A synthetic day over HTTP (pairing, heartbeats, a job with a question, a
        confirm, a log line and a result, steer, cancel, stop and resume, refusals) leaves no request, label,
        understood or heard words, step, found line, option, preview, target, result, URL, warning, id, code, word or
        token in any line."""
        token, bridge_id = self.pair_bridge()
        bridge = self.bridge_headers(token)
        self.ok("POST", "/api/bridge/heartbeat", {**deepcopy(HEARTBEAT), "warnings": ["Chrome profile locked by Zed"]},
                bridge)
        body = example("create", 0)["body"]
        body.update(label="Flights Zanzibar", understood="LON → ZNZ · Qux 9 Nov", heard=["fly me to zanzibar quickly"],
                    request="Find the cheapest flight from London to Zanzibar on Monday 9 November for Quentin.")
        job_id = self.ok("POST", "/api/device/hands/jobs", body, status=201)["job"]["jobId"]
        self.ok("GET", "/api/bridge/inbox?after=0&wait=0", headers=bridge)
        question = {"ref": "q_" + secrets.token_hex(6), "header": "Airportz", "question": "Which Zanzibar airports?",
                    "options": ["Quayside only", "Any Zed"], "multi": False, "other": True,
                    "expiresAt": pairing.rfc3339_ms(int((self.now[0] + 900) * 1000))}
        self.post_events(token, (job_id, "started", {"runtime": "openclaw", "sessionLabel": "Aster · Zanzibar run"}),
                         (job_id, "progress", {"step": "Quokka Flights · reading", "found": ["£71 Quokka Air 06:05"],
                                               "slot": "running"}),
                         (job_id, "question", question))
        self.ok("POST", "/api/device/hands/decide", {"jobId": job_id, "ref": question["ref"], "kind": "question",
                                                     "choice": None, "text": "within two miles of Quayside",
                                                     "source": "voice", "clientId": cid()})
        confirm = {"ref": "c_" + secrets.token_hex(6), "verb": "send", "title": "Send Zoltan?", "target": "Zoltan Quill",
                   "recipients": ["Zoltan Quill"], "preview": "Running late, Zoltan!", "risk": "external",
                   "source": "ask_user", "expiresAt": pairing.rfc3339_ms(int((self.now[0] + 120) * 1000))}
        self.post_events(token, (job_id, "resolved", {"ref": question["ref"], "outcome": "answered", "by": "aster"}),
                         (job_id, "confirm", confirm))
        self.ok("POST", "/api/device/hands/decide", {"jobId": job_id, "ref": confirm["ref"], "kind": "confirm",
                                                     "decision": "approve", "source": "lens", "shownMs": 2400,
                                                     "clientId": cid()})
        result = {**deepcopy(RESULT), "hero": "£71", "label": "Quokka Air · Mon 9 Nov 06:05",
                  "summary": "Quokka Air at 06:05 is the cheapest at £71.",
                  "sources": [{"name": "Quokka Fares", "url": "https://quokka.example/zanzibar"}]}
        self.post_events(token, (job_id, "resolved", {"ref": confirm["ref"], "outcome": "approved", "by": "aster"}),
                         (job_id, "log", {"text": "Opened quokka.example/zanzibar"}), (job_id, "result", result))
        self.ok("GET", "/api/device/hands/events?after=0&wait=0")
        self.ok("GET", "/api/device/hands/jobs?open=0")
        self.ok("GET", "/api/device/hands/status")
        self.ok("GET", "/api/device/hands/bridges")
        self.assertEqual(self.call("POST", "/api/device/hands/steer", {"jobId": job_id, "text": "also check Quedlinburg",
                                                                       "extend": True, "clientId": cid()}).code,
                         "job_closed")
        self.assertEqual(self.call("POST", "/api/device/hands/cancel", {"jobId": job_id, "clientId": cid()}).code,
                         "job_closed")
        self.ok("POST", "/api/device/hands/stop_all", {"clientId": cid(), "source": "voice"})
        self.ok("POST", "/api/device/hands/resume", {"clientId": cid()})
        self.assertEqual(self.call("POST", "/api/device/hands/jobs", {"request": "Zanzibar secret plan"}).code,
                         "invalid_request")
        self.assertEqual(self.call("GET", "/api/device/hands/status",
                                   headers={**self.device, "Sec-Fetch-Mode": "cors"}).code, "native_only")
        self.assertEqual(self.call("POST", "/api/bridge/heartbeat", deepcopy(HEARTBEAT),
                                   self.bridge_headers(new_token()[0])).code, "bridge_unknown")
        mine, mine_hash = new_token()
        code = self.ok("POST", "/api/bridge/pair/start", {"name": "zanzibar-box", "runtime": "standin",
                                                           "version": "1.0.0", "tokenHash": mine_hash}, self.public)["code"]
        claimed = self.ok("POST", "/api/device/hands/pair/claim", {"code": code})
        self.ok("POST", "/api/device/hands/pair/approve", {"code": code, "approve": False})
        self.ok("POST", "/api/bridge/pair/poll", {"code": code}, self.bridge_headers(mine))
        self.ok("POST", "/api/device/hands/bridges/revoke", {"bridgeId": bridge_id})
        self.assertEqual(len(self.logs), self.hands_calls, "one line per call")
        secret_words = ["Zanzibar", "zanzibar", "Quentin", "Quayside", "Quokka", "quokka", "Zoltan", "Quedlinburg",
                        "Zed", "Airportz", "£", "06:05", "https", "Chrome", "LON", "ZNZ", "Flights", "Running late",
                        token, pairing._hash(token), mine, mine_hash, bridge_id, job_id, question["ref"], confirm["ref"],
                        code, claimed["words"], self.token, pairing._hash(self.token)]
        text = "\n".join(self.logs)
        for word in secret_words:
            self.assertNotIn(word, text)
        words = {"ok", "device", "bridge", "start", "claim", "approve", "poll", "prices", "lookup", "errand", "other",
                 "online", "offline", "never", "question", "confirm", "deny", "choice", "text", "lens", "band", "phone",
                 "voice", "voice_tool", "queued", "running", "needs_you", "stalled", "cancelling", "stopping", "done",
                 "failed", "cancelled", "stopped", "pending", "approved", "declined", "expired", "now", "busy",
                 "timeout", "replaced", "gone", "local", "reread", "up", "down", "incompatible", "rolled_back",
                 "rolled_back_bridge", "-", "internal_error"} | set(LANE_MESSAGES) | {"device_disconnected"}
        types = r"(?:started|progress|question|confirm|resolved|result|failed|cancelled|notice|log|other):\d+"
        for line in self.logs:
            name, *pairs = line.split(" ")
            self.assertRegex(name, r"\Ahands_(status|jobs|poll|bridges|job|decide|steer|cancel|stop_all|resume|pair"
                                   r"|revoke|events|heartbeat)\Z", line)
            keys = [pair.split("=", 1)[0] for pair in pairs]
            self.assertIn("status", keys, line)
            self.assertIn("code", keys, line)
            self.assertIn("ms", keys, line)
            for pair in pairs:
                key, _, value = pair.partition("=")
                self.assertRegex(key, r"\A[a-z_]{1,16}\Z", line)
                if key == "types":
                    self.assertRegex(value, r"\A%s(?:,%s)*\Z" % (types, types), line)
                else:
                    self.assertTrue(re.fullmatch(r"\d{1,9}", value) or value in words, (line, value))


def beat_with(case, token, server=None):
    return case.call("POST", "/api/bridge/heartbeat", deepcopy(HEARTBEAT), case.bridge_headers(token, server), server)


class HostedHandsRouteTests(HandsHTTPCase):
    """Hosted mode: the run.app host, the companion's Origin, and (in one test) the hosted relay on MemFirestore."""
    HOSTED = True

    def test_hands_device_routes_skip_shared_pair_bucket(self):
        """Design 3.1: a burst of hands calls, phone and bridge, refused or not, never touches the shared 360-a-minute
        pairing bucket that voice/call and the companion polls use (accept_public_pair_request), so it can never make
        that bucket refuse them."""
        used = []
        shared = self.server.accept_public_pair_request
        self.server.accept_public_pair_request = lambda: used.append(1) or shared()
        token, bridge_id = self.online()
        bridge = self.bridge_headers(token)
        for _ in range(RATES["readsPerMinute"] + 5):
            self.call("GET", "/api/device/hands/status")
        for _ in range(RATES["heartbeatsPerMinute"] + 5):
            self.call("POST", "/api/bridge/heartbeat", deepcopy(HEARTBEAT), bridge)
        self.call("POST", "/api/device/hands/jobs", example("create", 0)["body"])
        self.call("GET", "/api/device/hands/events?after=0&wait=0")
        self.call("GET", "/api/bridge/inbox?after=0&wait=0", headers=bridge)
        self.call("POST", "/api/device/hands/stop_all", {"clientId": cid(), "source": "phone"})
        self.call("POST", "/api/device/hands/bridges/revoke", {"bridgeId": bridge_id})
        self.assertEqual(self.call("GET", "/api/device/hands/status").code, "hands_rate_limited")
        self.assertEqual(used, [])
        self.assertEqual(len(self.server._public_pair_times), 0)
        self.assertTrue(shared(), "voice/call's bucket still admits")

    def test_bridge_post_with_companion_origin_passes_guard(self):
        """WIRE section 5 and design 3.9: no _guard change. The bridge sends the companion's allowed Origin, and the
        hands POST paths skip the companion-token check (else hosted mode would answer 401 auth_required), so pair start
        and every token route reach the lane. A POST without Origin, or with another one, is still 403 invalid_origin;
        a cross-site fetch is still refused; any other POST keeps the companion-token check."""
        token, _ = self.online()
        bridge = self.bridge_headers(token)
        self.assertEqual(self.call("POST", "/api/bridge/heartbeat", deepcopy(HEARTBEAT), bridge).status, 200)
        start = {"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0", "tokenHash": new_token()[1]}
        self.assertEqual(self.call("POST", "/api/bridge/pair/start", start, self.public).status, 200)
        self.assertEqual(self.call("POST", "/api/device/hands/jobs", example("create", 0)["body"]).status, 201)
        no_origin = {name: value for name, value in bridge.items() if name != "Origin"}
        for headers in (no_origin, {**bridge, "Origin": "https://other.example"}):
            for path in sorted(HANDS_BRIDGE_POSTS):
                reply = self.call("POST", path, {}, headers)
                self.assertEqual((reply.status, reply.code), (403, "invalid_origin"), path)
        for path in sorted(HANDS_DEVICE_POSTS):
            reply = self.call("POST", path, {}, {name: value for name, value in self.device.items() if name != "Origin"})
            self.assertEqual((reply.status, reply.code), (403, "invalid_origin"), path)
        self.assertEqual(self.call("GET", "/api/bridge/inbox?after=0&wait=0", headers=no_origin).status, 200,
                         "a GET needs no Origin")
        self.assertEqual(self.call("GET", "/api/device/hands/status",
                                   headers={**self.device, "Sec-Fetch-Site": "cross-site"}).code, "invalid_origin")
        self.assertEqual(self.call("POST", "/api/ask", {}, self.device).code, "device_scope")
        self.assertEqual(self.call("POST", "/api/bridge/nope", {}, bridge).code, "auth_required")
        self.assertEqual(self.call("GET", "/api/device/hands/status", headers={**self.device, "Host": "other.run.app"}).code,
                         "invalid_host")

    def test_hosted_lane_runs_on_the_relays_firestore(self):
        """The hosted wiring end to end: the relay's Firestore client makes the lane's backend (make_hands_backend) in
        <ns>-hands, never inside pairing-v1, and the routes run on it over HTTP."""
        db = MemFirestore()
        relay = FirestorePairingRelay(client=db, transaction_runner=db.transactional, clock=lambda: self.now[0])
        server = self.boot(relay=relay)
        self.assertIsInstance(server.hands.backend, FirestoreHandsBackend)
        relay.attach(self.owner)
        device = {**self.headers_for(server), "X-Aster-Device": self.device_token(relay=relay)}
        self.assertEqual(self.ok("GET", "/api/device/hands/status", headers=device, server=server)["machine"]["state"],
                         "never")
        before = deepcopy(db.data["aster-runtime/pairing-v1"])
        token, _ = self.online(device, server)
        job = self.ok("POST", "/api/device/hands/jobs", example("create", 0)["body"], device, server, status=201)["job"]
        inbox = self.ok("GET", "/api/bridge/inbox?after=0&wait=0", headers=self.bridge_headers(token, server),
                        server=server)
        self.assertEqual([event["jobId"] for event in inbox["events"]], [job["jobId"]])
        self.assertTrue(any(path.startswith("aster-runtime-hands/") and path.endswith("/jobs/" + job["jobId"])
                            for path in db.data))
        self.assertEqual(db.data["aster-runtime/pairing-v1"], before, "the relay document is untouched by the lane")
        with lane_env("off"):
            self.assertIsNone(make_hands_store(relay, os.environ))

    def test_hosted_lane_unset_is_404_everywhere_and_touches_nothing(self):
        """The deploy as it ships (WIRE section 1, DEPLOY_NEXT's first check): Cloud Run's hosted mode on the Firestore
        relay with ASTER_HANDS_LANE unset. Every hands route, phone and bridge, with the companion's Origin and a device
        header, a bridge token or neither, answers 404 not_found with the lane's message and logs one line, the route's
        name with status=404 code=not_found and ms only. No store is made, and the database is exactly as before."""
        db = MemFirestore()
        relay = FirestorePairingRelay(client=db, transaction_runner=db.transactional, clock=lambda: self.now[0])
        server = self.boot(lane=None, relay=relay)
        self.assertIsNone(server.hands)
        relay.attach(self.owner)
        public = self.headers_for(server)
        variants = ({**public, "X-Aster-Device": self.device_token(relay=relay)},
                    {**public, "X-Aster-Bridge": new_token()[0]}, public)
        before, logged = deepcopy(db.data), len(self.logs)
        for method, path in DEVICE_ROUTES + BRIDGE_ROUTES:
            for headers in variants:
                reply = self.call(method, target(path), {} if method == "POST" else None, headers, server)
                self.assertEqual((reply.status, reply.code, reply.message),
                                 (404, "not_found", LANE_MESSAGES["not_found"]), (method, path))
        self.assertEqual(len(DEVICE_ROUTES + BRIDGE_ROUTES), 18)
        lines = self.logs[logged:]
        self.assertEqual(len(lines), 18 * len(variants))
        for line in lines:
            self.assertRegex(line, r"^hands_[a-z_]+( (who|phase)=[a-z]+)? status=404 code=not_found ms=\d+$")
        self.assertEqual(db.data, before, "a lane that is off writes nothing")
        self.assertFalse([path for path in db.data if path.startswith("aster-runtime-hands")])


class HandsWiringTests(unittest.TestCase):
    """The two small seams server.py uses: the store waits on the server's slots, and the routes resolve bridge tokens
    through the server's cached lookup."""

    def test_make_hands_store_waits_on_the_given_slots(self):
        slots = threading.BoundedSemaphore(SLOTS)
        store = make_hands_store(PairingRelay(clock=lambda: T0), {"ASTER_HANDS_LANE": "on"}, slots=slots)
        held = [slots.acquire(blocking=False) for _ in range(SLOTS)]
        try:
            page = store.wait_up("a" * 64, 0, 20, info={})
        finally:
            for _ in held:
                slots.release()
        self.assertEqual((page["events"], page["retryAfterMs"]), ([], HandsLimits.BUSY_RETRY_MS))
        self.assertIsNone(make_hands_store(PairingRelay(), {}, slots=slots))
        own = make_hands_store(PairingRelay(clock=lambda: T0), {"ASTER_HANDS_LANE": "on"})
        self.assertEqual(own.wait_up("a" * 64, 0, 0)["retryAfterMs"], None, "without slots it keeps its own")

    def test_routes_resolve_bridge_tokens_through_the_given_lookup(self):
        store = HandsStore(LocalHandsBackend(), clock=lambda: T0, monotonic=lambda: 0.0)
        token, token_hash = new_token()
        code = store.pair_start({"name": "aster-machine", "runtime": "openclaw", "version": "1.0.0",
                                 "tokenHash": token_hash})["code"]
        store.pair_claim("a" * 64, {"code": code})
        store.pair_approve("a" * 64, {"code": code, "approve": True})
        seen = []
        routes = HandsRoutes(store, bridge_lookup=lambda value: seen.append(value) or store.bridge_for_token(value))
        self.assertEqual(routes.bridge("POST", "/api/bridge/pair/poll", token, {"code": code})[0], 200)
        self.assertEqual(seen, [], "pair poll compares the token with the pairing itself")
        self.assertEqual(routes.bridge("POST", "/api/bridge/heartbeat", token, deepcopy(HEARTBEAT))[0], 200)
        self.assertEqual(routes.bridge("GET", "/api/bridge/inbox", token, query="after=0&wait=0", info={})[0], 200)
        self.assertEqual(routes.bridge("POST", "/api/bridge/events", token, {"events": []})[0], 200)
        self.assertEqual(seen, [token] * 3)
        self.assertEqual(HandsRoutes(store).bridge("POST", "/api/bridge/heartbeat", token, deepcopy(HEARTBEAT))[0], 200)
        refused = HandsRoutes(store, bridge_lookup=lambda value: pairing._hands_fail(401, "bridge_revoked"))
        self.assertEqual(refused.bridge("POST", "/api/bridge/heartbeat", token, deepcopy(HEARTBEAT))[1]["error"]["code"],
                         "bridge_revoked")


if __name__ == "__main__":
    unittest.main()
