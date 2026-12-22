"""Patch M4 package P4 (owner B): docs/visuals-m4/SPEC.md sections 3.2-3.5, 5, 6.4 and BUILD_PLAN.md "P4 Backend".

Mocked network only. Covers SPEC acceptance tests 5 (server derivation) and 6 (sibling admission), the show_card
`points` / `entity` schema, the task `label`, the prompt lines and the unchanged strict quick schema. All samples are
made up.
"""
import calendar
import email.message
import http.client
import io
import json
import re
import secrets
import threading
import unittest
from pathlib import Path

import ai_backend
import session_deltas
from ai_backend import (Config, OpenAIBackend, QUICK_ANSWER_SCHEMA, _extract_quick, _gemini_lines, _quick_normalise,
                        build_quick_search_request, build_voice_session, derive_quick_visual, validate_quick_search)
from pairing import PairingRelay
from server import AsterServer, QUICK_DEVICE_INTERVAL_SECONDS

API_KEY = "sk-fictional-" + "m" * 40
NOW = calendar.timegm((2026, 10, 2, 13, 2, 0))
GOOD = {"query": "weather Leeds this afternoon", "timezone": "Europe/London", "place": {"city": "Leeds", "country": "GB"}}
# Patch M3's QUICK_ANSWER_SCHEMA, compact JSON, byte for byte.
M3_QUICK_ANSWER_SCHEMA = (
    '{"type":"object","additionalProperties":false,"required":["answer","facts","unsure","fact"],"properties":'
    '{"answer":{"type":"string"},"facts":{"type":"array","items":{"type":"string"}},"unsure":{"type":"boolean"},'
    '"fact":{"anyOf":[{"type":"null"},{"type":"object","additionalProperties":false,"required":["value","label"],'
    '"properties":{"value":{"type":"string"},"label":{"type":"string"}}}]}}}')


def quick(answer, facts, fact=None, unsure=False):
    """A sanitised quick result as _extract_quick / _quick_normalise hand it to the derivation."""
    return {"answer": answer, "facts": list(facts), "fact": fact, "unsure": unsure}


def upstream(answer, facts, fact=None, unsure=False):
    payload = {"answer": answer, "facts": list(facts), "unsure": unsure, "fact": fact}
    return {"id": "resp_m4", "object": "response", "status": "completed", "service_tier": "fast", "output": [
        {"type": "web_search_call", "id": "ws_1", "status": "completed",
         "action": {"type": "search", "query": "q", "sources": [{"type": "url", "url": "https://www.example.org/a"}]}},
        {"type": "message", "role": "assistant", "status": "completed",
         "content": [{"type": "output_text", "text": json.dumps(payload), "annotations": []}]}]}


# --- A small JSON-schema subset (what show_card uses), to check arguments against the pinned schema --------------------
def schema_errors(schema, value, path="$"):
    errors = []
    kind = schema.get("type")
    if kind == "object":
        if not isinstance(value, dict):
            return [f"{path}: not an object"]
        for key in schema.get("required", []):
            if key not in value:
                errors.append(f"{path}.{key}: required")
        properties = schema.get("properties", {})
        if schema.get("additionalProperties") is False:
            errors += [f"{path}.{key}: not allowed" for key in value if key not in properties]
        for key, item in value.items():
            if key in properties:
                errors += schema_errors(properties[key], item, f"{path}.{key}")
    elif kind == "array":
        if not isinstance(value, list):
            return [f"{path}: not an array"]
        if len(value) < schema.get("minItems", 0) or len(value) > schema.get("maxItems", 10 ** 9):
            errors.append(f"{path}: {len(value)} items")
        for index, item in enumerate(value):
            errors += schema_errors(schema.get("items", {}), item, f"{path}[{index}]")
    elif kind == "string":
        if not isinstance(value, str):
            return [f"{path}: not a string"]
        if len(value) > schema.get("maxLength", 10 ** 9):
            errors.append(f"{path}: {len(value)} characters")
        if "enum" in schema and value not in schema["enum"]:
            errors.append(f"{path}: {value!r} not in enum")
    elif kind == "integer":
        if type(value) is not int:
            return [f"{path}: not an integer"]
    elif kind == "boolean":
        if type(value) is not bool:
            return [f"{path}: not a boolean"]
    return errors


class DerivedVisualTests(unittest.TestCase):
    """SPEC test 5: "Label · value" facts -> rows; unit-sharing values -> comparison; valueless facts -> list;
    "Closes · 23:00" -> place; a score -> score; a number missing from answer -> row dropped; domain -> refused;
    unsure -> no visual."""

    def test_label_value_facts_become_rows_on_a_fact(self):
        visual = derive_quick_visual(quick("About 14.1M people live in Tokyo, about 37M in the metro area.",
                                           ["14.1M", "Metro · 37M"], {"value": "14.1M", "label": "Tokyo population"}))
        self.assertEqual(visual, {"kind": "fact", "hero": "14.1M", "rows": [{"label": "Metro", "value": "37M"}],
                                  "items": []})

    def test_rows_without_a_model_fact_use_a_short_numeric_answer_fragment(self):
        visual = derive_quick_visual(quick("Wembley holds 90,000 for sport and up to 100,000 for concerts.",
                                           ["90,000", "Concerts · 100,000"]))
        self.assertEqual(visual, {"kind": "fact", "hero": "90,000", "rows": [{"label": "Concerts", "value": "100,000"}],
                                  "items": []})

    def test_values_sharing_a_unit_become_a_comparison(self):
        visual = derive_quick_visual(quick("One-way runs £240–520, return £330–800 and direct flights £500–780.",
                                           ["£240–520 one-way", "Return · £330–800", "Direct · £500–780"]))
        self.assertEqual(visual["kind"], "comparison")
        self.assertIsNone(visual["hero"])  # 16 characters: over the 14-character hero cap, the phone uses its label
        self.assertEqual(visual["rows"], [{"label": "Return", "value": "£330–800"},
                                          {"label": "Direct", "value": "£500–780"}])
        weather = derive_quick_visual(quick("Morocco is about 24–28°C and sunny; Norway is 10–13°C and mostly dry.",
                                            ["Morocco warmer", "Morocco · 24–28°C", "Norway · 10–13°C"]))
        self.assertEqual((weather["kind"], weather["hero"]), ("comparison", "Morocco warmer"))

    def test_different_units_are_not_a_comparison(self):
        visual = derive_quick_visual(quick("It is 14°C with wind of 20 km/h.", ["14°C", "Wind · 20 km/h"],
                                           {"value": "14°C", "label": "Leeds now"}))
        self.assertEqual((visual["kind"], visual["hero"]), ("fact", "14°C"))

    def test_valueless_facts_become_a_list(self):
        visual = derive_quick_visual(quick("Coast Airlines and Air One fly direct; Harbor Airways has one stop.",
                                           ["Coast Airlines", "Air One", "Harbor Airways"]))
        self.assertEqual(visual, {"kind": "list", "hero": None, "rows": [],
                                  "items": ["Coast Airlines", "Air One", "Harbor Airways"]})
        # Two fragments are not a list: no visual, the phone keeps its facts card.
        self.assertIsNone(derive_quick_visual(quick("Coast Airlines and Air One fly direct.",
                                                    ["Coast Airlines", "Air One"])))

    def test_opening_hours_labels_make_a_place(self):
        visual = derive_quick_visual(quick("Most big Tesco stores close at 23:00 and open again at 06:00.",
                                           ["Closes 23:00", "Closes · 23:00", "Opens · 06:00"]))
        self.assertEqual(visual, {"kind": "place", "hero": "Closes 23:00",
                                  "rows": [{"label": "Closes", "value": "23:00"}, {"label": "Opens", "value": "06:00"}],
                                  "items": []})

    def test_a_match_result_becomes_a_score_heading(self):
        visual = derive_quick_visual(quick("Arsenal lost 3-0 to Brighton on 19 Sep.", ["Brighton 3-0 Arsenal", "Date · 19 Sep"],
                                           {"value": "3-0", "label": "Brighton v Arsenal"}))
        self.assertEqual(visual, {"kind": "score", "hero": "Brighton 3–0 Arsenal",
                                  "rows": [{"label": "Date", "value": "19 Sep"}], "items": []})
        self.assertLessEqual(len(visual["hero"]), ai_backend.M4_QUICK_VISUAL_SCORE_HERO_CHARS)
        # The score in a later fragment still makes the heading.
        later = derive_quick_visual(quick("Arsenal lost 3-0 to Brighton.", ["Brighton 3", "Brighton 3-0 Arsenal"]))
        self.assertEqual((later["kind"], later["hero"], later["items"]), ("score", "Brighton 3–0 Arsenal", []))

    def test_ranges_and_times_are_not_scores(self):
        for fragment in ("Open 9-5 Mon", "Rain 3-5 pm", "Aged 18-25 Only", "Trains 2-3 Hourly"):
            visual = derive_quick_visual(quick(f"{fragment} today, 9 5 3 18 25 2.", [fragment, "Note · 2", "Other · 3"]))
            self.assertNotEqual((visual or {}).get("kind"), "score", fragment)

    def test_a_number_missing_from_answer_drops_that_row_only(self):
        visual = derive_quick_visual(quick("One-way runs £240–520 and return £330–800.",
                                           ["£240–520", "Return · £330–800", "One-way · £240–520", "Direct · £600+"]))
        self.assertEqual(visual["kind"], "comparison")
        self.assertEqual([row["label"] for row in visual["rows"]], ["Return", "One-way"])
        # The hero is held to the same check: a number the answer never said is not shown big.
        self.assertIsNone(derive_quick_visual(quick("Prices vary.", ["£4.50", "Takeaway · 4"])))
        # A model fact whose value is not in the answer never becomes the hero (the fact parser drops it first).
        result = _extract_quick(upstream("A flat white is £4.05 at Pret.", ["£4.05", "Eat in · £4.20"],
                                         {"value": "£4.20", "label": "Pret"}))
        self.assertIsNone(result["fact"])
        self.assertNotIn("visual", result)

    def test_domains_and_urls_are_refused(self):
        self.assertIsNone(derive_quick_visual(quick("Tesco closes at 23:00.", ["Closes 23:00", "tesco.com · 23:00"])))
        self.assertIsNone(derive_quick_visual(quick("Tesco closes at 23:00.", ["Closes 23:00", "https://x.org/a"])))
        # Through the route parser: the facts filter drops the domain fragment and nothing in the visual names a site.
        result = _extract_quick(upstream("Tesco Camden closes at 23:00 and opens at 06:00.",
                                         ["Closes 23:00", "Site · tesco.com", "Opens · 06:00"]))
        self.assertEqual(result["facts"], ["Closes 23:00", "Opens · 06:00"])
        self.assertEqual(result["visual"]["kind"], "place")
        self.assertNotRegex(json.dumps(result["visual"]), r"(?i)https?:|www\.|\.(com|org|uk)\b")

    def test_unsure_and_unknown_give_no_visual_key(self):
        result = _extract_quick(upstream("Reports disagree; maybe £240–520.", ["£240–520", "Return · £330–800"],
                                         unsure=True))
        self.assertNotIn("visual", result)
        self.assertIsNone(derive_quick_visual(quick("x 1", ["1"], unsure=True)))
        self.assertIsNone(derive_quick_visual(quick("Light rain from 3 pm.", ["Rain from 3 pm"])))
        self.assertIsNone(derive_quick_visual({"answer": "a", "facts": [], "unsure": False}))
        self.assertIsNone(derive_quick_visual(None))

    def test_visual_shape_kinds_and_caps(self):
        cases = [
            quick("About 14.1M people live in Tokyo, 37M in the metro area.", ["14.1M", "Metro · 37M"],
                  {"value": "14.1M", "label": "Tokyo"}),
            quick("One-way £240–520, return £330–800.", ["£240–520", "One-way · £240–520", "Return · £330–800"]),
            quick("Coast Airlines and Air One fly direct; Harbor has one stop.", ["Coast Airlines", "Air One", "Harbor"]),
            quick("Tesco closes at 23:00.", ["Closes 23:00", "Closes · 23:00"]),
            quick("Arsenal lost 3-0 to Brighton.", ["Brighton 3-0 Arsenal"]),
            quick("The longest label here is fine at 5.", ["5 things", "A very long label indeed here · 5"]),
        ]
        for result in cases:
            visual = derive_quick_visual(result)
            self.assertIsNotNone(visual, result)
            self.assertEqual(set(visual), {"kind", "hero", "rows", "items"})  # never an image or URL field
            self.assertIn(visual["kind"], ai_backend.M4_QUICK_VISUAL_KINDS)
            cap = (ai_backend.M4_QUICK_VISUAL_SCORE_HERO_CHARS if visual["kind"] == "score"
                   else ai_backend.M4_QUICK_VISUAL_HERO_CHARS)
            self.assertLessEqual(len(visual["hero"] or ""), cap)
            self.assertLessEqual(len(visual["rows"]), ai_backend.M4_QUICK_VISUAL_MAX_ROWS)
            self.assertLessEqual(len(visual["items"]), ai_backend.M4_QUICK_VISUAL_MAX_ITEMS)
            for row in visual["rows"]:
                self.assertEqual(set(row), {"label", "value"})
                self.assertLessEqual(len(row["label"]), ai_backend.M4_POINTS_ROW_LABEL_CHARS)
                self.assertLessEqual(len(row["value"]), ai_backend.M4_POINTS_ROW_VALUE_CHARS)
            for item in visual["items"]:
                self.assertLessEqual(len(item), ai_backend.M4_POINTS_FRAGMENT_CHARS)
        # A long label is cut at a word, never the value.
        self.assertEqual(derive_quick_visual(cases[-1])["rows"], [{"label": "A very long", "value": "5"}])

    def test_every_provider_arm_gets_the_same_derivation(self):
        gemini = _quick_normalise(_gemini_lines("About 14.1 million live in Tokyo, 37M in the metro area.\n"
                                                "LENS: 14.1M | Metro · 37M"), [("https://www.example.org/t", "t")])
        # Review fix: the label is never blank (an M3 phone drops a fact without one); a row that fits is kept whole.
        self.assertEqual(gemini["fact"], {"value": "14.1M", "label": "Metro · 37M"})
        self.assertEqual(gemini["visual"], {"kind": "fact", "hero": "14.1M", "rows": [{"label": "Metro", "value": "37M"}],
                                            "items": []})
        # Before M4 the second fragment was the label; a plain fragment still is.
        self.assertEqual(_gemini_lines("Tokyo has 14.1 million.\nLENS: 14.1M | Tokyo")["fact"],
                         {"value": "14.1M", "label": "Tokyo"})
        haiku = _quick_normalise({"answer": "Tesco closes at 23:00.", "facts": ["Closes 23:00", "Closes · 23:00"],
                                  "unsure": False, "fact": None}, [])
        self.assertEqual(haiku["visual"]["kind"], "place")

    def test_route_result_carries_the_visual_and_its_hero(self):
        opener = FakeOpener(upstream("About 14.1M people live in Tokyo, 37M in the metro area.", ["14.1M", "Metro · 37M"],
                                     {"value": "14.1M", "label": "Tokyo population"}))
        result = OpenAIBackend(Config(API_KEY), opener).quick_search(GOOD, now=NOW)
        self.assertEqual(result["visual"]["hero"], "14.1M")
        self.assertEqual(result["provider"], "openai")


class QuickContractTests(unittest.TestCase):
    def test_strict_schema_and_token_cap_are_unchanged(self):
        self.assertEqual(json.dumps(QUICK_ANSWER_SCHEMA, separators=(",", ":")), M3_QUICK_ANSWER_SCHEMA)
        request = build_quick_search_request(validate_quick_search(GOOD), now=NOW, images=False)
        self.assertEqual(json.dumps(request["text"]["format"]["schema"], separators=(",", ":")), M3_QUICK_ANSWER_SCHEMA)
        self.assertIs(request["text"]["format"]["strict"], True)
        # S1023 C13: the cap (not the schema) moved 400 -> 600 for the partial-evidence caveat.
        self.assertEqual((request["max_output_tokens"], ai_backend.QUICK_SEARCH_MAX_OUTPUT_TOKENS), (600, 600))
        self.assertNotIn("group_key", json.dumps(request))

    def test_images_stay_off_by_default(self):
        self.assertFalse(ai_backend.quick_images_enabled({}))
        request = build_quick_search_request(validate_quick_search(GOOD), now=NOW, images=None)
        self.assertNotIn("search_content_types", request["tools"][0])

    def test_instructions_ask_for_label_value_fragments(self):
        self.assertIn('each "Label · value" with the value as written in answer', ai_backend.QUICK_SEARCH_INSTRUCTIONS)
        self.assertIn('"Closes · 23:00"', ai_backend.QUICK_SEARCH_INSTRUCTIONS)
        self.assertIn("'Label · value'", ai_backend.QUICK_GEMINI_INSTRUCTIONS)
        # The longer look and the Haiku arm inherit the same sentence.
        self.assertTrue(ai_backend.LONGER_LOOK_INSTRUCTIONS.endswith(ai_backend.QUICK_SEARCH_INSTRUCTIONS))

    def test_group_key_is_accepted_only_where_allowed(self):
        task = validate_quick_search({**GOOD, "group_key": "resp_9:quick"}, allow_group=True)
        self.assertEqual(task["group_key"], "resp_9:quick")
        self.assertNotIn("group_key", validate_quick_search(GOOD, allow_group=True))
        with self.assertRaises(ai_backend.BackendError):
            validate_quick_search({**GOOD, "group_key": "resp_9"})  # the longer look and research stay exact
        for bad in ("", "a b", "x" * 41, 5, None, "ü"):
            with self.assertRaises(ai_backend.BackendError, msg=repr(bad)):
                validate_quick_search({**GOOD, "group_key": bad}, allow_group=True)


class ShowCardContractTests(unittest.TestCase):
    def setUp(self):
        self.card = build_voice_session("mini", "server300", visuals="on")["tools"][0]
        self.schema = self.card["parameters"]

    def points(self, rows, **extra):
        return {"kind": "points", "title": "Pacing a 10K", "rows": rows, **extra}

    def test_points_accepts_two_to_four_rows_and_refuses_one_or_five(self):
        row = {"label": "First 5K", "value": "steady"}
        for count in (2, 3, 4):
            self.assertEqual(schema_errors(self.schema, self.points([row] * count)), [], count)
        for count in (1, 5):
            self.assertTrue(schema_errors(self.schema, self.points([row] * count)), count)

    def test_points_rows_and_entity_caps(self):
        fragment = {"label": "Carry water after km 5 always", "value": ""}  # 29 characters
        self.assertTrue(schema_errors(self.schema, self.points([fragment, fragment])))
        fragment["label"] = fragment["label"][:28]
        self.assertEqual(schema_errors(self.schema, self.points([fragment, {"label": "Km 6–8", "value": "push"}])), [])
        self.assertTrue(schema_errors(self.schema, self.points([{"label": "Km 6–8"}, {"label": "a", "value": "b"}])))
        self.assertEqual(schema_errors(self.schema, self.points([fragment] * 2, entity="Taipei 101")), [])
        self.assertTrue(schema_errors(self.schema, self.points([fragment] * 2, entity="x" * 41)))
        self.assertTrue(schema_errors(self.schema, self.points([fragment] * 2, url="https://x.org")))
        self.assertIn("points", self.schema["properties"]["kind"]["enum"])
        self.assertIn("kind points", self.card["description"])

    def test_points_with_charts_on_too(self):
        card = build_voice_session("mini", "server300", charts=True, visuals="on")["tools"][0]
        self.assertEqual(schema_errors(card["parameters"], self.points([{"label": "a", "value": "b"}] * 2)), [])

    def test_task_label_on_both_search_tools(self):
        tools = {tool["name"]: tool for tool in build_voice_session("mini", "server300", tasks="on", visuals="on")["tools"]}
        for name in ("quick_search", "research"):
            params = tools[name]["parameters"]
            self.assertEqual(params["required"], ["query"])
            self.assertEqual(schema_errors(params, {"query": "pret flat white price", "label": "Pret prices"}), [])
            self.assertTrue(schema_errors(params, {"query": "q", "label": "x" * 21}))


class PromptTests(unittest.TestCase):
    def setUp(self):
        self.text = build_voice_session("mini", "server300", images="on", tasks="on", memory="auto",
                                        visuals="on")["instructions"]
        self.lens = self.text.split("# Lens (show_card)", 1)[1].split("# Preambles", 1)[0]
        self.current = self.text.split("# Current facts", 1)[1].split("# Tools", 1)[0]

    def test_points_and_entity_in_the_lens_rules(self):
        self.assertIn("- points: any other answer with 2 or more concrete pieces of information", self.lens)
        self.assertIn("in the same response, after your sentence", self.lens)
        self.assertIn("No points for small talk, thanks, opinions or a question back to the user.", self.lens)
        self.assertIn('never "I\'ll…", "Let me…", "Sure…" or "Checking…"', self.lens)
        self.assertIn("- entity: when a points, steps or fact card is about one thing", self.lens)

    def test_general_knowledge_stays_on_voice_and_labels_and_hero(self):
        self.assertIn('"How do I…", "what is…", "who is…"', self.current)
        self.assertIn("Never call quick_search for them", self.current)
        self.assertIn("Give quick_search and research a label", self.current)
        self.assertIn("If a quick_search result has a hero value, say that value exactly as given.", self.current)

    def test_short_spoken_acknowledgement_is_kept(self):
        self.assertIn('Before quick_search or look, say at most three words ("Checking.", "Let me check.", "Taking a look.")',
                      self.text)


class FakeJSONResponse(io.BytesIO):
    def __init__(self, data):
        super().__init__(json.dumps(data).encode())
        self.headers = email.message.Message()


class FakeOpener:
    def __init__(self, data):
        self.data, self.calls = data, []

    def open(self, request, timeout):
        self.calls.append(request)
        return FakeJSONResponse(self.data)


class SiblingAdmissionTests(unittest.TestCase):
    """SPEC test 6: 3 grouped calls 160 ms apart admitted; a 4th or an ungrouped call within 1 s -> quick_too_soon."""

    def setUp(self):
        self.server = AsterServer(port=0, backend=OpenAIBackend(Config(API_KEY), FakeOpener({})), hosted=True,
                                  pairing=PairingRelay(), allowed_origins=["https://aster-fixture.web.app"],
                                  allowed_hosts=["backend.run.app"], owner_setup_code="a" * 43,
                                  voice_daily_cap_value=200, quick_search_daily_cap_value=1000)
        self.mono = [5000.0]
        self.server._quick_clock = lambda: self.mono[0]
        self.server._quick_wall = lambda: 1_790_000_000.0

    def tearDown(self):
        self.server.server_close()

    def at(self, offset, key="d", group=None):
        self.mono[0] = 5000.0 + offset
        return self.server.accept_quick_search(key, group)

    def test_three_siblings_admitted_fourth_refused(self):
        self.assertEqual([self.at(0.16 * i, group="g1") for i in range(4)], [None, None, None, "quick_too_soon"])
        self.assertEqual(self.server._quick_day_count, 3)

    def test_ungrouped_or_other_group_inside_the_interval_is_refused(self):
        self.assertIsNone(self.at(0, group="g1"))
        self.assertEqual(self.at(0.16), "quick_too_soon")
        self.assertEqual(self.at(0.2, group="g2"), "quick_too_soon")
        self.assertIsNone(self.at(0.3, group="g1"))
        self.assertIsNone(self.at(0.3 + QUICK_DEVICE_INTERVAL_SECONDS))  # the ordinary interval still frees the device

    def test_ungrouped_first_call_cannot_be_joined(self):
        self.assertIsNone(self.at(0))
        self.assertEqual(self.at(0.16, group="g1"), "quick_too_soon")

    def test_group_window_is_measured_from_its_first_call(self):
        self.assertIsNone(self.at(0, group="g1"))
        self.assertIsNone(self.at(0.9, group="g1"))
        self.assertEqual(self.at(1.0, group="g1"), "quick_too_soon")  # 1.0 s after the group's first call
        self.assertIsNone(self.at(1.9, group="g1"))  # 1.0 s after the last call: the ordinary interval admits it
        self.assertIsNone(self.at(2.0, group="g1"))  # ...and that call started a fresh group of the same name

    def test_siblings_count_toward_the_minute_limit_and_devices_are_separate(self):
        for response in range(3):
            for sibling in range(3):
                self.assertIsNone(self.at(response * 1.2 + sibling * 0.05, group=f"g{response}"))
        self.assertIsNone(self.at(3.6, group="g3"))
        self.assertEqual(self.at(4.8), "quick_rate_limited")  # 10 per minute, siblings included
        self.assertIsNone(self.at(4.8, key="other", group="g1"))

class QuickRouteGroupTests(unittest.TestCase):
    PATH = "/api/device/search/quick"

    def setUp(self):
        self.relay = PairingRelay()
        self.opener = FakeOpener(upstream("Tesco closes at 23:00 and opens at 06:00.",
                                          ["Closes 23:00", "Closes · 23:00", "Opens · 06:00"]))
        self.server = AsterServer(port=0, backend=OpenAIBackend(Config(API_KEY), self.opener), hosted=True,
                                  pairing=self.relay, allowed_origins=["https://aster-fixture.web.app"],
                                  allowed_hosts=["backend.run.app"], owner_setup_code="a" * 43,
                                  voice_daily_cap_value=200, quick_search_daily_cap_value=1000)
        self.mono = [5000.0]
        self.server._quick_clock = lambda: self.mono[0]
        self.server._quick_wall = lambda: 1_790_000_000.0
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

    def post(self, payload):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        connection.request("POST", self.PATH, body=json.dumps(payload).encode(), headers=self.device)
        response = connection.getresponse()
        status, body = response.status, json.loads(response.read())
        connection.close()
        return status, body

    def test_grouped_siblings_over_http_and_key_never_upstream(self):
        codes = []
        for index in range(4):
            self.mono[0] = 5000.0 + 0.16 * index
            status, body = self.post({**GOOD, "group_key": "resp_abc"})
            codes.append(status if status == 200 else body["error"]["code"])
        self.assertEqual(codes, [200, 200, 200, "quick_too_soon"])
        self.mono[0] = 5000.7
        self.assertEqual(self.post(GOOD)[1]["error"]["code"], "quick_too_soon")
        self.assertEqual(len(self.opener.calls), 3)
        for request in self.opener.calls:
            self.assertNotIn(b"group_key", request.data)
            self.assertNotIn(b"resp_abc", request.data)

    def test_result_has_the_place_visual_and_bad_keys_are_refused(self):
        status, body = self.post(GOOD)
        self.assertEqual(status, 200)
        self.assertEqual(body["visual"]["kind"], "place")
        self.assertEqual(body["visual"]["hero"], "Closes 23:00")
        for bad in ("a b", "x" * 41, 7):
            self.mono[0] += 5
            status, body = self.post({**GOOD, "group_key": bad})
            self.assertEqual((status, body["error"]["code"]), (400, "invalid_request"))
        self.assertEqual(len(self.opener.calls), 1)


class ReviewFixTests(unittest.TestCase):
    """Patch M4 review fixes: the visuals capability gate, the Gemini fact label, the scoreline checks."""

    # sha256 over {combo: sha256(session JSON)} for every combination below, computed from the Patch M3 backend
    # (aster-work/patch-m3/backend, the build an M3 phone was made against) with charts and tool_first passed in.
    M3_SESSIONS_DIGEST = "3072ecdd7076d22ac84532665e199790ad12f90dc6149f4f0c2374e24fa03761"

    @staticmethod
    def sessions_digest(revert=True, used=None, **extra):
        """S1023 (critique C14): with revert, each session first has the deliberate later text changes in
        tests/session_deltas.py undone, so the digest still proves nothing else moved."""
        import hashlib
        import itertools
        out = {}
        for model in ("full", "mini"):
            for memory in ai_backend.VOICE_MEMORY_MODES:
                for camera, memo, tasks, images, charts, tool_first, addressing in itertools.product(
                        ("off", "on"), ("off", "on"), ("off", "on"), ("off", "on"), (False, True), (False, True),
                        ai_backend.VOICE_ADDRESSING_MODES):
                    session = build_voice_session(model, "server300", addressing, memory, camera, charts=charts,
                                                  memo=memo, tool_first=tool_first, tasks=tasks, images=images, **extra)
                    if revert:
                        session = session_deltas.revert(session, used)
                    key = "|".join(map(str, (model, memory, camera, memo, tasks, images, charts, tool_first, addressing)))
                    out[key] = hashlib.sha256(json.dumps(session, sort_keys=True, ensure_ascii=False).encode()).hexdigest()
        return hashlib.sha256(json.dumps(out, sort_keys=True).encode()).hexdigest()

    def test_without_visuals_every_session_is_the_m3_session_byte_for_byte(self):
        # Byte for byte apart from the listed session text deltas (tests/session_deltas.py), each of which is used.
        used = set()
        self.assertEqual(self.sessions_digest(used=used), self.M3_SESSIONS_DIGEST)
        self.assertEqual(used, set(range(len(session_deltas.SESSION_TEXT_DELTAS))))
        self.assertEqual(self.sessions_digest(visuals="off"), self.M3_SESSIONS_DIGEST)
        self.assertNotEqual(self.sessions_digest(visuals="on"), self.M3_SESSIONS_DIGEST)
        self.assertNotEqual(self.sessions_digest(revert=False), self.M3_SESSIONS_DIGEST)

    def test_without_visuals_no_points_entity_label_or_m4_lines(self):
        session = build_voice_session("mini", "server300", tasks="on", images="on", memory="auto")
        card = session["tools"][0]
        self.assertNotIn("points", card["parameters"]["properties"]["kind"]["enum"])
        self.assertNotIn("entity", card["parameters"]["properties"])
        self.assertEqual(card["parameters"]["properties"]["rows"]["maxItems"], 3)
        for tool in session["tools"]:
            if tool["name"] in ("quick_search", "research"):
                self.assertNotIn("label", tool["parameters"]["properties"])
        for line in ai_backend.M4_VOICE_LINES:
            self.assertNotIn(line, session["instructions"])
        on = build_voice_session("mini", "server300", tasks="on", images="on", memory="auto", visuals="on")
        for line in ai_backend.M4_VOICE_LINES:
            self.assertEqual(on["instructions"].count(line), 1, line)
        self.assertIn("points", on["tools"][0]["parameters"]["properties"]["kind"]["enum"])
        with self.assertRaises(ai_backend.BackendError):
            build_voice_session("mini", "server300", visuals="yes")

    def test_voice_route_reads_visuals_from_an_allowlist(self):
        source = (Path(__file__).resolve().parents[1] / "server.py").read_text(encoding="utf-8")
        self.assertIn('visuals = payload.get("visuals", "off")', source)
        self.assertIn("visuals not in VOICE_VISUALS_MODES", source)
        self.assertEqual(ai_backend.VOICE_VISUALS_MODES, ("off", "on"))

    def test_phone_weather_and_time_cards_line_only_with_visuals(self):
        line = "- Weather here or now and time or date cards are put up by the phone; do not call show_card for them."
        self.assertIn(line, build_voice_session("mini", "server300", visuals="on")["instructions"])
        self.assertNotIn(line, build_voice_session("mini", "server300")["instructions"])

    def test_gemini_fact_label_is_never_blank(self):
        # An M3 phone's QuickSearchPolicy.parseFact drops a fact with an empty label (<= 26 visible characters).
        for text, label in (("It's £4.50 at Pret.\nLENS: £4.50 | Flat white · Pret", "Flat white · Pret"),
                            ("Return fares run £330 to £800.\nLENS: £330 | Return economy fares · £330–800",
                             "Return economy"),
                            ("Tokyo has 14.1 million.\nLENS: 14.1M | Tokyo", "Tokyo")):
            fact = _gemini_lines(text)["fact"]
            self.assertTrue(fact["label"], text)
            self.assertLessEqual(len(fact["label"]), ai_backend.QUICK_FACT_LABEL_CHARS)
            self.assertEqual(fact["label"], label)
        normalised = _quick_normalise(_gemini_lines("It's £4.50 at Pret.\nLENS: £4.50 | Flat white · Pret"),
                                      [("https://www.example.org/p", "p")])
        self.assertEqual(normalised["fact"], {"value": "£4.50", "label": "Flat white · Pret"})

    def test_a_wrong_scoreline_is_never_the_hero(self):
        self.assertIsNone(derive_quick_visual(quick("Brighton won 3-0.", ["Brighton 3-3 Arsenal"])))
        self.assertIsNone(derive_quick_visual(quick("Brighton beat Arsenal 2-1.", ["Brighton 1-1 Arsenal"])))
        ok = derive_quick_visual(quick("Brighton beat Arsenal 3-0.", ["Brighton 3-0 Arsenal"]))
        self.assertEqual((ok["kind"], ok["hero"]), ("score", "Brighton 3–0 Arsenal"))
        spoken_to = derive_quick_visual(quick("Arsenal lost 0 to 3 at Brighton.", ["Brighton 3-0 Arsenal"]))
        self.assertEqual(spoken_to["kind"], "score")

    def test_ranges_are_not_match_scores(self):
        for fragment in ("Bus 25-30 Minutes", "Sleeps 4-6 Guests", "Tickets 20-45 Euros", "Lunch 12-3 Daily"):
            self.assertIsNone(ai_backend._quick_score(fragment), fragment)
        visual = derive_quick_visual(quick("The bus takes 25 to 30 minutes.", ["Bus 25-30 Minutes", "Fare · £2"]))
        self.assertNotEqual((visual or {}).get("kind"), "score")
        # A team-like range with no match evidence in the answer is not a score either.
        self.assertIsNone(derive_quick_visual(quick("Rooms at Hilton Park sleep 2-4 people, 2 to 4.",
                                                    ["Hilton 2-4 Park"])))


if __name__ == "__main__":
    unittest.main()
