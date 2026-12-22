"""Patch A2 voice session (PATCH_A2_PLAN.md section 2 M7-M10, P1): alloy, the semantic presets and the new default,
memory "auto" (tools, block, capabilities), images "on" (show_image schema frozen in P1 and its Lens lines), and the
voice/call body allowlist for the new keys. No network."""
import json
import re
import unittest
from pathlib import Path

import ai_backend
from ai_backend import (BackendError, RECOMMENDED_VOICE_VAD, SHOW_IMAGE_TOOL, VOICE_MEMORY_AUTO, build_voice_session,
                        voice_instructions)

ROOT = Path(__file__).resolve().parents[1]
SHARED_TYPES_SWIFT = ROOT.parent / "ios" / "AsterPocket" / "Shared" / "SharedTypes.swift"

P1_SCHEMA = json.loads('''{"type":"function","name":"show_image","description":"Put a picture on the user's lens when they ask to see something (\\"show me the Shard\\", \\"what does a ripe avocado look like\\"). action next shows the next picture, again shows the last one again. Say nothing first; after it returns, say one short line.","parameters":{"type":"object","additionalProperties":false,"required":["action"],"properties":{"action":{"type":"string","enum":["show","next","again"]},"query":{"type":"string","maxLength":120,"description":"show only: what to picture, in the user's words."},"wiki_title":{"type":"string","maxLength":80,"description":"show only: the English Wikipedia article title for a thing, place, animal or person; omit for products, dishes from a shop, or anything a shop sells."}}}}''')
P1_LINES = ("- For 'show me…' or 'what does X look like', call show_image; for 'next' or 'another one' call it with action "
            "next; for 'show that again' action again. After it returns shown:true, say at most one short line (no "
            "description of the picture). If shown:false, describe it in one sentence.")


class A2VoiceTests(unittest.TestCase):
    def names(self, **kw):
        return [tool["name"] for tool in build_voice_session("mini", "semanticAuto", **kw)["tools"]]

    def test_alloy_is_pinned_for_every_session(self):
        self.assertEqual(ai_backend.REALTIME_VOICE, "alloy")
        for memory in ai_backend.VOICE_MEMORY_MODES:
            self.assertEqual(build_voice_session("mini", "server300", memory=memory)["audio"]["output"], {"voice": "alloy"})

    def test_semantic_presets_and_default(self):
        for name, eagerness in (("semanticAuto", "auto"), ("semanticLow", "low"), ("semanticHigh", "high")):
            self.assertEqual(build_voice_session("mini", name)["audio"]["input"]["turn_detection"],
                             {"type": "semantic_vad", "eagerness": eagerness, "create_response": True,
                              "interrupt_response": True})
        self.assertEqual(RECOMMENDED_VOICE_VAD, "semanticAuto")
        swift = SHARED_TYPES_SWIFT.read_text(encoding="utf-8")
        self.assertIn("case semanticAuto", swift)
        self.assertIn("case semanticLow", swift)
        self.assertEqual(re.findall(r"static let recommended: VADPreset = \.(\w+)", swift), ["semanticAuto"])

    def test_auto_memory_tools_and_block(self):
        base = ["show_card", "quick_search", "research"]
        self.assertEqual(self.names(memory="auto"), base + ["remember", "recall", "forget", "wait_for_user"])
        tools = {t["name"]: t for t in build_voice_session("mini", "semanticAuto", memory="auto")["tools"]}
        self.assertEqual(tools["remember"]["parameters"]["properties"]["basis"]["enum"], ["user_asked"])
        self.assertNotIn("offer_id", tools["remember"]["parameters"]["properties"])
        recall = tools["recall"]["parameters"]["properties"]
        self.assertEqual(recall["scope"]["enum"], ["notes", "conversations", "all"])
        self.assertIn("past conversations", tools["recall"]["description"])
        text = build_voice_session("mini", "semanticAuto", memory="auto")["instructions"]
        self.assertIn(VOICE_MEMORY_AUTO, text)
        self.assertEqual(text.count("# Memory\n"), 1)
        self.assertNotIn("propose_memory", text)
        self.assertNotIn("Save that?\". At most once", text)
        self.assertIn('never ask "Save that?"', text)
        # S1023 B5: everything is kept unless "off the record" (AGENTS.md "Memory = remembers everything").
        self.assertIn("- You remember everything the user says to you across conversations: each conversation is kept "
                      "unless they say \"off the record\", and recall searches notes and past conversations.", text)
        self.assertIn(ai_backend.VOICE_MEMORY_MEMO_LINE, text)
        # The discretion block keeps its one sealed line; auto adds its own [sealed] rule in # Memory.
        self.assertEqual(text.count("- Never say a [sealed] value; it is not known to you."), 1)
        for json_tool in tools.values():
            self.assertFalse(json_tool["parameters"].get("additionalProperties", False))

    def test_auto_memory_says_every_conversation_is_kept(self):
        # s1023 history (R6), worded by S1023 B5 at the merge: only memory "auto" says it; the import anchors
        # (camera on, import on) still resolve.
        sentence = 'every conversation is kept automatically unless the user says "off the record"'
        self.assertIn(sentence, VOICE_MEMORY_AUTO)
        for kw in ({}, {"memory_import": "on"}, {"memory_import": "on", "camera": "on"}):
            text = build_voice_session("mini", "semanticAuto", memory="auto", **kw)["instructions"]
            self.assertEqual(text.count(sentence), 1, kw)
            self.assertIn('If recall finds nothing, say "I don\'t have that." Never guess and never invent a memory.', text)
        for memory in ("on", "v2", "v2-nooffer", "off"):
            self.assertNotIn(sentence, build_voice_session("mini", "semanticAuto", memory=memory)["instructions"], memory)

    def test_other_modes_are_unchanged(self):
        self.assertEqual(build_voice_session("mini", "server300")["instructions"], ai_backend.VOICE_INSTRUCTIONS)
        self.assertNotIn("show_image", self.names())
        self.assertNotIn("show_image", build_voice_session("mini", "server300", memory="v2")["instructions"])

    def test_images_on_pins_the_frozen_schema_and_lines(self):
        self.assertEqual(SHOW_IMAGE_TOOL, P1_SCHEMA)
        session = build_voice_session("mini", "semanticAuto", images="on")
        self.assertEqual(session["tools"][-1], P1_SCHEMA)
        text = session["instructions"]
        self.assertIn(P1_LINES, text)
        self.assertLess(text.index(P1_LINES), text.index("# Preambles"))
        self.assertGreater(text.index(P1_LINES), text.index("# Lens (show_card)"))
        self.assertIn("- You can put a picture on the lens (show_image).", text)
        self.assertNotIn(P1_LINES, build_voice_session("mini", "semanticAuto")["instructions"])
        with self.assertRaises(BackendError):
            build_voice_session("mini", "semanticAuto", images="yes")
        with self.assertRaises(BackendError):
            voice_instructions(images="maybe")

    def test_images_and_memo_and_camera_together(self):
        names = self.names(memory="auto", camera="on", memo="on", images="on")
        self.assertEqual(names[-3:], ["look", "record", "show_image"])
        self.assertEqual(len(names), len(set(names)))

    def test_voice_call_route_accepts_the_new_keys(self):
        source = (ROOT / "server.py").read_text(encoding="utf-8")
        self.assertIn('"images", "visuals"}', source)
        self.assertIn("images not in VOICE_IMAGES_MODES", source)
        self.assertIn("memo=memo, tasks=tasks, images=images", source)


if __name__ == "__main__":
    unittest.main()
