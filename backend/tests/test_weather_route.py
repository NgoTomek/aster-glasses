"""Build A device weather (docs/BUILD_A_PLAN.md D5, section 3.3.3; BACKLOG A8). Fake Open-Meteo only: no network."""
import email.message
import http.client
import io
import json
import secrets
import threading
import time
import unittest
import urllib.error
import urllib.parse

import ai_backend
from ai_backend import BackendError, Config, OpenAIBackend, validate_weather, weather_condition, weather_outlook
from pairing import PairingRelay
from server import AsterServer, WEATHER_PATH

GEO = "geocoding-api.open-meteo.com"
FORECAST = "api.open-meteo.com"
BODY = {"city": "Leeds", "country": "GB", "timezone": "Europe/London"}


def geocode(country="GB"):
    return {"results": [{"name": "Leeds", "latitude": 53.79648, "longitude": -1.54785, "country_code": country,
                         "timezone": "Europe/London"}]}


def forecast(temperature=14.26, code=3, hours=None):
    hours = hours or [("2026-10-01T13:00", 3, 10), ("2026-10-01T14:00", 3, 20), ("2026-10-01T15:00", 61, 70),
                      ("2026-10-01T16:00", 63, 80), ("2026-10-02T00:00", 0, 0)]
    return {"current": {"time": "2026-10-01T13:15", "temperature_2m": temperature, "weather_code": code},
            "hourly": {"time": [h[0] for h in hours], "weather_code": [h[1] for h in hours],
                       "precipitation_probability": [h[2] for h in hours]}}


class FakeResponse(io.BytesIO):
    def __init__(self, data):
        super().__init__(json.dumps(data).encode())
        self.headers = email.message.Message()


class OpenMeteo:
    def __init__(self):
        self.routes = {GEO: geocode(), FORECAST: forecast()}
        self.calls = []
        self.hang = threading.Event()
        self.hanging = False

    def open(self, request, timeout):
        self.calls.append(request)
        if self.hanging:
            self.hang.wait(5)
        outcome = self.routes[request.host]
        if isinstance(outcome, BaseException):
            raise outcome
        return FakeResponse(outcome)


class WeatherLogicTests(unittest.TestCase):
    def test_validation_is_an_exact_allowlist(self):
        self.assertEqual(validate_weather(BODY), BODY)
        self.assertEqual(validate_weather({**BODY, "city": "Saint-Étienne"})["city"], "Saint-Étienne")
        for bad in ({**BODY, "lat": 1}, {"city": "Leeds", "country": "GB"}, {**BODY, "city": ""},
                    {**BODY, "city": "x" * 81}, {**BODY, "city": " Leeds"}, {**BODY, "city": "Leeds<script>"},
                    {**BODY, "city": "12345"}, {**BODY, "country": "gb"}, {**BODY, "country": "GBR"},
                    {**BODY, "timezone": "Mars/Base"}, {**BODY, "timezone": 1}, None, []):
            with self.assertRaises(BackendError) as failure:
                validate_weather(bad)
            self.assertEqual((failure.exception.code, failure.exception.status), ("invalid_request", 400))

    def test_conditions_are_plain_words(self):
        self.assertEqual(weather_condition(0), "clear")
        self.assertEqual(weather_condition(61), "light rain")
        self.assertEqual(weather_condition(95), "thunderstorms")
        self.assertEqual(weather_condition(42), "unsettled")
        self.assertEqual(weather_condition("61"), "unsettled")

    def test_outlook_is_the_next_change_today(self):
        hourly = forecast()["hourly"]
        self.assertEqual(weather_outlook("2026-10-01T13:15", 3, hourly), "rain from 15:00")
        self.assertEqual(weather_outlook("2026-10-01T15:30", 61, hourly), None)  # wet now, wet till the end of today
        dry_later = {"time": ["2026-10-01T14:00", "2026-10-01T16:00"], "weather_code": [61, 2],
                     "precipitation_probability": [80, 5]}
        self.assertEqual(weather_outlook("2026-10-01T13:10", 63, dry_later), "dry from 16:00")
        unlikely = {"time": ["2026-10-01T15:00"], "weather_code": [61], "precipitation_probability": [20]}
        self.assertIsNone(weather_outlook("2026-10-01T13:10", 3, unlikely))  # a 20 % shower is not "rain from"
        snow = {"time": ["2026-10-01T18:00"], "weather_code": [73], "precipitation_probability": [90]}
        self.assertEqual(weather_outlook("2026-10-01T13:10", 1, snow), "snow from 18:00")
        self.assertIsNone(weather_outlook("2026-10-01T13:10", 1, {"time": "x"}))
        self.assertIsNone(weather_outlook(None, 1, hourly))


class WeatherBackendTests(unittest.TestCase):
    def setUp(self):
        self.meteo = OpenMeteo()
        self.backend = OpenAIBackend(Config(), self.meteo)  # no OpenAI key needed

    def test_reading_shape_and_fixed_hosts(self):
        before = int(time.time())
        result = self.backend.weather(BODY)
        self.assertEqual(set(result), {"tempC", "condition", "outlook", "observedAt"})
        self.assertEqual((result["tempC"], result["condition"], result["outlook"]), (14.3, "overcast", "rain from 15:00"))
        self.assertGreaterEqual(result["observedAt"], before)
        geo, cast = self.meteo.calls
        self.assertEqual(geo.get_method(), "GET")
        self.assertTrue(geo.full_url.startswith("https://geocoding-api.open-meteo.com/v1/search?"))
        self.assertEqual(urllib.parse.parse_qs(urllib.parse.urlsplit(geo.full_url).query),
                         {"name": ["Leeds"], "count": ["1"], "language": ["en"], "format": ["json"], "countryCode": ["GB"]})
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(cast.full_url).query)
        self.assertTrue(cast.full_url.startswith("https://api.open-meteo.com/v1/forecast?"))
        self.assertEqual(query["current"], ["temperature_2m,weather_code"])
        self.assertEqual(query["hourly"], ["precipitation_probability,weather_code"])
        self.assertEqual((query["forecast_days"], query["timezone"]), (["1"], ["Europe/London"]))
        self.assertEqual((query["latitude"], query["longitude"]), (["53.7965"], ["-1.5478"]))
        for request in (geo, cast):
            self.assertIsNone(request.get_header("Authorization"))

    def test_failures_are_weather_unavailable(self):
        cases = ({GEO: {"results": []}}, {GEO: geocode(country="FR")}, {GEO: {"results": [{"latitude": 999, "longitude": 0}]}},
                 {FORECAST: {"current": {"temperature_2m": "warm"}}}, {FORECAST: {"current": {"temperature_2m": 140}}},
                 {GEO: urllib.error.HTTPError("https://x", 500, "x", email.message.Message(), io.BytesIO(b"sk-leak"))},
                 {FORECAST: urllib.error.URLError("dns")})
        for override in cases:
            self.meteo.routes = {GEO: geocode(), FORECAST: forecast(), **override}
            with self.assertRaises(BackendError) as failure:
                self.backend.weather(BODY)
            self.assertEqual((failure.exception.code, failure.exception.status), ("weather_unavailable", 502))
            self.assertNotIn("leak", failure.exception.message)

    def test_slow_upstream_is_504_within_the_budget(self):
        self.meteo.hanging = True
        original = ai_backend.WEATHER_TIMEOUT_SECONDS
        ai_backend.WEATHER_TIMEOUT_SECONDS = 0.3
        try:
            started = time.monotonic()
            with self.assertRaises(BackendError) as failure:
                self.backend.weather(BODY)
            self.assertEqual((failure.exception.code, failure.exception.status), ("weather_unavailable", 504))
            self.assertLess(time.monotonic() - started, 2)
        finally:
            ai_backend.WEATHER_TIMEOUT_SECONDS = original
            self.meteo.hang.set()


class WeatherRouteTests(unittest.TestCase):
    def setUp(self):
        self.relay = PairingRelay(clock=lambda: 1000)
        self.meteo = OpenMeteo()
        self.server = AsterServer(port=0, backend=OpenAIBackend(Config(), self.meteo), hosted=True, pairing=self.relay,
                                  allowed_origins=["https://aster-fixture.web.app"], allowed_hosts=["backend.run.app"],
                                  owner_setup_code="a" * 43)
        self.logs = []
        self.server.voice_log = self.logs.append
        self.clock = [5000.0]
        self.server._hourly_clock = lambda: self.clock[0]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        owner = secrets.token_urlsafe(32)
        self.relay.attach(owner)
        self.tokens = []
        for assistant in (True, True, False):
            pending = self.relay.start()
            self.relay.claim(owner, pending["code"], assistant)
            self.tokens.append(self.relay.approve(pending["pairSecret"], True)["deviceToken"])
        self.headers = {"Host": "backend.run.app", "Origin": "https://aster-fixture.web.app",
                        "Content-Type": "application/json", "X-Aster-Device": self.tokens[0]}

    def wait_logs(self, count):
        deadline = time.monotonic() + 2
        while len(self.logs) < count and time.monotonic() < deadline:
            time.sleep(0.01)
        return self.logs

    def tearDown(self):
        self.meteo.hang.set()
        self.server.shutdown(); self.server.server_close(); self.thread.join(2)

    def post(self, body=None, headers=None, raw=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        data = raw if raw is not None else json.dumps(BODY if body is None else body).encode()
        connection.request("POST", WEATHER_PATH, body=data, headers=headers or self.headers)
        response = connection.getresponse()
        payload = json.loads(response.read())
        connection.close()
        return response.status, payload

    def test_reading_cache_and_log_line(self):
        status, result = self.post()
        self.assertEqual(status, 200)
        self.assertEqual((result["tempC"], result["condition"], result["outlook"]), (14.3, "overcast", "rain from 15:00"))
        self.assertEqual(len(self.meteo.calls), 2)
        self.assertEqual(self.post({**BODY, "city": "LEEDS"})[0], 200)  # same city: cached, no upstream call
        self.assertEqual(len(self.meteo.calls), 2)
        self.clock[0] += 30 * 60 + 1
        self.assertEqual(self.post()[0], 200)
        self.assertEqual(len(self.meteo.calls), 4)
        self.assertRegex(self.wait_logs(1)[0], r"\Aweather status=200 code=ok bytes=\d+ total_ms=\d+ cached=0\Z")
        self.assertRegex(self.wait_logs(2)[1], r"\Aweather status=200 code=ok bytes=\d+ total_ms=\d+ cached=1\Z")
        for line in self.logs:
            self.assertNotIn("Leeds", line)
            self.assertNotIn("LEEDS", line)

    def test_twelve_per_device_per_hour(self):
        for _ in range(12):
            self.assertEqual(self.post()[0], 200)
        status, result = self.post()
        self.assertEqual((status, result["error"]["code"]), (429, "weather_rate_limited"))
        other = {**self.headers, "X-Aster-Device": self.tokens[1]}
        self.assertEqual(self.post(headers=other)[0], 200)
        self.clock[0] += 3601
        self.assertEqual(self.post()[0], 200)

    def test_refusals(self):
        self.assertEqual(self.post({**BODY, "lat": 53.8})[1]["error"]["code"], "invalid_request")
        self.assertEqual(self.post(raw=b"{")[0], 400)
        legacy = {**self.headers, "X-Aster-Device": self.tokens[2]}
        self.assertEqual(self.post(headers=legacy)[1]["error"]["code"], "assistant_pair_required")
        no_device = {key: value for key, value in self.headers.items() if key != "X-Aster-Device"}
        self.assertEqual(self.post(headers=no_device)[1]["error"]["code"], "device_required")
        browser = {**self.headers, "Sec-Fetch-Site": "same-origin"}
        self.assertEqual(self.post(headers=browser)[1]["error"]["code"], "native_only")
        self.assertEqual(self.post(headers={**self.headers, "Content-Type": "text/plain"})[0], 415)
        self.assertEqual(self.post(raw=b"x" * 2000)[0], 413)
        self.assertEqual(self.meteo.calls, [])

    def test_upstream_failure_is_502_never_404(self):
        self.meteo.routes[GEO] = {"results": []}
        status, result = self.post()
        self.assertEqual((status, result["error"]["code"]), (502, "weather_unavailable"))
        self.assertNotIn("Leeds", json.dumps(result))


if __name__ == "__main__":
    unittest.main()
