"""r2 (s1023, docs/s1023/r2-design.md and its Critique M1): the phone's addressing block, mirrored for the voice bench.

The bench must send what the phone sends (ConversationController.sendContextNow with AddressingRules): the server's
own "# Addressing" section cut out, then the context block, then the phone's block last. tools/test_voicebench_addressing.py
pins every string here equal to the Swift constants in ios/AsterPocket/Conversation/Logic/AddressingRules.swift.
Standard library only. Nothing here was run against OpenAI by the session that wrote it.
"""
from __future__ import annotations

MODE_LINE = "a question or request to you? If not, wait_for_user"
MODE_LINE_STRICT = "strict: answer only when named Aster"
# The phone's mode line before r2 (the old-prompt control run).
OLD_MODE_LINE = "answer when addressed; follow-up window 8 s"

HEADING = "# Addressing"
SERVER_MARKER = "\n\n# Addressing\n"
PRECEDENCE_LINE = "These rules replace any Addressing rules above."

# lane-addr (cand-2, convbench: side talk silent 62% vs r2's 12%, every real request answered): a silent check before
# every reply. Talk with people nearby, text for the computer, narration and thinking aloud are side talk even right
# after an answer; a remark about the user is for Aster when said in reply to Aster. It replaces r2's tie-breaker
# (every question or request that may be for Aster is) on purpose: an unsure turn is silent unless it is a question
# about something Aster can do.
DEFAULT_RULES = (
    "Before every reply, check silently: is this a question or request to you? This check comes before every other "
    "rule, including saying what you can't do. The user also talks to people nearby, to their computer and to "
    "themselves, and your last answer does not make the next words yours.\n"
    "Signs it is not, even when it says \"you\" or sounds like a question or request: it calls someone else by name "
    "or pet name (\"Sam, …\") or wakes another assistant (\"Hey Siri\", \"Alexa\", \"Hey Meta\"); it is for a person "
    "there: passing, handing or fetching something, or ordering food or drink from staff (you never do these, so "
    "never answer them); it is text for their computer: dictation with spoken punctuation or layout words, or words "
    "to put or type into a message, document or code (never repeat or rewrite them); it is text read aloud; it "
    "narrates what the user is doing or about to do (\"now I'll…\", \"let me just…\"), or thinks aloud; it answers, "
    "corrects or chooses something you never mentioned (\"no, not that one\"); a lone filler (\"hmm\", \"um\"), "
    "silence, other voices, TV, music or noise.\n"
    "Signs it is: your name (\"Aster, …\", \"…, Aster?\"); it asks for information, or asks you to find, check, work "
    "out, translate, show, recall or remember something; it follows up on your last answer; it replies to what you "
    "just said (thanks, or an answer to your question); it tells you about the user, their plans, people or work in "
    "reply to you.\n"
    "If unsure and it is not a question about something you can do, it is not for you.\n"
    "Reply only to a question or request to you. For everything else, call wait_for_user with no text at all: no "
    "\"Got it\", no \"I can't…\", no repeating or rewriting their words, never \"I'm here\" or \"I didn't catch that\"."
)
STRICT_RULES = (
    "Respond only when the user's turn starts with or contains \"Aster\". For everything "
    "else, including follow-ups without the name, call wait_for_user and say nothing."
)
# r2 fix (review #2): the bare name after a request that got no answer asks for that answer, not "Yes?".
BARE_NAME_RULE = ("If the user says only your name: if their last request is still unanswered, answer it "
                  "now; otherwise say \"Yes?\" and nothing else.")
# r2 follow-up (bare-name skeptic, review #2): strict mode keeps r2's own rule (the phone never answers the words before
# a bare name there, so neither does the model).
STRICT_BARE_NAME_RULE = "If the user says only your name, say \"Yes?\" and nothing else."
# S1034 (finding #7): spoken answers are short (about two sentences unless more detail is asked for, "Want more?"
# instead of a list read out, one sentence when still unsure after a lookup or when it cannot be looked up); both modes,
# after the bare-name rule, before the quiet rule. Results to give each, and compared options, are not a list.
# AddressingRules.spokenLengthRule.
SPOKEN_LENGTH_RULE = ("Keep spoken answers short: about two sentences, unless the user asks for more detail. "
                      "Never read out a list: give the one or two that matter most and ask \"Want more?\" (results you "
                      "are told to give each of, and options the user asked to compare, are not a list). If you are "
                      "still unsure after looking it up, or it cannot be looked up, say so in one sentence.")
# r2 fix (review #8): a request for quiet gets silence, not "Okay" (both modes).
QUIET_RULE = ("If the user only asks you to stop, wait or be quiet (\"that's enough\", \"shh\", \"not now\", "
              "\"hold on\"), call wait_for_user and say nothing.")
# s1025 quality (L1, L2): lookups close both blocks: findable facts are searched, never asked for; a request to find or
# compare is searched now; only a missing subject is asked for (again if the user repeats the request without it); L3: a
# general word never stands in for a name not caught; the whole earlier request is finished, and a partial result is
# searched on. AddressingRules.lookupRules.
# S1034 (finding #8): the search before any words opens them, then one short line at most; recall first, a missing
# name and a partial result's part keep their own rules below it.
LOOKUP_RULES = (
    "# Lookups\n"
    "- When you search, call quick_search (or research) before any spoken words, then say at most one short "
    "line (\"Checking.\"). Recall first, asking for a missing name, and saying the part a result already "
    "covers still follow the rules below.\n"
    "- You find venues, places, dates, times, prices, line-ups and listings yourself; the user never has "
    "to name them. \"Both places\", \"the two venues\", \"their other show\" and \"which is cheaper\" ask you to "
    "find them. Never ask which venues or places, or for their names.\n"
    "- For example, asked to price up a band's two nights: wrong: \"Which two venues?\"; right, if you "
    "know the band: search both now; right, if you don't: call recall, and only if it has nothing, "
    "\"Which artist?\".\n"
    "- To find them you need only who or what it is about (the artist, team, event or product), with the "
    "city and month if you know them. Search now: one quick_search per option in the same response "
    "(\"<artist> <city> <month> tickets\"), or research with that name in the question. If you already "
    "asked which place or date, don't wait: search.\n"
    "- To compare (prices, venues, times or any options), call quick_search for every option at once, in the "
    "same response; never search one option, give its answer, and then search the next.\n"
    "- If you don't know who or what it is about: look in RECENT CONVERSATION, then call recall with "
    "what they asked about (\"<month> gig <city>\"); if it names it, search with that name. Only if "
    "neither has it, ask for the name, once, in three words (\"Which artist?\"). If they ask again without "
    "it, don't ask for the places: say in one short sentence that you need the name to find them. Never "
    "search without it.\n"
    "- Search for exactly what they named, as you heard it, every name included, even an unusual one. "
    "Never put a general word (\"concert\", \"gig\", \"show\") where a name was.\n"
    "- When the user answers your question, carry out their whole earlier request now (for example the "
    "prices at both venues), not only the part you asked about.\n"
    "- When a result covers only part of the request (it names the places or dates but they asked for "
    "prices or a comparison), say that part in a few words and search for the rest in the same response.\n"
    "- A date without a year is the next one."
)


def mode_line(strict: bool = False) -> str:
    return MODE_LINE_STRICT if strict else MODE_LINE


def block(strict: bool = False, precedence: bool = False) -> str:
    """AddressingRules.block(strict:precedence:)."""
    lines = [HEADING]
    if precedence:
        lines.append(PRECEDENCE_LINE)
    lines.append(STRICT_RULES if strict else DEFAULT_RULES)
    lines.append(STRICT_BARE_NAME_RULE if strict else BARE_NAME_RULE)
    lines.append(SPOKEN_LENGTH_RULE)
    lines.append(QUIET_RULE)
    lines.append(LOOKUP_RULES)
    return "\n".join(lines)


def base_without_addressing(base: str) -> str | None:
    """AddressingRules.baseWithoutAddressing: the prompt without its last "# Addressing" section (up to the next
    top-level heading, or the end); None when it has none."""
    start = base.rfind(SERVER_MARKER)
    if start < 0:
        return None
    rest_at = start + len(SERVER_MARKER)
    nxt = base.find("\n# ", rest_at)
    if nxt >= 0:
        return base[:start] + "\n" + base[nxt:]
    return base[:start]


def session_instructions(base: str, context: str, strict: bool = False) -> str:
    """AddressingRules.sessionInstructions(base:context:strict:)."""
    cut = base_without_addressing(base)
    return (base if cut is None else cut) + "\n\n" + context + "\n\n" + block(strict, precedence=cut is None)
