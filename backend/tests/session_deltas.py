"""Voice session text changed on purpose after the pinned digests (critique C14 in docs/s1023/backend-design.md).

test_visuals_m4 pins every visuals-off session to the Patch M3 digest and test_m5_import every import-off session to
the Patch M4 digest. Those guarantees still hold for everything EXCEPT the (old, new) text pairs below: revert() maps a
current session back by replacing each new text with its old one, and the digest tests hash the reverted session.

MERGE RULE: any track that changes session text (instructions, tool descriptions, the transcription block) adds its
own (track, old, new) rows here, oldest first; otherwise both digest tests fail at the merge. Only the server's own
strings belong here, never conversation text.
"""
from __future__ import annotations

from typing import Any

# S1023 (backend track, 24 Oct 2026): design 2.4, 4.3, 6.1 and critique C10.
SESSION_TEXT_DELTAS: tuple[tuple[str, str, str], ...] = (
    # B3: the realtime input transcription model and its prompt.
    ("s1023", "gpt-4o-mini-transcribe", "gpt-4o-transcribe"),
    ("s1023", 'The listener is a voice assistant named Aster. Users often start with "Aster,".',
     'The listener is a voice assistant named Aster. Users often start with "Aster,". Expect names of places, '
     'stations, airports, shops, products and people, and prices, dates and times.'),
    # B5: memory "auto" line 1 (with C10's recall fallback) and its capability line.
    ("s1023",
     "- You are the user's personal assistant and you remember what they tell you. Things the user says about their "
     "life, plans, people, places and preferences are kept automatically after the conversation; never ask \"Save "
     "that?\" and never say you are saving something unless asked.",
     "- You are the user's personal assistant and you remember everything you talk about: every conversation is kept "
     "automatically unless the user says \"off the record\", and what matters about their life, plans, people, places "
     "and preferences is learned from it; never ask \"Save that?\" and never say you are saving something unless "
     "asked. Never claim you can't remember or don't keep your conversations: for anything said earlier, call "
     "recall; if it finds nothing, say \"I don't have that.\""),
    ("s1023",
     "- You remember what the user tells you across conversations (recall searches notes and past conversations).",
     "- You remember everything the user says to you across conversations: each conversation is kept unless they say "
     "\"off the record\", and recall searches notes and past conversations."),
    # B5: the tool line in every session's "# What you can do" (removed with its newline).
    ("s1023", "", "- Never say you can't do something that a tool in your list does; use the tool.\n"),
    # B1: the quick_search query description.
    ("s1023", "One focused question, with the place and time if they matter.",
     "A short search query, 15 words or fewer: the key words, with the place and date if they matter ('cheapest "
     "flight London to Lisbon 5 March')."),
)


def revert(value: Any, used: set[int] | None = None) -> Any:
    """A copy of a session (or any JSON value) with every listed new text replaced by its old text. `used` collects
    the indexes of the rows that matched, so a test can prove no row is stale."""
    if isinstance(value, dict):
        return {key: revert(item, used) for key, item in value.items()}
    if isinstance(value, list):
        return [revert(item, used) for item in value]
    if isinstance(value, str):
        for index in range(len(SESSION_TEXT_DELTAS) - 1, -1, -1):  # newest first, so chained rows unwind in order
            _, old, new = SESSION_TEXT_DELTAS[index]
            if new and new in value:
                value = value.replace(new, old)
                if used is not None:
                    used.add(index)
        return value
    return value
