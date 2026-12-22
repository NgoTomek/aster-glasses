import http.client
import json
import gzip
import hashlib
import secrets
import threading
import unittest
from unittest.mock import Mock

from server import AsterServer, ROOT


class PairingHTTPTests(unittest.TestCase):
    def setUp(self):
        self.backend = Mock()
        self.server = AsterServer(ROOT, 0, self.backend)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.origin = f"http://127.0.0.1:{self.server.server_port}"
        self.owner = secrets.token_urlsafe(32)
        self.public = {"Origin": self.origin, "Content-Type": "application/json"}
        self.owner_headers = {**self.public, "X-Aster-Token": self.server.token, "X-Aster-Owner": self.owner}
        self.display = {"label": "What do you need?", "kind": "home", "copy": "", "selectLabel": "Next steps",
                        "choices": [{"label": "Next steps", "description": "Your reviewed commitments."}],
                        "selectedIndex": 0, "page": 0, "total": 1}

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(2)

    def request(self, method, path, payload=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
        body = json.dumps(payload).encode() if payload is not None else None
        connection.request(method, path, body=body, headers=headers or {})
        response = connection.getresponse()
        status, response_headers, raw = response.status, dict(response.getheaders()), response.read()
        connection.close()
        data = json.loads(raw) if "application/json" in response_headers.get("Content-Type", "") else raw
        return status, response_headers, data

    def pair(self):
        status, _, started = self.request("POST", "/api/pair/start", {}, self.public)
        self.assertEqual(status, 200)
        status, _, registered = self.request("POST", "/api/pair/owner", {"display": self.display}, self.owner_headers)
        self.assertEqual(status, 200)
        status, _, claimed = self.request("POST", "/api/pair/claim", {"code": started["code"]}, self.owner_headers)
        self.assertEqual(status, 200)
        status, _, paired = self.request("POST", "/api/pair/poll", {"secret": started["secret"]}, self.public)
        self.assertEqual(status, 200)
        self.assertEqual(paired['status'], 'awaitingApproval')
        self.assertNotIn('deviceToken', paired)
        status, _, paired = self.request('POST', '/api/pair/approve', {'secret': started['secret'], 'approved': True}, self.public)
        self.assertEqual(status, 200)
        self.device = {**self.public, "X-Aster-Device": paired["deviceToken"]}
        return registered, paired

    def test_pair_approval_requires_origin_and_explicit_boolean(self):
        _, _, started = self.request('POST', '/api/pair/start', {}, self.public)
        self.assertEqual(started['expiresIn'], 60)
        self.request('POST', '/api/pair/owner', {'display': self.display}, self.owner_headers)
        self.request('POST', '/api/pair/claim', {'code': started['code']}, self.owner_headers)
        self.assertEqual(self.request('POST', '/api/pair/approve', {'secret': started['secret'], 'approved': True}, {'Content-Type':'application/json'})[0], 403)
        self.assertEqual(self.request('POST', '/api/pair/approve', {'secret': started['secret'], 'approved': 'yes'}, self.public)[0], 400)
        _, _, rejected = self.request('POST', '/api/pair/approve', {'secret': started['secret'], 'approved': False}, self.public)
        self.assertEqual(rejected['status'], 'rejected')
        self.assertNotIn('deviceToken', rejected)
        self.assertEqual(self.request('POST', '/api/pair/approve', {'secret': started['secret'], 'approved': True}, self.public)[0], 410)

    def test_compressed_responses_and_content_versioned_assets(self):
        _, _, started = self.request('POST', '/api/pair/start', {}, self.public)
        self.request('POST', '/api/pair/owner', {'display': {**self.display, 'copy':'Long reviewed context. '*20}}, self.owner_headers)
        self.request('POST', '/api/pair/claim', {'code': started['code']}, self.owner_headers)
        _, _, paired = self.request('POST', '/api/pair/approve', {'secret': started['secret'], 'approved':True}, self.public)
        connection=http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=3)
        connection.request('GET','/api/device/state',headers={'X-Aster-Device':paired['deviceToken'],'Accept-Encoding':'gzip'})
        response=connection.getresponse(); body=response.read()
        self.assertEqual(response.getheader('Content-Encoding'), 'gzip')
        self.assertEqual(json.loads(gzip.decompress(body))['display']['copy'], 'Long reviewed context. '*20)
        connection.close()
        path='/glasses.css'; digest=hashlib.sha256((ROOT/'glasses.css').read_bytes()).hexdigest()[:16]
        status, headers, _=self.request('GET',path+'?v='+digest)
        self.assertEqual(status,200);self.assertIn('immutable', headers['Cache-Control'])
        self.assertEqual(self.request('GET',path,headers={'If-None-Match':headers['ETag']})[0],304)
        self.assertEqual(self.request('GET',path+'?v=outdated')[1]['Cache-Control'],'no-cache')

    def test_code_pairing_controls_and_ack_are_scoped_and_make_no_provider_call(self):
        _, paired = self.pair()
        status, _, state = self.request("GET", "/api/device/state", headers=self.device)
        self.assertEqual(status, 200)
        self.assertEqual(state["status"], "connected")
        self.assertEqual(state["display"]["choices"][0]["label"], "Next steps")
        self.assertNotIn("token", state)
        command = {"command": "select", "version": state["version"], "commandId": "command-test-1"}
        self.assertEqual(self.request("POST", "/api/device/command", command, self.device)[0], 200)
        status, _, delivered = self.request("GET", "/api/pair/commands?wait=0", headers=self.owner_headers)
        self.assertEqual(status, 200)
        self.assertEqual(delivered["commands"][0]["commandId"], command["commandId"])
        self.assertEqual(self.request("GET", "/api/pair/commands", headers=self.owner_headers)[2]["commands"], [])
        updated = {**self.display, "label": "Reviewed action", "copy": "Sketch controls", "choices": []}
        status, _, ack = self.request("POST", "/api/pair/ack", {"commandId": command["commandId"], "display": updated,
                                    "result": "applied", "version": state["version"]}, self.owner_headers)
        self.assertEqual(status, 200)
        state = self.request("GET", "/api/device/state", headers=self.device)[2]
        self.assertEqual(state["display"]["copy"], "Sketch controls")
        self.assertEqual(state["commandStatus"], {"commandId": command["commandId"], "status": "complete"})
        self.assertEqual(self.request("POST", "/api/device/command", command, self.device)[0], 200)
        self.backend.ask.assert_not_called()
        self.backend.stream_ask.assert_not_called()

    def test_public_pairing_requires_same_origin_and_owner_mutations_require_both_credentials(self):
        for headers in [{}, {**self.public, "Origin": "https://other.invalid"}, {**self.public, "Sec-Fetch-Site": "cross-site"}]:
            self.assertEqual(self.request("POST", "/api/pair/start", {}, headers)[0], 403)
        self.assertEqual(self.request("POST", "/api/pair/owner", {"display": self.display}, self.public)[0], 403)
        self.assertEqual(self.request("POST", "/api/pair/owner", {"display": self.display}, {**self.public, "X-Aster-Token": self.server.token})[0], 403)
        self.assertEqual(self.request("GET", "/api/pair/commands", headers=self.public)[0], 403)

    def test_device_cannot_call_owner_or_paid_endpoints_even_with_companion_token(self):
        self.pair()
        headers = {**self.device, "X-Aster-Token": self.server.token, "X-Aster-Owner": self.owner}
        for path in ["/api/pair/owner", "/api/pair/publish", "/api/pair/claim", "/api/pair/revoke", "/api/ask", "/api/ask/stream", "/api/transcribe"]:
            self.assertEqual(self.request("POST", path, {}, headers)[0], 403, path)
        self.assertEqual(self.request("GET", "/api/pair/commands", headers=headers)[0], 403)
        self.backend.ask.assert_not_called()

    def test_stale_command_and_revoked_device_cannot_change_the_display(self):
        self.pair()
        state = self.request("GET", "/api/device/state", headers=self.device)[2]
        self.request("POST", "/api/pair/publish", {"display": {**self.display, "copy": "Updated"}, "version": state["version"]}, self.owner_headers)
        self.assertEqual(self.request("POST", "/api/device/command", {"command": "select", "version": state["version"], "commandId": "old-command"}, self.device)[0], 409)
        self.assertEqual(self.request("POST", "/api/pair/revoke", {}, self.owner_headers)[0], 200)
        self.assertEqual(self.request("GET", "/api/device/state", headers=self.device)[0], 401)
        self.assertEqual(self.request("POST", "/api/device/command", {"command": "select", "version": state["version"], "commandId": "revoked-command"}, self.device)[0], 401)

    def test_pairing_payload_and_waits_are_bounded_and_do_not_echo_credentials(self):
        self.assertEqual(self.request("POST", "/api/pair/start", [], self.public)[0], 400)
        self.assertEqual(self.request("POST", "/api/pair/start", {}, {**self.public, "Content-Type": "text/plain"})[0], 415)
        self.assertEqual(self.request("POST", "/api/pair/poll", {"secret": "invalid-private-secret"}, self.public)[0], 400)
        status, _, data = self.request("GET", "/api/device/state?wait=999", headers=self.public)
        self.assertEqual(status, 400)
        self.assertNotIn("invalid-private-secret", json.dumps(data))

    def test_wearer_assets_are_public_but_server_and_pairing_source_are_private(self):
        for path in ["/glasses", "/glasses.html", "/glasses.css", "/glasses.js", "/glasses-core.js", "/pairing-client.js"]:
            status, headers, body = self.request("GET", path)
            self.assertEqual(status, 200, path)
            self.assertEqual(headers["Cache-Control"], "no-cache")
        for path in ["/pairing.py", "/server.py", "/.env.local"]:
            self.assertEqual(self.request("GET", path)[0], 404)


    # --- BIG_ROUND_PLAN section 2 (5): last seen, per-device revoke, names, owner saved notes -----------

    def assistant_pair(self, name=None):
        status, _, started = self.request("POST", "/api/pair/start", {}, self.public)
        self.request("POST", "/api/pair/owner", {"display": self.display}, self.owner_headers)
        self.request("POST", "/api/pair/claim", {"code": started["code"], "assistant": True}, self.owner_headers)
        body = {"secret": started["secret"], "approved": True}
        if name is not None:
            body["name"] = name
        status, _, paired = self.request("POST", "/api/pair/approve", body, self.public)
        self.assertEqual(status, 200)
        return paired

    def devices(self):
        return self.request("POST", "/api/pair/owner", {"display": self.display}, self.owner_headers)[2]["devices"]

    def test_owner_read_lists_last_seen_expiry_and_optional_name(self):
        paired = self.assistant_pair(name="Kitchen glasses")
        (device,) = self.devices()
        self.assertEqual(device["id"], paired["deviceId"])
        self.assertEqual(device["name"], "Kitchen glasses")
        self.assertEqual(device["lastSeen"], device["pairedAt"])
        self.assertAlmostEqual(device["expiresAt"] - device["lastSeen"], 30 * 86400)
        self.assertNotIn("deviceToken", json.dumps(device))
        # The paired receipt is unchanged by a name.
        self.assertEqual(set(paired), {"status", "deviceToken", "deviceId", "sessionId", "assistant"})
        status, _, error = self.request("POST", "/api/pair/approve", {"secret": "x" * 43, "approved": True, "name": "x" * 41}, self.public)
        self.assertEqual((status, error["error"]["code"]), (400, "invalid_device_name"))

    def test_rename_route_is_owner_only(self):
        paired = self.assistant_pair()
        status, _, renamed = self.request("POST", "/api/pair/device/name", {"id": paired["deviceId"], "name": "Mine"}, self.owner_headers)
        self.assertEqual((status, renamed["device"]["name"]), (200, "Mine"))
        self.assertEqual(self.devices()[0]["name"], "Mine")
        device = {**self.public, "X-Aster-Device": paired["deviceToken"]}
        self.assertEqual(self.request("POST", "/api/pair/device/name", {"id": paired["deviceId"], "name": "X"}, device)[0], 403)
        self.assertEqual(self.request("POST", "/api/pair/device/name", {"id": paired["deviceId"], "name": "X"}, self.public)[0], 403)
        self.assertEqual(self.request("POST", "/api/pair/device/name", {"id": paired["deviceId"]}, self.owner_headers)[0], 400)
        self.assertEqual(self.request("POST", "/api/pair/device/name", {"id": "unknown-device-1", "name": "X"}, self.owner_headers)[0], 404)

    def test_revoke_one_device_by_id_keeps_the_other(self):
        first = self.assistant_pair()
        second = self.assistant_pair()
        status, _, revoked = self.request("POST", "/api/pair/revoke", {"id": first["deviceId"]}, self.owner_headers)
        self.assertEqual((status, revoked["revoked"]), (200, 1))
        self.assertEqual([item["id"] for item in self.devices()], [second["deviceId"]])
        self.assertEqual(self.request("GET", "/api/device/state", headers={**self.public, "X-Aster-Device": first["deviceToken"]})[0], 401)
        self.assertEqual(self.request("GET", "/api/device/state", headers={**self.public, "X-Aster-Device": second["deviceToken"]})[0], 200)
        status, _, error = self.request("POST", "/api/pair/revoke", {"id": first["deviceId"]}, self.owner_headers)
        self.assertEqual((status, error["error"]["code"]), (404, "device_unknown"))
        self.assertEqual(self.request("POST", "/api/pair/revoke", {"id": 7}, self.owner_headers)[0], 400)
        # Without an id every device goes, as before.
        self.assertEqual(self.request("POST", "/api/pair/revoke", {}, self.owner_headers)[2]["revoked"], 1)

    def save_notes(self, paired, count):
        device = {**self.public, "X-Aster-Device": paired["deviceToken"]}
        ids = []
        for n in range(count):
            identifier = f"7f8a3b8e-2c1d-4d5e-9f6a-0b1c2d3e4f5{n}"
            status, _, _ = self.request("POST", "/api/device/assistant/save",
                                        {"requestId": identifier, "title": f"Note {n}", "text": f"Text {n}"}, device)
            self.assertEqual(status, 200)
            ids.append(identifier)
        return device, ids

    def test_owner_saved_notes_routes(self):
        paired = self.assistant_pair()
        device, ids = self.save_notes(paired, 2)
        status, headers, listed = self.request("GET", "/api/pair/saved", headers=self.owner_headers)
        self.assertEqual(status, 200)
        self.assertEqual(headers["Cache-Control"], "no-store")
        self.assertEqual(listed["limit"], 5)
        self.assertEqual([note["id"] for note in listed["saved"]], ids)
        self.assertTrue(all(isinstance(note["savedAt"], (int, float)) for note in listed["saved"]))
        status, _, deleted = self.request("POST", "/api/pair/saved/delete", {"id": ids[0]}, self.owner_headers)
        self.assertEqual((status, [note["id"] for note in deleted["saved"]]), (200, [ids[1]]))
        self.assertEqual(deleted["limit"], 5)
        self.assertEqual(len(self.server.pairing.assistant(paired["deviceToken"])["saved"]), 1)
        status, _, restored = self.request("POST", "/api/pair/saved/restore", {"id": ids[0]}, self.owner_headers)
        self.assertEqual((status, sorted(note["id"] for note in restored["saved"])), (200, sorted(ids)))
        self.request("POST", "/api/pair/saved/delete", {"id": ids[0]}, self.owner_headers)
        self.request("POST", "/api/pair/saved/delete", {"id": ids[1]}, self.owner_headers)
        status, _, error = self.request("POST", "/api/pair/saved/restore", {"id": ids[0]}, self.owner_headers)
        self.assertEqual((status, error["error"]["code"]), (409, "undo_unavailable"))

    def test_owner_saved_notes_full_on_restore(self):
        paired = self.assistant_pair()
        device, ids = self.save_notes(paired, 5)
        self.request("POST", "/api/pair/saved/delete", {"id": ids[0]}, self.owner_headers)
        self.request("POST", "/api/device/assistant/save",
                     {"requestId": "8f8a3b8e-2c1d-4d5e-9f6a-0b1c2d3e4f50", "title": "New", "text": "x"}, device)
        status, _, error = self.request("POST", "/api/pair/saved/restore", {"id": ids[0]}, self.owner_headers)
        self.assertEqual(status, 409)
        self.assertIn(error["error"]["code"], {"undo_unavailable", "saved_notes_full"})

    def test_owner_saved_notes_scopes_are_refused_crosswise(self):
        paired = self.assistant_pair()
        device, ids = self.save_notes(paired, 1)
        # A device token never reaches the owner routes.
        for method, path, body in (("GET", "/api/pair/saved", None), ("POST", "/api/pair/saved/delete", {"id": ids[0]}),
                                   ("POST", "/api/pair/saved/restore", {"id": ids[0]})):
            status, _, error = self.request(method, path, body, {**device, "X-Aster-Token": self.server.token, "X-Aster-Owner": self.owner})
            self.assertEqual((status, error["error"]["code"]), (403, "owner_scope"), path)
            status, _, error = self.request(method, path, body, device)
            self.assertEqual((status, error["error"]["code"]), (403, "owner_scope"), path)
        # Owner headers never reach the device routes.
        status, _, error = self.request("POST", "/api/device/assistant/delete", {"id": ids[0]}, self.owner_headers)
        self.assertEqual((status, error["error"]["code"]), (403, "device_scope"))
        # No credentials, the wrong token, no Origin or a foreign Origin.
        self.assertEqual(self.request("GET", "/api/pair/saved", headers=self.public)[0], 403)
        self.assertEqual(self.request("GET", "/api/pair/saved", headers={**self.owner_headers, "X-Aster-Token": "x" * 43})[0], 403)
        no_origin = {key: value for key, value in self.owner_headers.items() if key != "Origin"}
        self.assertEqual(self.request("POST", "/api/pair/saved/delete", {"id": ids[0]}, no_origin)[0], 403)
        self.assertEqual(self.request("POST", "/api/pair/saved/delete", {"id": ids[0]}, {**self.owner_headers, "Origin": "https://evil.invalid"})[0], 403)
        self.assertEqual(self.request("POST", "/api/pair/saved/delete", {"id": ids[0]}, {**self.owner_headers, "Sec-Fetch-Site": "cross-site"})[0], 403)
        # Exact bodies only.
        for body in ({}, {"id": ids[0], "extra": 1}, [ids[0]], {"id": "not-a-uuid"}):
            self.assertEqual(self.request("POST", "/api/pair/saved/delete", body, self.owner_headers)[0], 400, body)
        self.assertEqual(self.request("POST", "/api/pair/saved/delete", {"id": ids[0]}, {**self.owner_headers, "Content-Type": "text/plain"})[0], 415)
        # Nothing was deleted by any refused call.
        self.assertEqual(len(self.request("GET", "/api/pair/saved", headers=self.owner_headers)[2]["saved"]), 1)
        self.backend.ask.assert_not_called()


if __name__ == "__main__":
    unittest.main()
