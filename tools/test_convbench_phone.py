#!/usr/bin/env python3
"""S1024 merge (handoff task 6 step 1): convbench sends what the merged phone (S1023 + r2) sends.

Pins the phone mirror in tools/convbench/convbench.py to the merged tree's Swift sources (string literals and the
format expressions, read from the source), so a later change to the phone's format breaks this test:
- RECENT CONVERSATION: a USER item (ConversationController+History.swift, RealtimeClientEvent.userTextItem) sent after
  the context block and the memory items, with RecentContextPolicy's header lines and line format
  (Conversation/Logic/RecentContext.swift);
- HISTORY_LINES = RecentHistoryLine;
- the context block as the merged buildContext renders it (the History line, r2's Mode line, no Background while
  History is on), sent as sendContextNow sends it: AddressingRules.sessionInstructions, i.e. the server prompt without
  its "# Addressing" section, the block, then r2's addressing block (tools/voicebench/addressing.py, itself pinned to
  AddressingRules.swift by tools/test_voicebench_addressing.py);
- the renewal hand-over's head (RenewalHandover.context), with its RECENT CONVERSATION line when the item carries this
  conversation.
No network, no key, no call. Synthetic text only.

Run: python3 -m unittest discover -s tools
"""
from __future__ import annotations

import datetime as dt
import importlib.util
import re
import sys
import unittest
from pathlib import Path
from zoneinfo import ZoneInfo

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("convbench_phone_pin", HERE / "convbench" / "convbench.py")
cb = importlib.util.module_from_spec(_spec)
sys.modules["convbench_phone_pin"] = cb
_spec.loader.exec_module(cb)

APP = HERE.parent / "ios" / "AsterPocket"
RECENT = APP / "Conversation" / "Logic" / "RecentContext.swift"
POLICY = APP / "Conversation" / "Logic" / "ConversationPolicy.swift"
HANDOVER = APP / "Conversation" / "Logic" / "RenewalHandover.swift"
HISTORY = APP / "Conversation" / "ConversationController+History.swift"
CONTROLS = APP / "Conversation" / "ConversationController+Controls.swift"
SESSION = APP / "Conversation" / "ConversationController+Session.swift"
EVENTS = APP / "Realtime" / "RealtimeEvents.swift"
QUICK = APP / "Conversation" / "Logic" / "QuickSearchPolicy.swift"
CAPTURE_POLICY = APP / "Conversation" / "Logic" / "CapturePolicy.swift"
ROUTER = APP / "Realtime" / "ToolRouter.swift"
NOW = dt.datetime(2026, 10, 23, 14, 20, tzinfo=ZoneInfo("Europe/London"))
CHANGED = "the phone's format changed: update the mirror in tools/convbench/convbench.py, then this pin"


def swift_literals(text: str) -> list[str]:
    """The string literals in a slice of Swift source, unescaped (\\", \\n, \\\\, \\u{...})."""
    out = []
    for raw in re.findall(r'"((?:[^"\\]|\\.)*)"', text):
        value = re.sub(r"\\u\{([0-9A-Fa-f]+)\}", lambda m: chr(int(m.group(1), 16)), raw)
        out.append(value.replace('\\"', '"').replace("\\n", "\n").replace("\\\\", "\\"))
    return out


def between(source: str, start: str, end: str) -> str:
    """The source from `start` up to (not including) the first `end` after it."""
    i = source.index(start)
    return source[i:source.index(end, i + len(start))]


def swift_constant(source: str, name: str) -> str:
    """`static let <name> = "..." + "..."` up to the next declaration or doc comment, concatenated."""
    start = source.index(f"static let {name} = ")
    end = len(source)
    for marker in ("\n    static ", "\n    ///", "\n    // MARK"):
        found = source.find(marker, start + 1)
        if found >= 0:
            end = min(end, found)
    return "".join(swift_literals(source[start:end]))


class RecentConversationItem(unittest.TestCase):
    src = RECENT.read_text(encoding="utf-8")
    policy = between(src, "enum RecentContextPolicy {", "\nenum RecentHistoryLine {")
    labels = {who: label for who, (_, label) in cb.RECENT_LINE_KINDS.items()}

    def test_header_lines_equal_the_swift_source(self):
        frame, kept, cont, reading, recap = (swift_constant(self.policy, n)
                                             for n in ("frameLine", "keptLine", "continuityLine", "readingLine",
                                                       "recapLine"))
        self.assertEqual(swift_constant(self.policy, "lastLabel"), cb.RECENT_LAST_LABEL, CHANGED)
        self.assertEqual((cb.RECENT_FRAME_LINE, cb.RECENT_KEPT_LINE, cb.RECENT_CONTINUITY_LINE, cb.RECENT_READING_LINE,
                          cb.RECENT_RECAP_LINE), (frame, kept, cont, reading, recap), CHANGED)
        # RecentContextPolicy.header(_:): with access ok the kept line and (s1025 R1) the recap line; else continuity.
        self.assertIn('let lines = access == .ok ? [frameLine, keptLine, recapLine, readingLine] : [frameLine, '
                      'continuityLine, readingLine]', self.policy, CHANGED)
        self.assertIn('return lines.joined(separator: "\\n")', self.policy, CHANGED)
        self.assertEqual(cb.RECENT_INTROS, {"kept": (frame, kept, recap, reading), "continuity": (frame, cont, reading)})
        self.assertEqual(swift_constant(self.policy, "pointerText"), cb.RECENT_POINTER, CHANGED)

    def test_line_labels_equal_the_swift_render(self):
        body = between(self.policy, "static func render(kind: RecentEntry.Kind", "/// \"Earlier today")
        L = self.labels
        self.assertEqual(swift_literals(body), [
            L["user"] + ": ", L["aster"] + ": ", ": ",
            L["found_not_told"] + ": ", L["found"] + ": ",
            L["found_unsure_not_told"] + ": ", L["found_unsure"] + ": ",
            L["failed"], L["cancelled"], L["stopped"], " "], CHANGED)
        # A private line is the pointer text; a result is quoted unless it is a pointer; "HH:mm " + the line.
        for expr in ("let body = pointer ? pointerText : RecentText.clip(RecentPrivacy.masked(text), limit)",
                     "(pointer ? body : RecentText.quoted(body))",
                     'text: clock.string(from: at) + " " + line'):
            self.assertIn(expr, body, CHANGED)
        self.assertEqual({w for w in L if w in cb.RECENT_TEXTLESS}, {"failed", "cancelled", "stopped"})

    def test_ask_labels_and_caps_equal_the_swift_source(self):
        ask = between(self.src, "static func askLabel(_ tool: String?) -> String {", "\n    }")
        L = self.labels
        self.assertEqual(swift_literals(ask), ["do_task", L["asked_machine"],
                                               "research", "search_web", L["looked_into"], "show_image", L["picture"],
                                               "look", L["camera_look"],
                                               "capture_calendar", L["calendar_add"], "capture_reminder", L["reminder"],
                                               L["looked_up"]], CHANGED)
        for name, where in (("currentCaps", "this"), ("earlierCaps", "earlier")):
            line = between(self.policy, f"static let {name}: [RecentEntry.Kind: Int] = ", "\n")
            caps = {k: int(v) for k, v in re.findall(r"\.(\w+): (\d+)", line)}
            self.assertEqual(caps, cb.RECENT_CAPS[where], CHANGED)

    def test_text_helpers_follow_recent_text(self):
        text = between(self.src, "enum RecentText {", "\n// MARK: - Session kinds")
        clean = between(text, "static func clean(", "\n    }")
        self.assertIn("s.value < 0x20 || (0x7F...0x9F).contains(s.value)", clean, CHANGED)
        self.assertIn('.split(whereSeparator: \\.isWhitespace).joined(separator: " ")', clean, CHANGED)
        self.assertEqual(cb.recent_clean("a\tb \u0085 c\n\nd  "), "a b c d")
        clip = between(text, "static func clip(", "\n    }")
        self.assertEqual(swift_literals(clip), [" ", ",;:-\u2013(", "\u2026"], CHANGED)
        for expr in ("guard text.count > limit, limit > 1 else { return text }", "text.prefix(limit - 1)",
                     "room.distance(from: room.startIndex, to: space) >= room.count / 2"):
            self.assertIn(expr, clip, CHANGED)
        self.assertEqual(cb.recent_clip("one two, three", 10), "one two\u2026")
        self.assertEqual(cb.recent_clip("abc defghijklmnop", 10), "abc defgh\u2026")
        self.assertEqual(cb.recent_clip("exactly 10", 10), "exactly 10")
        quoted = swift_literals(between(text, "static func quoted(", "\n    }"))
        pairs, wrap = list(zip(quoted[0:10:2], quoted[1:10:2])), quoted[10:]
        self.assertEqual(wrap, ['"', '"'], CHANGED)
        sample = 'a "b" \u201cc\u201d [d]'
        expected = sample
        for old, new in pairs:
            expected = expected.replace(old, new)
        self.assertEqual(cb.recent_quoted(sample), wrap[0] + expected + wrap[1])
        self.assertEqual(cb.recent_quoted(sample), "\"a 'b' 'c' (d)\"")

    def test_blocks_and_group_headers_follow_the_swift_source(self):
        for expr in ('let currentHeader = "This conversation (since \\(clock.string(from: sinceAt))):"',
                     "var blocks: [String] = [header]",
                     "for (index, (conversation, turns)) in keptEarlier.reversed().enumerated() {",   # oldest first
                     "blocks.append(([currentHeader] + keptCurrent.flatMap(\\.lines).map(\\.text))"
                     '.joined(separator: "\\n"))',                                      # this conversation last
                     'let text = blocks.joined(separator: "\\n\\n")',
                     'day = "Earlier today"', 'day = "Yesterday"', 'f.dateFormat = "EEE d MMM"',
                     'return "\\(label), \\(a == b ? a : a + "\u2013" + b):"',
                     # s1025 quality (R1): the newest earlier group, when no This conversation block follows it and
                     # (s1025 r2) it ended within lastLabelSeconds.
                     'let newest = keptCurrent.isEmpty && index == keptEarlier.count - 1',
                     'isLast: newest && input.now.timeIntervalSince(conversation.lastActivity) <= lastLabelSeconds)',
                     'static let lastLabelSeconds: Double = %d * 60' % cb.RECENT_LAST_LABEL_MINUTES,
                     'let label = isLast ? lastLabel + (day == "Earlier today" || day == "Yesterday" ? day.lowercased() '
                     ': day) : day'):
            self.assertIn(expr, self.policy, CHANGED)
        item = {"groups": [
            {"conversation": "earlier", "day": "yesterday", "lines": [{"t": "22:10", "who": "user", "text": "Hi."}]},
            {"conversation": "earlier", "day": "today", "lines": [
                {"t": "12:15", "who": "user", "text": "Price of a Lisbon flight?"},
                {"t": "12:15", "who": "looked_up", "text": "Lisbon flight price"},
                {"t": "12:16", "who": "cancelled"}]},
            {"since": "14:02", "lines": [{"t": "14:05", "who": "user", "text": "Next train to Leeds?"},
                                         {"t": "14:05", "who": "looked_into", "text": "next train London to Leeds"},
                                         {"t": "14:06", "who": "found", "text": "14:33 from King's Cross"}]}]}
        self.assertEqual(cb.render_recent(item, NOW), "\n\n".join([
            "\n".join(cb.RECENT_INTROS["kept"]),
            "Yesterday, 22:10:\n22:10 User: Hi.",
            "Earlier today, 12:15\u201312:16:\n12:15 User: Price of a Lisbon flight?\n"
            "12:15 Looked up: Lisbon flight price\n12:16 Cancelled",
            "This conversation (since 14:02):\n14:05 User: Next train to Leeds?\n"
            "14:05 Looked into: next train London to Leeds\n14:06 Found: \"14:33 from King's Cross\""]))

    def test_older_lookups_line_follows_the_swift_source(self):
        """s1025 r2 fix-up (L1): the older lookups' header line (RecentContextPolicy.olderLookups / build)."""
        self.assertEqual(swift_constant(self.policy, "olderLookupsLead"), cb.RECENT_OLDER_LOOKUPS_LEAD, CHANGED)
        self.assertEqual(swift_constant(self.policy, "olderLookupsAskLead"), cb.RECENT_OLDER_LOOKUPS_ASK_LEAD, CHANGED)
        self.assertIn("static let olderLookupCharacters = %d" % cb.RECENT_OLDER_LOOKUP_CHARS, self.policy, CHANGED)
        self.assertIn("static let maxOlderLookups = %d" % cb.RECENT_OLDER_LOOKUPS_MAX, self.policy, CHANGED)
        # s1025 r2 re-check 2: the ask lead and newest first only when two searches could be meant. s1025 r3: each names
        # someone or something the other does not (outside the common search words) and they share a word; the 24 h
        # block's searches count too.
        small = re.search(r"static let olderLookupsSmallWords: Set<String> = \[([^\]]*)\]", self.policy)
        self.assertIsNotNone(small, CHANGED)
        self.assertEqual(set(re.findall(r'"([^"]*)"', small.group(1))), cb.RECENT_OLDER_LOOKUP_SMALL_WORDS, CHANGED)
        common = re.search(r"static let olderLookupsCommonWords: Set<String> = \[([^\]]*)\]", self.policy)
        self.assertIsNotNone(common, CHANGED)
        self.assertEqual(set(re.findall(r'"([^"]*)"', common.group(1))), cb.RECENT_OLDER_LOOKUP_COMMON_WORDS, CHANGED)
        for expr in ('let blockAsks = keptEarlier.flatMap { $0.1.flatMap(\\.lines) }.compactMap(blockLookupBody)',
                     'blocks[0] += "\\n" + olderLookupsLine(keptLookups, also: blockAsks)',
                     'if olderLookupsConfusable(kept.map { lookupBody($0.text) }, also: also) {',
                     'return olderLookupsAskLead + kept.map(\\.text).joined(separator: "; ") + "."',
                     'return olderLookupsLead + kept.reversed().map(\\.text).joined(separator: "; ") + "."',
                     'for j in all.indices where j > i && couldBothBeMeant(all[i], all[j]) { return true }',
                     'ask.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })',
                     'words.filter { !olderLookupsCommonWords.contains($0) && !$0.contains(where: \\.isNumber) }',
                     'return !na.subtracting(nb).isEmpty && !nb.subtracting(na).isEmpty && !wa.isDisjoint(with: wb)',
                     'for label in ["Looked up: ", "Looked into: "] {',
                     'guard line.kind == .ask, !line.pointer else { return nil }'):
            self.assertIn(expr, self.policy, CHANGED)
        for expr in ('blocks[0] += "\\n" + olderLookupsLine(keptLookups, also: blockAsks)',
                     "var blocks: [String] = [header]",
                     "let body = RecentText.clip(RecentPrivacy.masked(text), olderLookupCharacters)",
                     'out.append(RecentLine(kind: .ask, text: day.string(from: line.at) + ", " + body, at: line.at))',
                     'line.aside == "ask" && line.tool != "show_image" && line.tool != "look" && !line.text.isEmpty',
                     'f.dateFormat = "EEE d MMM"'):
            self.assertIn(expr, self.policy, CHANGED)
        item = {"groups": [{"conversation": "lookups", "lines": [
            {"day": "2026-10-21", "text": "Halden Rue Manchester March tickets"}]}]}
        self.assertEqual(cb.render_recent(item, NOW).split("\n")[-1],
                         cb.RECENT_OLDER_LOOKUPS_LEAD + "Wed 21 Oct, Halden Rue Manchester March tickets.")

    def test_the_item_is_a_user_item_after_the_context_and_the_memory_items(self):
        history = HISTORY.read_text(encoding="utf-8")
        send = between(history, "func recentContextSend(_ prepared: RecentPrepared) {", "\n    }\n")
        self.assertIn("recentSend(.userTextItem(itemId: id, text: redacted))", send, CHANGED)
        events = between(EVENTS.read_text(encoding="utf-8"),
                         "case .userTextItem(let itemId, let text, let previousItemId):", "case .")
        self.assertIn('"role": "user"', events, CHANGED)
        self.assertIn('[["type": "input_text", "text": .string(text)]]', events, CHANGED)
        self.assertEqual(cb.render_items([{"kind": "recent_conversation", "groups": [
            {"lines": [{"t": "14:10", "who": "user", "text": "x"}]}]}], NOW)[0][0], "user")
        self.assertEqual(cb.item_create("user", "x")["item"],
                         {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "x"}]})
        # openCall: the context block, then the memory items, then RECENT CONVERSATION (a renewal: the same order
        # inside its standby block). convbench sends the instructions first and a scenario's items in order.
        open_call = between(SESSION.read_text(encoding="utf-8"), "func openCall(kind: CallKind", "\n    }\n")
        at = [open_call.index(s) for s in ("sendContextNow()", "memoryAfterConnect(kind: kind)",
                                           "sendRecentContext(kind: RecentContextKind(kind))")]
        self.assertEqual(at, sorted(at), CHANGED)
        for scn in cb.load_scenarios(cb.SCENARIO_DIR):
            for v in cb.expand_variants(scn):
                kinds = [i.get("kind") for i in v.get("items") or []]
                if "recent_conversation" in kinds and "memory_auto" in kinds:
                    self.assertLess(kinds.index("memory_auto"), kinds.index("recent_conversation"), cb.variant_key(v))


class HistoryLineAndContextBlock(unittest.TestCase):
    src = RECENT.read_text(encoding="utf-8")
    history_line = between(src, "enum RecentHistoryLine {", "\n}\n")

    def test_history_lines_equal_recent_history_line(self):
        self.assertEqual(cb.HISTORY_LINES, {"kept": swift_constant(self.history_line, "kept"),
                                            "off_record": swift_constant(self.history_line, "offRecord"),
                                            "locked": swift_constant(self.history_line, "locked")}, CHANGED)
        # The founder's phone (History on, the archive open): the kept line, and no Background line.
        self.assertIn("case .ok: return kept", self.history_line, CHANGED)
        self.assertIn("!(flagOn && (access == .ok || access == .memoryOff))", self.history_line, CHANGED)
        self.assertEqual(cb.DEFAULT_PHONE_CONTEXT["history_line"], "kept")
        self.assertIsNone(cb.DEFAULT_PHONE_CONTEXT["background"])

    def test_build_context_and_send_context_now_are_the_merged_ones(self):
        controls = CONTROLS.read_text(encoding="utf-8")
        build = between(controls, "func buildContext() -> ConversationContext {", "\n    }\n")
        for expr in ("background: recentBackground()", "modeLine: AddressingRules.modeLine(strict: experience.strictMode)",
                     "historyLine: recentHistoryLine()"):
            self.assertIn(expr, build, CHANGED)
        send = between(controls, "func sendContextNow() {", "\n    }\n")
        self.assertIn("AddressingRules.sessionInstructions(base: base, context: text, strict: experience.strictMode)",
                      send, CHANGED)
        self.assertEqual(Path(cb.addressing.__file__).resolve(), (HERE / "voicebench" / "addressing.py").resolve())
        self.assertTrue(cb.render_context({}, NOW).endswith("\nMode: " + cb.addressing.MODE_LINE))
        self.assertTrue(cb.render_context({}, NOW, strict=True).endswith("\nMode: " + cb.addressing.MODE_LINE_STRICT))

    def test_context_line_order_follows_conversation_context_render(self):
        render = between(POLICY.read_text(encoding="utf-8"), "func render() -> String {", "\n    /// Patch M5 (SPEC")
        build = between(render, "func build(outside: Bool = false) -> String {", 'return out.joined(separator: "\\n")')
        # W2 leave-now L7: the leave line (budgetedLeave, dropped first; urgentLeave, outside the budget like the History
        # line). buildContext fills it (test_build_context_fills_the_leave_line_...).
        # Responsive round (fast-reply): the lines that rarely change first; the card, the Tasks lines and "Now:" last; Mode
        # stays the block's last line. Fix-up (the skeptic's should-fix 4): the lines the budget drops (memory, the schedule,
        # Background, the leave line) follow the ones it never drops, the last-dropped first.
        # W2 capture C10: the capability lines right after the device lines (outside the budget).
        swift_order = ['"## Context"', "profileLines", "historyLine", "discretionLines", '"Near: ', "deviceLines",
                       "capabilities", "[lensLine, micLine]", '"MEMORY (relevant): "', "schedule",
                       '"Background (may be stale): ', "budgetedLeave", "urgentLeave", '"Lens shows: ', '"Pending: ', '"Now: ',
                       '"Mode: ']
        at = [build.index(s) for s in swift_order]
        self.assertEqual(at, sorted(at), CHANGED)
        # Outside the budget: the History line, an urgent leave line and (W2 capture C10) the capability lines.
        self.assertIn("return historyLine == nil && urgentLeave == nil && capabilities.isEmpty ? text : build(outside: true)",
                      render, CHANGED)
        fields = {"profile_lines": ["User: Alex."], "near": "London", "schedule": "Schedule: next 15:00 Call.",
                  "device_lines": ["Weather: 12°C."], "lens_line": "Lens: on.", "mic_line": "Mic: glasses.",
                  "lens_shows": "a card", "pending": "1 check", "memory_lines": ['m_1 "x"'], "background": "b",
                  "discretion_lines": ["Output: lens only."]}
        lines = cb.render_context(fields, NOW).split("\n")
        python_order = ["## Context", "User: Alex.", cb.HISTORY_LINES["kept"], "Output: lens only.", "Near: London.",
                        "Weather: 12°C.", "Lens: on. Mic: glasses.", 'MEMORY (relevant): m_1 "x"',
                        "Schedule: next 15:00 Call.", "Background (may be stale): b", "Lens shows: a card",
                        "Pending: 1 check", "Mode: " + cb.addressing.MODE_LINE]
        self.assertEqual([line for line in lines if line in python_order], python_order)
        self.assertTrue(lines[-2].startswith("Now: "), lines[-2])

    def test_build_context_fills_the_leave_line_and_nothing_else_does(self):
        """W2 leave-now L9 fills ConversationContext's leave line in buildContext, from the latched line (the
        addOns.leaveLine hook), with the title and place only when Memory is on and the conversation is on the record
        (the schedule line's gate). leaveUrgent, the context field alone, is named nowhere else outside
        ConversationPolicy.swift, so a later fill elsewhere breaks this pin. The mirror's leave_line / leave_urgent are
        empty by default, as when no trip with a place is ahead (AppModel wires the hook in L11)."""
        build = between(CONTROLS.read_text(encoding="utf-8"), "func buildContext() -> ConversationContext {", "\n    }\n")
        for expr in ("let leave = addOns.leaveLine?(Date(), experience.memoryEnabled && !offRecord)",
                     "leaveLine: leave?.text, leaveUrgent: leave?.urgent ?? false"):
            self.assertIn(expr, build, CHANGED)
        policy = POLICY.resolve()
        filled = sorted(str(p.relative_to(APP)) for p in APP.rglob("*.swift")
                        if p.resolve() != policy and re.search(r"\bleaveUrgent\b", p.read_text(encoding="utf-8")))
        self.assertEqual(filled, ["Conversation/ConversationController+Controls.swift"], CHANGED)
        self.assertIsNone(cb.DEFAULT_PHONE_CONTEXT["leave_line"], CHANGED)
        self.assertIs(cb.DEFAULT_PHONE_CONTEXT["leave_urgent"], False, CHANGED)

    def test_the_capability_line_is_the_swift_one_placed_after_the_device_lines_outside_the_budget(self):
        """W2 capture C10 (critique M6): buildContext fills ConversationContext.capabilityLines from the capture
        (captureCapabilityLines: CaptureMessage.capabilityLine while Add from camera and Seeing are on and capture_event is
        not pinned). Add from camera ships off, so the mirror has no line by default; a scenario's "capture" is the Swift
        line, word for word. render() puts it right after the device lines and outside the 150-token budget, so it pushes
        nothing out."""
        build = between(CONTROLS.read_text(encoding="utf-8"), "func buildContext() -> ConversationContext {", "\n    }\n")
        self.assertIn("capabilityLines: captureCapabilityLines())", build, CHANGED)
        swift = between(CAPTURE_POLICY.read_text(encoding="utf-8"), "static func capabilityLine(", "\n    }")
        self.assertIn("guard captureOn, seeingOn, !capturePinned else { return nil }", swift, CHANGED)
        self.assertEqual("".join(swift_literals(swift)), cb.CAPTURE_CAPABILITY_LINE, CHANGED)
        render = between(POLICY.read_text(encoding="utf-8"), "func render() -> String {", "\n    /// Patch M5 (SPEC")
        self.assertIn("let capabilities = capabilityLines.filter { !$0.isEmpty }", render, CHANGED)
        self.assertIn("if outside { out.append(contentsOf: capabilities) }", render, CHANGED)
        self.assertEqual(cb.DEFAULT_PHONE_CONTEXT["capability_lines"], [], "Add from camera ships off: no line")
        self.assertNotIn(cb.CAPTURE_CAPABILITY_LINE, cb.render_context({}, NOW))
        lines = cb.render_context({"capability_lines": ["capture"]}, NOW).split("\n")
        self.assertEqual(lines[lines.index("Weather: 12°C, light rain; dry from 16:00.") + 1], cb.CAPTURE_CAPABILITY_LINE)
        memory = [f'm_{i} "{"x" * 30}"' for i in range(8)]
        without = cb.render_context({"memory_lines": memory}, NOW)
        with_line = cb.render_context({"memory_lines": memory, "capability_lines": ["capture"]}, NOW)
        self.assertEqual(with_line.replace(cb.CAPTURE_CAPABILITY_LINE + "\n", ""), without, "it pushes nothing out")

    def test_the_leave_line_is_placed_dropped_and_capped_as_render_does(self):
        """ConversationContext.render(): a leave line goes right after the schedule line (and Background, when there is one:
        the fast-reply fix-up puts the lines the budget drops after the ones it never drops, the last-dropped first). Not
        urgent, it is the first line the budget drops (before the background); urgent, it is left out of the budget, put
        back at the same place and held to urgentLeaveMaxTokens (cappedLeaveLine), so it never pushes another line out."""
        src = POLICY.read_text(encoding="utf-8")
        cap = int(re.search(r"static let urgentLeaveMaxTokens = (\d+)", src).group(1))
        self.assertEqual(cb.URGENT_LEAVE_MAX_TOKENS, cap, CHANGED)
        render = between(src, "func render() -> String {", "\n    /// Patch M5 (SPEC")
        self.assertIn("if budgetedLeave != nil { budgetedLeave = nil }\n            else if background != nil", render, CHANGED)
        self.assertIn("let urgentLeave = leaveUrgent ? leave.map(Self.cappedLeaveLine) : nil", render, CHANGED)
        schedule = "Schedule: next 10:00 ML lecture."
        line = ("Leave: by 09:41 for 10:00 ML lecture, Bush House; 14 min walk (Apple Maps 09:35). "
                "Say clock times for leave questions; no search.")
        urgent = line + " Mention only if asked."
        lines = cb.render_context({"schedule": schedule, "leave_line": line}, NOW).split("\n")
        self.assertEqual(lines[lines.index(schedule) + 1], line)
        lines = cb.render_context({"schedule": schedule, "leave_line": urgent, "leave_urgent": True}, NOW).split("\n")
        self.assertEqual(lines[lines.index(schedule) + 1], urgent)
        lines = cb.render_context({"leave_line": line}, NOW).split("\n")
        self.assertEqual(lines[lines.index("Lens: on. Mic: glasses.") + 1], line,
                         "no schedule: right after the lens line, the last of the lines the budget never drops")
        lines = cb.render_context({"schedule": schedule, "background": "b", "leave_line": line}, NOW).split("\n")
        self.assertEqual(lines[lines.index(schedule) + 1:lines.index(line) + 1], ["Background (may be stale): b", line],
                         "with Background, after it")
        # A background that fits only without the leave line: the non-urgent line goes, the background stays; urgent,
        # both stay (the leave line is outside the budget).
        fits = [n for n in range(1, 600)
                if "Background (may be stale): " + "b" * n in cb.render_context({"background": "b" * n}, NOW)
                and line not in cb.render_context({"background": "b" * n, "leave_line": line}, NOW)]
        self.assertTrue(fits, "some background fits only without the leave line")
        background = "Background (may be stale): " + "b" * fits[-1]
        crowded = cb.render_context({"background": "b" * fits[-1], "leave_line": line}, NOW)
        self.assertIn(background, crowded)
        self.assertNotIn(line, crowded)
        both = cb.render_context({"background": "b" * fits[-1], "leave_line": urgent, "leave_urgent": True}, NOW)
        self.assertIn(background, both)
        self.assertIn(urgent, both)
        # Held to the cap, cut at a word.
        long = "Leave: by 09:41 for 10:00 " + "Advanced Machine Learning Systems " * 6
        out = [x for x in cb.render_context({"leave_line": long, "leave_urgent": True}, NOW).split("\n") if x.startswith("Leave:")]
        self.assertEqual(len(out), 1)
        capped = out[0]
        self.assertTrue(capped.endswith("…"), capped)
        self.assertLessEqual(cb.estimate_tokens(capped), cap)
        kept = capped[:-1].split(" ")
        words = long.split()
        self.assertEqual(kept, words[:len(kept)], "a word prefix")
        self.assertGreater(cb.estimate_tokens(" ".join(words[:len(kept) + 1]) + "…"), cap, "one more word would not fit")


class QuickResultMessage(unittest.TestCase):
    """s1025 quality (L2): the quoted quick result names the model's own search and asks it to finish the wearer's
    request; the D6 frame is one text in the quick lane and the router."""
    src = QUICK.read_text(encoding="utf-8")
    quick = between(src, "enum QuickMessage {", "\n// MARK: - Build A: promotion")

    def test_frame_and_closing_line_equal_the_swift_source(self):
        self.assertEqual(swift_constant(self.quick, "frame"), cb.TOOL_RESULT_FRAME, CHANGED)
        self.assertEqual(swift_constant(between(ROUTER.read_text(encoding="utf-8"), "/// Prefix of every injected "
                                                "tool-result message", "/// Bounded tool-result text"),
                                        "toolResultFrame"), cb.TOOL_RESULT_FRAME, CHANGED)
        self.assertEqual(swift_constant(self.quick, "continuationLine"), cb.CONTINUATION_LINE, CHANGED)
        body = between(self.quick, "static func result(callId: String", "\n    }\n")
        self.assertIn(' for your search \\"', body, CHANGED)
        self.assertIn("text += continuationLine + \"\\n\"", body, CHANGED)
        msg = cb.quick_result_message("c1", "fares", {"answer": "From £74."}, number=1)
        self.assertTrue(msg.startswith(cb.TOOL_RESULT_FRAME + "quick_result c1 (task 1) for your search \"fares\". "))
        self.assertIn("\n" + cb.CONTINUATION_LINE + "\nResult (quoted):", msg)
        self.assertNotIn("the wearer's question", msg)

    def test_no_card_line_equals_the_swift_source(self):
        """Responsive round 2 (S1031 finding 5): CardFallback.noCardLine asks for the words first and the card in the
        same response (the card-only reply it got before needed a second create); the mirror sends the same words."""
        fallback = (APP / "Conversation" / "Logic" / "CardFallback.swift").read_text(encoding="utf-8")
        card_fallback = between(fallback, "enum CardFallback {", "\n// MARK: - Patch M4: speech never becomes lens text")
        self.assertEqual(swift_constant(card_fallback, "noCardLine"), cb.NO_CARD_LINE, CHANGED)
        self.assertIn("Say the answer first", cb.NO_CARD_LINE)
        self.assertIn("in the same response", cb.NO_CARD_LINE)

    def test_swap_detector_and_note_equal_the_swift_source(self):
        """s1025 quality (L3): QuerySwap's word sets and QuickMessage.swapNote, and where the note goes."""
        swap = between(self.src, "enum QuerySwap {", "\n}\n")
        for name, mirror in (("ignored", cb.SWAP_IGNORED), ("generalSubjects", cb.SWAP_GENERAL),
                             ("subjectSlot", cb.SWAP_SLOT), ("actOrEventWords", cb.SWAP_ACT_OR_EVENT)):
            body = between(swap, f"static let {name}: Set<String> = [", "]")
            self.assertEqual(set(swift_literals(body)), set(mirror), f"{name}: {CHANGED}")
        note = between(self.quick, "static func swapNote(_ swap: QuickSwap) -> String {", "\n    }\n")
        text = "".join(swift_literals(note.split("return ", 1)[1]))
        expected = text.replace("\\(dropped)", "kettle").replace("\\(generic)", "concert")
        self.assertEqual(cb.swap_note(["kettle"], ["concert"]), expected, CHANGED)
        body = between(self.quick, "static func result(callId: String", "\n    }\n")
        # Responsive round (bg-search): a result asked before his latest words gets its lead-in instead of the note, and a
        # comparison said in parts its own line instead of the continuation line (71fa695). The bench sends neither: it
        # says every result in the asking turn, and a comparison whole. For its results the note still comes right
        # before the continuation line, as the mirror (quick_result_message) has it.
        self.assertIn("if movedOn { text += spokenSinceLine + \"\\n\" } else if let swap { text += swapNote(swap) + \"\\n\" }\n"
                      "            if let comparison {\n"
                      "                if let line = comparisonLine(comparison) { text += line + \"\\n\" }\n"
                      "            } else {\n"
                      "                text += continuationLine + \"\\n\"\n"
                      "            }", body, CHANGED)
        for transcript, query, want in (
                ("Price for kettle tickets in March in Leeds", "concert tickets March Leeds price range",
                 (["kettle"], ["concert"])),
                ("How much is a flat white at Pret near me", "Pret flat white price", None),
                ("When does the next train to Manchester leave?", "next train London to Manchester departures", None),
                ("How much are Marlow Fen tickets tonight in Leeds?", "Marlow Fen concert tickets Leeds price", None)):
            self.assertEqual(cb.query_swap(transcript, query), want, transcript)
        # s1025 r2: the note needs the left-out word in the subject slot with an act or event word added, or a result
        # naming none of the asked words (QuerySwap.detect(transcript:query:result:)).
        for transcript, query, result, want in (
                ("Price for kettle tickets in March in Leeds", "concert tickets March Leeds price range",
                 "Concert tickets in Leeds cost £10 to £150.", (["kettle"], ["concert"])),
                ("Is the Hare and Hounds open?", "Hare and Hounds pub opening hours",
                 "The Hare and Hounds is open until 11 pm tonight.", None),
                ("Who's playing in Leeds tonight?", "Leeds concert tonight", "Concert tickets in Leeds cost £10 to £150.",
                 None),
                ("Is dish room busy right now?", "restaurant busy right now",
                 "Restaurants near you are usually quietest before 6 pm.", (["dish", "room"], ["restaurant"])),
                ("Price for kettle tickets in March in Leeds", "venue tickets March Leeds price",
                 "Leeds venue tickets cost £20 in March.", None)):
            self.assertEqual(cb.query_swap(transcript, query, result), want, transcript)
        detect = between(swap, "static func detect(transcript: String?, query: String, result: String? = nil)",
                         "\n    }\n")
        for expr in ("let slot = inSubjectSlot(dropped, transcript: transcript) && generic.contains(where: actOrEventWords.contains)",
                     "let general = result.map { !names(contentWords(transcript), in: $0) } ?? false",
                     "guard slot || general else { return nil }"):
            self.assertIn(expr, detect, CHANGED)
        msg = cb.quick_result_message("c1", "concert tickets March Leeds price range", {"answer": "From £10."},
                                      transcript="Price for kettle tickets in March in Leeds")
        self.assertIn(cb.swap_note(["kettle"], ["concert"]) + "\n" + cb.CONTINUATION_LINE, msg)
        self.assertNotIn("left out", cb.quick_result_message("c1", "q", {"answer": "a"}, transcript=None))


class RenewalHandoverHead(unittest.TestCase):
    def test_head_and_recent_line_equal_the_swift_source(self):
        src = HANDOVER.read_text(encoding="utf-8")
        context = between(src, "static func context(topic: String?", "\n    }\n")
        self.assertEqual("".join(swift_literals(between(context, "var head = ", "if recentItem {"))), cb.HANDOVER_HEAD,
                         CHANGED)
        self.assertEqual(swift_literals(between(context, "if recentItem {", "}")), [cb.HANDOVER_RECENT_LINE], CHANGED)
        build = between(SESSION.read_text(encoding="utf-8"), "func buildHandover() -> String {", "\n    }\n")
        for expr in ("let covered = recentCoversCurrentConversation", "let lines = covered ? [] :", "recentItem: covered"):
            self.assertIn(expr, build, CHANGED)
        this = {"kind": "recent_conversation", "groups": [{"lines": [{"t": "14:10", "who": "user", "text": "x"}]}]}
        self.assertEqual(cb.render_items([{"kind": "handover", "topic": "Trains"}, this], NOW)[0],
                         ("user", cb.HANDOVER_HEAD + cb.HANDOVER_RECENT_LINE + "Topic: Trains"))


if __name__ == "__main__":
    unittest.main()
