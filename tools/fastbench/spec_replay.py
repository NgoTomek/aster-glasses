#!/usr/bin/env python3
"""Fast answers replay (R-I): the lookup detector and the strict match, replayed on the founder's own journal lines.

Usage:
    python3 tools/fastbench/spec_replay.py                  # every journal (conv-*.jsonl) under the devicelogs folder
    python3 tools/fastbench/spec_replay.py PATH [PATH ...]  # journal files, or folders searched for them
    options: --json · --strict (fire only when the line names Aster) · --city CITY --country CC (the place a spec
             request would send; without it no city or country word is neutral) · --rules PATH · --dump

What it is (docs/wave2/fast-answers-design.md §5.1, §5.2, §12.1 R-I and §12.4, with critique A2, A3, A6, A7, C and
leave-now B): the Python port of FastAnswerIntent.classify, query(from:), containsPrivateData, SpeculativeMatch and
FastAnswerRules.freshnessClass. It reads the app's own FastAnswerRules.json by path, so both ports use one set of
lists; its "_doc" block states the algorithm both follow. tools/fixtures/fast_answer_cases.json pins both.

What it reports, counts and ratios only:
  - detector precision: of the wearer lines the detector fires on, the share the model searched (quick_search) for
    the same item (bar 0.7);
  - adoption: of the lines the model searched, the share whose first matching quick_search query adopts the
    speculative search the line fired (bar 0.5);
  - adoptions naming something he did not say: an adopted model query with a capitalised word or a number that the
    spec's search did not carry (not one of its words, a stem or an alias of one, or neutral) - the audit of the fuzzy
    match (bar 0);
  - recall, fires on lines the journal marks as side talk, skip reasons, miss reasons, and the same counts split by
    spoken length (of the step-1 text: le30 / le60 / le100 / gt100 characters) and by A7 freshness class.
The journal links a quick_search call to the wearer item through its response row. Private, memo and late lines are
not replayed (the app never fires on them). Not modelled: the app parsers (the replay may fire on a weather, calendar
or leave ask the phone would claim, so precision errs low), the 30 s book across turns, results and their timing.
Bars read PASS, FAIL or NO DATA (nothing to judge), never a guess. They are judged on the exact counts; the table cuts
each share to two decimals (never rounds it up), so a share just under its bar never prints as the bar.

Privacy: stdout carries counts, ratios and codes only, never a line or a query. --dump writes the per-line verdicts
(his words and the model's queries) to ~/Library/Caches/aster-work/devicelogs/<stamp>/fast_replay.md for a local
review: the journal's pull folder when it is one, else a fresh stamp folder. It is never committed.
Standard library only (Python 3.9+).
"""

from __future__ import annotations

import argparse
import datetime as _dt
import json
import re
import sys
import unicodedata
from collections import Counter
from dataclasses import dataclass, field
from fractions import Fraction
from pathlib import Path
from typing import Any, Callable, Dict, Iterable, List, Optional, Sequence, Set, Tuple

ROOT = Path(__file__).resolve().parents[2]
RULES_PATH = ROOT / "ios" / "AsterPocket" / "Conversation" / "Logic" / "FastAnswerRules.json"
DEVICELOGS = Path.home() / "Library" / "Caches" / "aster-work" / "devicelogs"

LIST_KEYS = ("leading", "trailing", "name", "name_variants", "cancel_tails", "request_phrases", "question_starts",
             "time_words", "general_forms", "errand_phrases", "memory_phrases", "picture_phrases", "look_phrases",
             "record_phrases", "assistant_wake_words", "greeting_words", "person_names", "possessive_brands",
             "place_prefixes", "personal_words", "anaphora_words", "existential_be", "compound_joiners",
             "private_keywords", "stopwords", "neutral", "relative_days", "months")
LIMIT_KEYS = ("min_words", "query_max_chars", "keyword_over_chars", "keyword_max_words", "skip_over_chars",
              "anaphora_max_content", "high_min_content", "medium_min_content", "reverse_min", "reverse_min_compound",
              "fuzzy_min_chars", "stem_min_chars", "stem_min_root", "digit_run_private", "card_min_digits",
              "card_max_digits", "phone_min_digits")
FRESHNESS_CLASSES = ("line_status", "news_live", "day_relative")
PATTERN_KEYS = ("email", "spoken_email", "digit_run", "greeting_name", "leading_name", "possessive", "year", "day_number")
STEM_SUFFIXES = ("ing", "ed", "es", "s")
EXISTENTIAL_WORD = "there"


class RulesError(Exception):
    """FastAnswerRules.json is missing or does not have the shape both ports expect."""


# ------------------------------------------------------------------------------------------------------ the text

def normalise(text: str) -> str:
    """VoiceCommandParser.normalise, then diacritics folded: lowercase, curly apostrophes straightened, everything but
    letters, marks, decimal digits and apostrophes made a space, single spaces; "Prêt" reads "pret"."""
    t = text.lower().replace("’", "'").replace("‘", "'")
    kept = "".join(ch if ch == "'" or unicodedata.category(ch)[0] in "LM" or unicodedata.category(ch) == "Nd" else " "
                   for ch in t)
    folded = "".join(ch for ch in unicodedata.normalize("NFD", kept) if unicodedata.category(ch) != "Mn")
    return " ".join(unicodedata.normalize("NFC", folded).split())


def contains(text: str, phrase: str) -> bool:
    return f" {phrase} " in f" {text} "


def starts(text: str, phrase: str) -> bool:
    return text == phrase or text.startswith(phrase + " ")


def ends(text: str, phrase: str) -> bool:
    return text == phrase or text.endswith(" " + phrase)


def positions(tokens: Sequence[str], phrase: Sequence[str]) -> List[int]:
    n = len(phrase)
    return [i for i in range(len(tokens) - n + 1) if list(tokens[i:i + n]) == list(phrase)] if n else []


def has_digit(token: str) -> bool:
    return any(ch.isdigit() for ch in token)


# ----------------------------------------------------------------------------------------------------- the rules

def _strings(value: Any, where: str) -> List[str]:
    if not isinstance(value, list) or not value or not all(isinstance(v, str) and v for v in value):
        raise RulesError(f"{where}: expected a non-empty list of strings")
    return value


def phrase_lists(raw: Dict[str, Any]) -> Iterable[Tuple[str, List[str]]]:
    """Every list of phrases in the rules file (each must already be in normal form). Not raw_price_cues or codes."""
    for key in LIST_KEYS:
        yield key, raw[key]
    for group, phrases in raw["cue_groups"].items():
        yield f"cue_groups.{group}", phrases
    for group, words in raw["synonym_groups"].items():
        yield f"synonym_groups.{group}", words
    for i, forms in enumerate(raw["aliases"]):
        yield f"aliases[{i}]", forms
    for country, words in raw["country_words"].items():
        yield f"country_words.{country}", words
    for cls in FRESHNESS_CLASSES:
        yield f"freshness.{cls}", raw["freshness"][cls]
    yield "phrase_synonyms (phrases)", list(raw["phrase_synonyms"])
    yield "phrase_synonyms (tokens)", sorted(set(raw["phrase_synonyms"].values()))


def _longest_first(phrases: Iterable[str]) -> List[str]:
    return sorted(set(phrases), key=lambda p: (-len(p), p))


class Rules:
    """FastAnswerRules.json, checked and indexed."""

    def __init__(self, raw: Dict[str, Any]):
        if not isinstance(raw, dict) or raw.get("version") != 1:
            raise RulesError("version: expected 1")
        for key in LIST_KEYS:
            _strings(raw.get(key), key)
        limits = raw.get("limits")
        if not isinstance(limits, dict) or any(not isinstance(limits.get(k), (int, float)) or isinstance(limits.get(k), bool)
                                               for k in LIMIT_KEYS):
            raise RulesError("limits: every limit must be a number")
        groups = raw.get("cue_groups")
        if not isinstance(groups, dict) or not groups:
            raise RulesError("cue_groups: expected groups of phrases")
        for name, phrases in groups.items():
            _strings(phrases, f"cue_groups.{name}")
        _strings(raw.get("raw_price_cues"), "raw_price_cues")
        syn = raw.get("phrase_synonyms")
        if not isinstance(syn, dict) or not all(isinstance(k, str) and isinstance(v, str) and k and v for k, v in syn.items()):
            raise RulesError("phrase_synonyms: expected phrase -> token")
        if not isinstance(raw.get("synonym_groups"), dict) or not raw["synonym_groups"]:
            raise RulesError("synonym_groups: expected groups of words")
        for name, words in raw["synonym_groups"].items():
            _strings(words, f"synonym_groups.{name}")
        if not isinstance(raw.get("aliases"), list) or not raw["aliases"]:
            raise RulesError("aliases: expected groups of forms")
        for i, forms in enumerate(raw["aliases"]):
            _strings(forms, f"aliases[{i}]")
        if not isinstance(raw.get("country_words"), dict):
            raise RulesError("country_words: expected country -> words")
        for country, words in raw["country_words"].items():
            _strings(words, f"country_words.{country}")
        fresh = raw.get("freshness")
        if not isinstance(fresh, dict) or fresh.get("order") != list(FRESHNESS_CLASSES):
            raise RulesError("freshness.order: expected line_status, news_live, day_relative")
        for cls in FRESHNESS_CLASSES:
            _strings(fresh.get(cls), f"freshness.{cls}")
        patterns = raw.get("patterns")
        if not isinstance(patterns, dict) or any(not isinstance(patterns.get(k), str) for k in PATTERN_KEYS):
            raise RulesError("patterns: expected " + ", ".join(PATTERN_KEYS))
        try:
            self.patterns: Dict[str, "re.Pattern[str]"] = {k: re.compile(patterns[k]) for k in PATTERN_KEYS}
        except re.error as exc:
            raise RulesError(f"patterns: {exc}") from exc

        self.raw = raw
        self.limits: Dict[str, float] = limits
        sets = {key: set(raw[key]) for key in LIST_KEYS}
        self.stopwords: Set[str] = sets["stopwords"]
        self.question_starts = sets["question_starts"]
        self.personal = sets["personal_words"]
        self.anaphora = sets["anaphora_words"]
        self.existential = sets["existential_be"]
        self.neutral = sets["neutral"]
        self.months = sets["months"]
        self.names = sets["person_names"]
        self.brands = sets["possessive_brands"]
        self.place_prefixes = sets["place_prefixes"]
        self.name_tokens = sets["name"]
        self.name_variants = sets["name_variants"]
        self.greetings = sets["greeting_words"]
        self.leading = _longest_first(raw["leading"])
        self.trailing = _longest_first(raw["trailing"])
        self.request = _longest_first(raw["request_phrases"])
        self.wake = raw["assistant_wake_words"]
        self.cue_groups: List[Tuple[str, List[List[str]]]] = [(g, [p.split() for p in phrases]) for g, phrases in groups.items()]
        self.raw_price_cues = raw["raw_price_cues"]
        self.joiners = [p.split() for p in raw["compound_joiners"]]
        self.phrase_synonyms = [(k.split(), v) for k, v in sorted(syn.items(), key=lambda kv: (-len(kv[0].split()), kv[0]))]
        self.synonym_index: Dict[str, Set[str]] = {}
        for group, words in raw["synonym_groups"].items():
            for word in words:
                self.synonym_index.setdefault(word, set()).add(group)
        self.alias_groups: List[Tuple[List[str], Set[str]]] = [
            (forms, {t for form in forms for t in form.split()}) for forms in raw["aliases"]]
        self.date_phrases = [p.split() for p in raw["time_words"] + raw["relative_days"]]
        # Words that never name a thing on their own (the entity audit skips them).
        self.common_words: Set[str] = (self.stopwords | set(self.synonym_index) | self.neutral
                                       | {w for _, ps in self.cue_groups for p in ps for w in p}
                                       | {w for p in self.date_phrases for w in p})


def load_rules(path: Path = RULES_PATH) -> Rules:
    try:
        raw = json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError as exc:
        raise RulesError(f"{path}: not found") from exc
    except ValueError as exc:
        raise RulesError(f"{path}: not JSON ({exc.__class__.__name__})") from exc
    return Rules(raw)


# -------------------------------------------------------------------------------------------------- the detector

@dataclass(frozen=True)
class Verdict:
    """FastAnswerIntent.Verdict: lookup(confidence, query, cues, compound) or skip(reason)."""
    kind: str
    reason: Optional[str] = None
    confidence: Optional[str] = None
    query: Optional[str] = None
    cues: Tuple[str, ...] = ()
    compound: bool = False

    @staticmethod
    def skip(reason: str) -> "Verdict":
        return Verdict("skip", reason=reason)


def contains_private_data(raw: str, rules: Rules) -> bool:
    """FastAnswerIntent.containsPrivateData, on the raw transcript (A6): normalising erases "@", "+" and dashes."""
    pat = rules.patterns
    if pat["email"].search(raw):
        return True
    text = normalise(raw)
    if pat["spoken_email"].search(text):
        return True
    lim = rules.limits
    for match in pat["digit_run"].finditer(raw):
        run = match.group(0)
        digits = re.sub(r"\D", "", run)
        if lim["card_min_digits"] <= len(digits) <= lim["card_max_digits"]:
            return True
        if (run.startswith("+") or digits.startswith("0")) and len(digits) >= lim["phone_min_digits"]:
            return True
    if re.search(r"\d{%d,}" % int(lim["digit_run_private"]), raw):
        return True
    return any(contains(text, k) for k in rules.raw["private_keywords"])


def heard(transcript: str, rules: Rules) -> Tuple[str, bool]:
    """Step 1: the normalised words without leading wake words and fillers, trailing politeness and the name; and
    whether another assistant's wake word started the line (checked before each leading strip)."""
    t = normalise(transcript)
    wake = False
    while True:
        if any(starts(t, w) for w in rules.wake):
            wake = True
        lead = next((p for p in rules.leading if starts(t, p)), None)
        if lead is None:
            break
        t = t[len(lead):].strip()
    while True:
        tail = next((p for p in rules.trailing if ends(t, p)), None)
        if tail is None:
            break
        t = t[:len(t) - len(tail)].strip()
    return " ".join(w for w in t.split() if w not in rules.name_tokens), wake


def is_person(word: str, rules: Rules) -> bool:
    """A person's name: in person_names and not a brand. Any other capitalised word ("Cool", "Great", or "Master",
    a mishearing of "Aster") is not one."""
    w = normalise(word)
    return w in rules.names and w not in rules.brands


def side_talk_shape(raw: str, rules: Rules) -> bool:
    """Critique C: "hey Sam", a leading "Sam," and a person's possessive ("Sarah's flight"), on the raw text (the
    server transcript keeps capitals). Only a listed person counts; brands and "St John's" are not people."""
    pat = rules.patterns
    m = pat["greeting_name"].search(raw)
    if m and normalise(m.group(1)) in rules.greetings and is_person(m.group(2), rules):
        return True
    m = pat["leading_name"].search(raw)
    if m and is_person(m.group(1), rules):
        return True
    for m in pat["possessive"].finditer(raw):
        if not is_person(m.group(1), rules):
            continue
        before = raw[:m.start()].split()
        if before and normalise(before[-1]) in rules.place_prefixes:
            continue
        return True
    return False


def strip_request(text: str, rules: Rules) -> str:
    while True:
        phrase = next((p for p in rules.request if starts(text, p)), None)
        if phrase is None:
            return text
        text = text[len(phrase):].strip()


def query_from(text: str, rules: Rules) -> Tuple[Optional[str], bool]:
    """query(from:): the step-1 text minus leading request phrases. Over keyword_over_chars: its content words in
    order, at most keyword_max_words (A2); the flag says it is still over skip_over_chars (skip, reason long)."""
    lim = rules.limits
    q = strip_request(text, rules)
    if len(q) > lim["keyword_over_chars"]:
        q = " ".join([w for w in q.split() if w not in rules.stopwords][:int(lim["keyword_max_words"])])
        if len(q) > lim["skip_over_chars"]:
            return q, True
    if len(q) > lim["query_max_chars"]:
        words, kept = q.split(), []
        for w in words:
            if len(" ".join(kept + [w])) > lim["query_max_chars"]:
                break
            kept.append(w)
        q = " ".join(kept)
    return (q or None), False


def cue_matches(tokens: Sequence[str], rules: Rules) -> List[Tuple[str, int, int]]:
    out = []
    for group, phrases in rules.cue_groups:
        for phrase in phrases:
            out += [(group, i, i + len(phrase)) for i in positions(tokens, phrase)]
    return out


def is_compound(tokens: Sequence[str], matches: Sequence[Tuple[str, int, int]], rules: Rules) -> bool:
    joins = [(i, i + len(j)) for j in rules.joiners for i in positions(tokens, j)]
    return any(g1 != g2 and e1 <= js and je <= s2
               for g1, _, e1 in matches for g2, s2, _ in matches for js, je in joins)


def is_anaphora(qtokens: Sequence[str], content: int, rules: Rules) -> bool:
    if content > rules.limits["anaphora_max_content"]:
        return False
    for i, t in enumerate(qtokens):
        if t not in rules.anaphora:
            continue
        if t == EXISTENTIAL_WORD and i > 0 and qtokens[i - 1] in rules.existential:
            continue  # "is there a …", "are there any …"
        return True
    return False


def classify(transcript: str, rules: Rules, exclusions: Sequence[Callable[[str], Optional[str]]] = ()) -> Verdict:
    """FastAnswerIntent.classify, in the order of the rules file's "_doc" (§5.1 with A2, A3, A6, C, leave-now B).
    `exclusions`: the app parsers the pure detector cannot own, each raw text -> a reason or None."""
    lim = rules.limits
    if contains_private_data(transcript, rules):
        return Verdict.skip("private")
    text, wake = heard(transcript, rules)
    tokens = text.split()
    if any(ends(text, p) for p in rules.raw["cancel_tails"]):
        return Verdict.skip("cancelled")
    if len(tokens) < lim["min_words"]:
        return Verdict.skip("short")
    for check in exclusions:
        reason = check(transcript)
        if reason:
            return Verdict.skip(reason)
    if any(contains(text, p) for p in rules.raw["errand_phrases"]):
        return Verdict.skip("errand")
    if wake or side_talk_shape(transcript, rules):
        return Verdict.skip("side_talk")
    for reason, key in (("memory", "memory_phrases"), ("picture", "picture_phrases"), ("look", "look_phrases"),
                        ("record", "record_phrases")):
        if any(contains(text, p) for p in rules.raw[key]):
            return Verdict.skip(reason)
    matches = cue_matches(tokens, rules)
    found = {g for g, _, _ in matches}
    if any(c in transcript for c in rules.raw_price_cues):
        found.add("price")
    cues = tuple(g for g, _ in rules.cue_groups if g in found)
    if not cues:
        general = any(contains(text, g) for g in rules.raw["general_forms"])
        return Verdict.skip("general" if general else "no_cue")
    if any(t in rules.personal for t in tokens):
        return Verdict.skip("personal")
    qtokens = strip_request(text, rules).split()
    content = sum(1 for t in qtokens if t not in rules.stopwords)
    if is_anaphora(qtokens, content, rules):
        return Verdict.skip("anaphora")
    question = tokens[0] in rules.question_starts or any(starts(text, p) for p in rules.request)
    if question and content >= lim["high_min_content"]:
        confidence = "high"
    elif question or content >= lim["medium_min_content"]:
        confidence = "medium"
    else:
        return Verdict.skip("no_cue")
    query, too_long = query_from(text, rules)
    if query is None:
        return Verdict.skip("short")
    if too_long:
        return Verdict.skip("long")
    return Verdict("lookup", confidence=confidence, query=query, cues=cues, compound=is_compound(tokens, matches, rules))


def freshness_class(query: str, rules: Rules) -> str:
    """FastAnswerRules.freshnessClass (A7): line_status, news_live, day_relative (in that precedence) or other."""
    q = normalise(query)
    for cls in FRESHNESS_CLASSES:
        if any(contains(q, p) for p in rules.raw["freshness"][cls]):
            return cls
    return "other"


def contains_name(transcript: str, rules: Rules) -> bool:
    """AddressingPolicy.containsName, plus the misheard names voicebench logged (strict mode, critique C)."""
    return any(w in rules.name_variants for w in re.split(r"[^a-z]+", normalise(transcript)))


# ----------------------------------------------------------------------------------------------------- the match

@dataclass(frozen=True)
class Match:
    adopt: bool
    reason: Optional[str]
    reverse: int  # reverse coverage, 0-100


def apply_synonyms(text: str, rules: Rules) -> List[str]:
    tokens, out, i = text.split(), [], 0
    while i < len(tokens):
        hit = next(((p, v) for p, v in rules.phrase_synonyms if list(tokens[i:i + len(p)]) == p), None)
        if hit:
            out.append(hit[1])
            i += len(hit[0])
        else:
            out.append(tokens[i])
            i += 1
    return out


def stem_variants(token: str, rules: Rules) -> Set[str]:
    lim = rules.limits
    out = {token}
    if len(token) >= lim["stem_min_chars"]:
        out |= {token[:-len(s)] for s in STEM_SUFFIXES
                if token.endswith(s) and len(token) - len(s) >= lim["stem_min_root"]}
    return out


def one_edit(a: str, b: str) -> bool:
    """Levenshtein distance of at most 1."""
    if a == b:
        return True
    if abs(len(a) - len(b)) > 1:
        return False
    if len(a) == len(b):
        return sum(x != y for x, y in zip(a, b)) == 1
    short, long_ = (a, b) if len(a) < len(b) else (b, a)
    i = 0
    while i < len(short) and short[i] == long_[i]:
        i += 1
    return short[i:] == long_[i + 1:]


def related(a: str, b: str, rules: Rules) -> bool:
    if a == b:
        return True
    if has_digit(a) or has_digit(b):
        return False  # a number relates only to itself: no stemming, no edit distance
    if rules.synonym_index.get(a, set()) & rules.synonym_index.get(b, set()):
        return True
    if stem_variants(a, rules) & stem_variants(b, rules):
        return True
    n = rules.limits["fuzzy_min_chars"]
    return len(a) >= n and len(b) >= n and one_edit(a, b)


def alias_tokens(text: str, rules: Rules) -> Set[str]:
    out: Set[str] = set()
    for forms, tokens in rules.alias_groups:
        if any(contains(text, f) for f in forms):
            out |= tokens
    return out


def place_tokens(place: Optional[Dict[str, Any]], rules: Rules) -> Set[str]:
    """A3: only the city and country the spec request itself sent are neutral (home never is)."""
    if not place:
        return set()
    out = set(normalise(str(place.get("city") or "")).split())
    country = str(place.get("country") or "")
    if country:
        out |= set(normalise(country).split())
        for word in rules.raw["country_words"].get(country.upper(), []):
            out |= set(word.split())
    return out


def is_year(token: str, rules: Rules) -> bool:
    return rules.patterns["year"].search(token) is not None


def is_day_number(token: str, rules: Rules) -> bool:
    m = rules.patterns["day_number"].search(token)
    return m is not None and 1 <= int(m.group(1)) <= 31


class _Sides:
    """His words, the words the spec searched and the model query, prepared once for the match and the entity audit.
    `spec_query`: the query the spec sent; by default query(from:) of his words (A2's keyword cut included)."""

    def __init__(self, utterance: str, model_query: str, rules: Rules, place: Optional[Dict[str, Any]],
                 spec_query: Optional[str] = None):
        self.rules = rules
        self.his_text, _ = heard(utterance, rules)
        if spec_query is None:
            spec_query = query_from(self.his_text, rules)[0] or self.his_text
        self.spec_text = normalise(spec_query)
        self.model_text = normalise(model_query)
        self.his_syn = apply_synonyms(self.his_text, rules)
        self.spec_syn = apply_synonyms(self.spec_text, rules)
        self.spec = [t for t in self.spec_syn if t not in rules.stopwords]
        self.relative = any(contains(self.his_text, d) for d in rules.raw["relative_days"])
        self.his_years = {t for t in self.his_syn if is_year(t, rules)}
        self.place = place_tokens(place, rules)
        self.alias_spec = alias_tokens(self.spec_text, rules)
        self.alias_model = alias_tokens(self.model_text, rules)
        model_all = apply_synonyms(self.model_text, rules)
        # The model's content tokens, each with whether it is neutral.
        self.model = [(t, neutral) for t, neutral in zip(model_all, self.neutral_flags(model_all))
                      if t not in rules.stopwords]

    def neutral_word(self, t: str) -> bool:
        """Neutral on either side: a neutral word, the place the spec sent, a month when he said a relative day."""
        r = self.rules
        return t in r.neutral or t in self.place or (self.relative and t in r.months)

    def neutral_flags(self, tokens: Sequence[str]) -> List[bool]:
        """For each of the model's tokens (stopwords included, in order): is it neutral? A number is neutral only as
        a date's day (a day number right next to a month, stopwords other than months left out, when he said a
        relative day: "23 October", "October 23rd") or as a year (when he said no year, or that same year)."""
        r = self.rules
        marks = [i for i, t in enumerate(tokens) if t not in r.stopwords or t in r.months]  # "may" still marks a date
        flags = [False] * len(tokens)
        for k, i in enumerate(marks):
            t = tokens[i]
            if t in r.stopwords:
                continue
            if is_year(t, r):
                flags[i] = not self.his_years or t in self.his_years
            elif is_day_number(t, r):
                beside = [tokens[j] for j in marks[max(k - 1, 0):k] + marks[k + 1:k + 2]]
                flags[i] = self.relative and any(b in r.months for b in beside)
            else:
                flags[i] = self.neutral_word(t)
        return flags

    def reverse(self) -> float:
        """The share of his content words the model's query covers: his words minus stopwords, neutral words and words
        inside time or relative-day phrases; a number he said always counts."""
        r = self.rules
        dated: Set[int] = set()
        for phrase in r.date_phrases:
            for i in positions(self.his_syn, phrase):
                dated.update(range(i, i + len(phrase)))
        mine = [t for i, t in enumerate(self.his_syn) if t not in r.stopwords and i not in dated
                and (has_digit(t) or not self.neutral_word(t))]
        if not mine:
            return 1.0
        model = [t for t, _ in self.model]
        covered = sum(1 for h in mine if h in self.alias_model or any(related(h, m, r) for m in model))
        return covered / len(mine)


def match(utterance: str, model_query: str, rules: Rules, compound: bool = False,
          place: Optional[Dict[str, Any]] = None, spec_query: Optional[str] = None) -> Match:
    """SpeculativeMatch: does the model's quick_search query adopt the spec fired from `utterance` (§5.2 with A2, A3)?
    The model's words must be explained by the words the spec searched (`spec_query`, by default query(from:) of the
    utterance); reverse coverage counts his own words."""
    s = _Sides(utterance, model_query, rules, place, spec_query)
    reverse = s.reverse()
    pct = int(round(reverse * 100))
    for t, neutral in s.model:
        if has_digit(t):
            continue
        if not (neutral or t in s.alias_spec or any(related(t, h, rules) for h in s.spec)):
            return Match(False, "unexplained", pct)
    spec_words = set(s.spec_syn)
    for t, neutral in s.model:
        if has_digit(t) and not (t in spec_words or neutral):
            return Match(False, "numbers", pct)
    need = rules.limits["reverse_min_compound" if compound else "reverse_min"]
    if reverse < need:
        return Match(False, "reverse", pct)
    return Match(True, None, pct)


def unsaid_entities(utterance: str, model_query: str, rules: Rules, place: Optional[Dict[str, Any]] = None,
                    spec_query: Optional[str] = None) -> int:
    """R-I's audit: capitalised words and numbers of the model query that the spec's search did not carry: not one of
    the spec query's words (or, for a word, a stem of one), an alias of them, or neutral. Only fuzzy matching can let
    one through an adoption, so this checks the match independently."""
    s = _Sides(utterance, model_query, rules, place, spec_query)
    spec_plain = {h.replace("'", "") for h in s.spec_text.split()}
    spec_stems = {v for h in s.spec_text.split() for v in stem_variants(h, rules)}
    tokens = [(t, next((ch for ch in raw if ch.isalpha()), "").isupper())
              for raw in model_query.split() for t in normalise(raw).split()]
    count = 0
    for (t, capital), neutral in zip(tokens, s.neutral_flags([t for t, _ in tokens])):
        if not (capital or has_digit(t)) or t in rules.common_words:
            continue
        said = (t.replace("'", "") in spec_plain or t in s.alias_spec or neutral
                or (not has_digit(t) and bool(stem_variants(t, rules) & spec_stems)))
        count += 0 if said else 1
    return count


# ---------------------------------------------------------------------------------------------------- the replay

LENGTH_BUCKETS = (("le30", 30), ("le60", 60), ("le100", 100), ("gt100", None))
FRESHNESS_ALL = FRESHNESS_CLASSES + ("other",)
SPLIT_KEYS = ("lines", "fired", "searched", "fired_searched", "adopted", "wrong_entity")
# §12.1 R-I, exact: precision >= 7/10, adoption >= 1/2, wrong adoptions 0.
BARS: Dict[str, Any] = {"precision": Fraction(7, 10), "adoption": Fraction(1, 2), "wrong_entity": 0}


def length_bucket(n: int) -> str:
    return next(code for code, top in LENGTH_BUCKETS if top is None or n <= top)


def journal_files(paths: Iterable[Path]) -> List[Path]:
    out: List[Path] = []
    for path in paths:
        path = Path(path).expanduser()
        if path.is_dir():
            out += sorted(p for p in path.rglob("conv-*.jsonl") if p.is_file() and p.parent.name == "conversations")
        elif path.is_file():
            out.append(path)
    return out


def read_journal(path: Path) -> Tuple[List[Dict[str, Any]], int]:
    rows, torn = [], 0
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                row = json.loads(line)
            except ValueError:
                torn += 1
                continue
            if isinstance(row, dict) and isinstance(row.get("t"), str):
                rows.append(row)
            else:
                torn += 1
    return rows, torn


def load_conversations(paths: Iterable[Path]) -> Tuple[List[Tuple[str, List[Dict[str, Any]]]], int, int]:
    """Journal conversations by id (the copy with the most rows wins when several pulls hold one); files; torn lines."""
    best: Dict[str, List[Dict[str, Any]]] = {}
    files = torn_total = 0
    for path in journal_files(paths):
        files += 1
        rows, torn = read_journal(path)
        torn_total += torn
        header = next((r for r in rows if r.get("t") == "header"), None)
        cid = str((header or {}).get("conversation") or path.name).upper()
        if len(rows) > len(best.get(cid, [])):
            best[cid] = rows
    return sorted(best.items()), files, torn_total


def model_queries(rows: Sequence[Dict[str, Any]]) -> Dict[str, List[str]]:
    """item id -> the quick_search queries of the responses that answered it (done or dropped calls)."""
    item_of = {r["response"]: r["item"] for r in rows if r.get("t") == "response"
               and isinstance(r.get("response"), str) and isinstance(r.get("item"), str)}
    out: Dict[str, List[str]] = {}
    for r in rows:
        if r.get("t") not in ("tool", "call") or r.get("name") != "quick_search":
            continue
        args = r.get("args")
        query = args.get("query") if isinstance(args, dict) else None
        item = item_of.get(r.get("response"))
        if isinstance(query, str) and query.strip() and item:
            out.setdefault(item, []).append(query)
    return out


def ratio(num: int, den: int) -> Optional[float]:
    """The share for the JSON, unrounded; None with nothing to divide."""
    return None if den == 0 else num / den


def shown(num: int, den: int) -> str:
    """The share for the table, cut (never rounded up) to two decimals, so a value under its bar never prints as it."""
    if den == 0:
        return "-"
    hundredths = num * 100 // den
    return f"{hundredths // 100}.{hundredths % 100:02d}"


def bar_verdict(name: str, num: int, den: int) -> str:
    """PASS or FAIL on the exact counts, never on a rounded share; NO DATA when there is nothing to judge (den 0).
    wrong_entity: num wrong adoptions out of den adoptions; any one is a FAIL."""
    if den == 0:
        return "NO DATA"
    if name == "wrong_entity":
        return "PASS" if num <= BARS[name] else "FAIL"
    return "PASS" if Fraction(num, den) >= BARS[name] else "FAIL"


def bar_entry(name: str, num: int, den: int) -> Dict[str, Any]:
    if name == "wrong_entity":
        return {"num": num, "den": den, "value": num, "bar": BARS[name], "verdict": bar_verdict(name, num, den)}
    return {"num": num, "den": den, "value": ratio(num, den), "bar": float(BARS[name]),
            "verdict": bar_verdict(name, num, den)}


@dataclass
class _Acc:
    counts: Counter = field(default_factory=Counter)
    skips: Counter = field(default_factory=Counter)
    misses: Counter = field(default_factory=Counter)
    by_length: Dict[str, Counter] = field(default_factory=lambda: {c: Counter() for c, _ in LENGTH_BUCKETS})
    by_freshness: Dict[str, Counter] = field(default_factory=lambda: {c: Counter() for c in FRESHNESS_ALL})


def replay(paths: Iterable[Path], rules: Rules, place: Optional[Dict[str, Any]] = None, strict: bool = False,
           dump: Optional[List[str]] = None) -> Dict[str, Any]:
    convs, files, torn = load_conversations(paths)
    acc = _Acc()
    for cid, rows in convs:
        searched_for = model_queries(rows)
        for r in rows:
            if r.get("t") != "you":
                continue
            if r.get("private"):
                acc.counts["private"] += 1
                continue
            if r.get("memo"):
                acc.counts["memo"] += 1
                continue
            if r.get("late"):
                acc.counts["late"] += 1
                continue
            text, item = r.get("text"), r.get("item")
            if not isinstance(text, str) or not text.strip():
                continue
            verdict = classify(text, rules)
            if strict and verdict.kind == "lookup" and not contains_name(text, rules):
                verdict = Verdict.skip("strict_no_name")
            queries = searched_for.get(item, []) if isinstance(item, str) else []
            fired, searched = verdict.kind == "lookup", bool(queries)
            step1, _ = heard(text, rules)
            bucket = length_bucket(len(step1))
            fresh = freshness_class(queries[0] if queries else (verdict.query or step1), rules)
            adopted = wrong = False
            miss = adopted_query = None
            if not fired:
                acc.skips[verdict.reason] += 1
            elif r.get("side_talk"):
                acc.counts["fired_side_talk"] += 1
            if searched and not fired:
                miss = "none"
            elif searched:
                for q in queries:
                    m = match(text, q, rules, compound=verdict.compound, place=place, spec_query=verdict.query)
                    if m.adopt:
                        adopted, adopted_query = True, q
                        wrong = unsaid_entities(text, q, rules, place, spec_query=verdict.query) > 0
                        break
                    miss = miss or m.reason
                if adopted:
                    miss = None
            if miss:
                acc.misses[miss] += 1
            row = {"lines": 1, "fired": int(fired), "searched": int(searched), "fired_searched": int(fired and searched),
                   "adopted": int(adopted), "wrong_entity": int(wrong)}
            for counter in (acc.counts, acc.by_length[bucket], acc.by_freshness[fresh]):
                counter.update(row)
            if dump is not None:
                outcome = f"adopt: {adopted_query}" if adopted else (miss or "-")
                dump.append(" | ".join([cid[:8].lower(), str(item or "-"), verdict.kind,
                                        verdict.confidence or verdict.reason or "-", verdict.query or "-",
                                        " / ".join(queries) or "-", outcome,
                                        "names something unsaid" if wrong else "-"]))
    c = acc.counts
    return {
        "files": files, "conversations": len(convs), "torn": torn,
        "lines": c["lines"], "private": c["private"], "memo": c["memo"], "late": c["late"],
        "fired": c["fired"], "searched": c["searched"], "fired_searched": c["fired_searched"],
        "adopted": c["adopted"], "wrong_entity": c["wrong_entity"], "fired_side_talk": c["fired_side_talk"],
        "precision": ratio(c["fired_searched"], c["fired"]), "recall": ratio(c["fired_searched"], c["searched"]),
        "adoption": ratio(c["adopted"], c["searched"]),
        "bars": {
            "precision": bar_entry("precision", c["fired_searched"], c["fired"]),
            "adoption": bar_entry("adoption", c["adopted"], c["searched"]),
            "wrong_entity": bar_entry("wrong_entity", c["wrong_entity"], c["adopted"]),
        },
        "skips": dict(sorted(acc.skips.items())),
        "misses": dict(sorted(acc.misses.items())),
        "by_length": {code: {k: acc.by_length[code][k] for k in SPLIT_KEYS} for code, _ in LENGTH_BUCKETS},
        "by_freshness": {code: {k: acc.by_freshness[code][k] for k in SPLIT_KEYS} for code in FRESHNESS_ALL},
    }


# ---------------------------------------------------------------------------------------------------------- output

TITLE = "Fast answers replay (R-I): the detector and adoption on the wearer's own lines, counts only"
COUNTS = ("conversations {conversations} · files {files} · torn lines {torn} · lines replayed {lines} · "
          "not replayed: private {private}, memo {memo}, late {late}")
BAR_HEADER = "bar                                        value     bar   verdict"
BAR_PRECISION = "detector precision                   {value:>10} {bar:>7}   {verdict}   fired {fired} · searched {both} of them"
BAR_ADOPTION = "adoption                             {value:>10} {bar:>7}   {verdict}   searched {searched} · adopted {adopted}"
BAR_ENTITY = "adoptions naming something unsaid    {value:>10} {bar:>7}   {verdict}"
RECALL = "recall (searched lines that fired) {value} · fires on lines marked side talk {side}"
SPLIT_HEADER = "{title:<20} lines  fired  searched  fired+searched  adopted  wrong  precision  adoption"
SPLIT_TITLES = ("by spoken length", "by freshness class")
SKIPS = "skips: {skips}"
MISSES = "misses: {misses}"
DUMPED = "dump: {path} ({n} lines; local only, never commit it)"
VERDICT_WORDS = "PASS FAIL NO DATA none"

PRINTED_WORDS = frozenset(re.findall(r"[A-Za-z_][A-Za-z_'-]*", " ".join(
    [TITLE, COUNTS, BAR_HEADER, BAR_PRECISION, BAR_ADOPTION, BAR_ENTITY, RECALL, SPLIT_HEADER, SKIPS, MISSES,
     VERDICT_WORDS] + list(SPLIT_TITLES))))
# The codes the report prints from data: detector reasons, miss reasons, length buckets and freshness classes.
PRINTED_CODES = (("short", "command", "phone_intent", "calendar", "leave", "brief", "errand", "memory", "personal",
                  "picture", "look", "record", "side_talk", "private", "general", "anaphora", "no_cue", "cancelled",
                  "long", "strict_no_name", "none", "unexplained", "numbers", "reverse")
                 + tuple(c for c, _ in LENGTH_BUCKETS) + FRESHNESS_ALL)


def _counts(mapping: Dict[str, int]) -> str:
    return " · ".join(f"{k} {v}" for k, v in mapping.items() if k in PRINTED_CODES) or "none"


def render(rep: Dict[str, Any]) -> str:
    """The table. Every share is cut to two decimals (shown); the verdicts come from the exact counts."""
    p, a, w = rep["bars"]["precision"], rep["bars"]["adoption"], rep["bars"]["wrong_entity"]
    lines = [TITLE, COUNTS.format(**rep), "", BAR_HEADER,
             BAR_PRECISION.format(value=shown(p["num"], p["den"]), bar=f"{p['bar']:.2f}", verdict=p["verdict"],
                                  fired=rep["fired"], both=rep["fired_searched"]),
             BAR_ADOPTION.format(value=shown(a["num"], a["den"]), bar=f"{a['bar']:.2f}", verdict=a["verdict"],
                                 searched=rep["searched"], adopted=rep["adopted"]),
             BAR_ENTITY.format(value=w["num"], bar=w["bar"], verdict=w["verdict"]),
             RECALL.format(value=shown(rep["fired_searched"], rep["searched"]), side=rep["fired_side_talk"]), ""]
    for title, split in zip(SPLIT_TITLES, (rep["by_length"], rep["by_freshness"])):
        lines.append(SPLIT_HEADER.format(title=title))
        for code, row in split.items():
            lines.append(f"{code:<20} {row['lines']:>5}  {row['fired']:>5}  {row['searched']:>8}  "
                         f"{row['fired_searched']:>14}  {row['adopted']:>7}  {row['wrong_entity']:>5}  "
                         f"{shown(row['fired_searched'], row['fired']):>9}  "
                         f"{shown(row['adopted'], row['searched']):>8}")
        lines.append("")
    lines += [SKIPS.format(skips=_counts(rep["skips"])), MISSES.format(misses=_counts(rep["misses"]))]
    return "\n".join(lines)


def dump_path(paths: Sequence[Path], devicelogs: Path) -> Path:
    """<devicelogs>/<stamp>/fast_replay.md: the journal's own pull folder when it lies under devicelogs, else a fresh
    stamp folder. Never anywhere else."""
    root = Path(devicelogs).expanduser().resolve()
    for p in paths:
        try:
            rel = Path(p).expanduser().resolve().relative_to(root)
        except ValueError:
            continue
        if rel.parts:
            return root / rel.parts[0] / "fast_replay.md"
    return root / _dt.datetime.now().strftime("%Y%m%d-%H%M%S") / "fast_replay.md"


def write_dump(path: Path, devicelogs: Path, rep: Dict[str, Any], lines: Sequence[str]) -> None:
    root = Path(devicelogs).expanduser().resolve()
    if root not in path.resolve().parents:
        raise SystemExit("refusing to write the dump outside the devicelogs folder")
    path.parent.mkdir(parents=True, exist_ok=True)
    head = ["# Fast answers replay: per-line verdicts (local only, never committed)", "",
            COUNTS.format(**rep), "",
            "conversation | item | verdict | confidence or reason | spec query | model queries | outcome | audit", ""]
    path.write_text("\n".join(head + list(lines)) + "\n", encoding="utf-8")


def main(argv: Optional[Sequence[str]] = None, devicelogs: Path = DEVICELOGS) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("paths", nargs="*", help="journal files or folders (default: the devicelogs folder)")
    ap.add_argument("--rules", default=str(RULES_PATH), help="FastAnswerRules.json (default: the app's own copy)")
    ap.add_argument("--json", action="store_true", help="print the counts as JSON instead of the table")
    ap.add_argument("--strict", action="store_true", help="'Answer only when named': fire only when the line names Aster")
    ap.add_argument("--city", default=None, help="the City-only place a spec request sends (neutral in the match)")
    ap.add_argument("--country", default=None, help="the place's country code (GB: uk, gb, britain, england)")
    ap.add_argument("--dump", action="store_true",
                    help="write per-line verdicts to <devicelogs>/<stamp>/fast_replay.md (local only, never committed)")
    args = ap.parse_args(argv)
    try:
        rules = load_rules(Path(args.rules))
    except RulesError as exc:
        print(f"fast answers rules: {exc}", file=sys.stderr)
        return 2
    paths = [Path(p) for p in args.paths] or [Path(devicelogs)]
    place = {"city": args.city, "country": args.country} if (args.city or args.country) else None
    lines: Optional[List[str]] = [] if args.dump else None
    rep = replay(paths, rules, place=place, strict=args.strict, dump=lines)
    print(json.dumps(rep, indent=2, sort_keys=True) if args.json else render(rep))
    if lines is not None:
        path = dump_path(paths, devicelogs)
        write_dump(path, devicelogs, rep, lines)
        print(DUMPED.format(path=path, n=len(lines)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
