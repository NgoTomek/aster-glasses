"""The bridge's state.json (design §4.1, §4.7, §4.8): token, bridge id, inbox cursor, halt, jobs, outbox, paused cron.

- Written atomically: a temp file in the same folder, fsync, a rename over state.json, then an fsync of the folder. A
  crash or a power cut leaves the old file or the new one, never half of one, and a failed write leaves no temp file.
- Mode 0600 in a 0700 folder: the file holds the bridge token, so only the aster-bridge user may read it.
- The outbox holds the up events aster-api has not accepted yet, at most 500 (WIRE.md limits.bridge.outboxMax). When
  it is full the oldest progress goes first, then the oldest log, then the oldest event; order is always kept.
- halted and haltPausedCron are OpenClaw's side of a stop everything. Forgetting the pairing keeps them, so the cron
  jobs a stop paused can still be re-enabled.
- Keys this version does not know are kept and written back. A file this version cannot use is refused with a
  StateError that names the path and the problem, never the contents.
- Job records are the runtime's own JSON objects, keyed by job id.
"""

from __future__ import annotations

import copy
import json
import os
import re
import tempfile
import threading

STATE_VERSION = 1
OUTBOX_MAX = 500  # WIRE.md limits.bridge.outboxMax
OUTBOX_BATCH = 20  # WIRE.md limits.bodies.bridgeEvents: events in one POST /api/bridge/events
DROP_FIRST = ("progress", "log")
EVENT_KEYS = frozenset({"id", "jobId", "type", "bridgeAt", "body"})

_UUID4 = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
_KNOWN = frozenset({"version", "token", "bridgeId", "name", "inboxCursor", "halted", "haltPausedCron", "jobs",
                    "outbox"})


class StateError(Exception):
    """state.json cannot be used. The message names the file and the problem, never its contents."""


class BridgeState:
    """state.json in memory. load() reads it (a missing file is a fresh state); save() writes it atomically."""

    def __init__(self, path):
        self.path = os.fspath(path)
        self.token = None
        self.bridge_id = None
        self.name = None
        self.inbox_cursor = 0
        self.halted = False
        self.halt_paused_cron = []
        self.jobs = {}
        self.outbox = []
        self.extra = {}
        self._lock = threading.RLock()

    @classmethod
    def load(cls, path):
        state = cls(path)
        try:
            with open(state.path, "rb") as handle:
                raw = handle.read()
        except FileNotFoundError:
            return state
        except OSError:
            raise StateError(f"{state.path} is not readable by this user") from None
        try:
            data = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            raise StateError(f"{state.path} is not valid JSON; move it aside and pair the machine again") from None
        if not isinstance(data, dict):
            raise StateError(f"{state.path} does not hold a JSON object")
        if data.get("version") != STATE_VERSION:
            raise StateError(f"{state.path} was written by another version of the bridge")
        state._read(data)
        return state

    def _read(self, data):
        def bad(key):
            return StateError(f"{self.path} has a bad {key}")

        for key in ("token", "bridgeId", "name"):
            if data.get(key) is not None and not isinstance(data[key], str):
                raise bad(key)
        cursor = data.get("inboxCursor", 0)
        if not isinstance(cursor, int) or isinstance(cursor, bool) or cursor < 0:
            raise bad("inboxCursor")
        halted = data.get("halted", False)
        if not isinstance(halted, bool):
            raise bad("halted")
        cron = data.get("haltPausedCron", [])
        if not isinstance(cron, list) or not all(isinstance(item, str) for item in cron):
            raise bad("haltPausedCron")
        jobs = data.get("jobs", {})
        if not isinstance(jobs, dict) or not all(isinstance(key, str) and isinstance(value, dict)
                                                 for key, value in jobs.items()):
            raise bad("jobs")
        outbox = data.get("outbox", [])
        if not isinstance(outbox, list) or not all(_posted_event(item) for item in outbox):
            raise bad("outbox")
        self.token, self.bridge_id, self.name = data.get("token"), data.get("bridgeId"), data.get("name")
        self.inbox_cursor, self.halted, self.halt_paused_cron = cursor, halted, list(cron)
        self.jobs, self.outbox = jobs, list(outbox)
        self.extra = {key: value for key, value in data.items() if key not in _KNOWN}
        self._trim()

    def to_json(self):
        with self._lock:
            data = copy.deepcopy(self.extra)
            data.update({
                "version": STATE_VERSION,
                "token": self.token,
                "bridgeId": self.bridge_id,
                "name": self.name,
                "inboxCursor": self.inbox_cursor,
                "halted": self.halted,
                "haltPausedCron": list(self.halt_paused_cron),
                "jobs": copy.deepcopy(self.jobs),
                "outbox": copy.deepcopy(self.outbox),
            })
            return data

    def save(self):
        """Write state.json atomically with mode 0600 (its folder is made 0700 when missing)."""
        with self._lock:
            payload = json.dumps(self.to_json(), ensure_ascii=False, sort_keys=True,
                                 separators=(",", ":")).encode("utf-8")
            folder = os.path.dirname(os.path.abspath(self.path))
            os.makedirs(folder, mode=0o700, exist_ok=True)
            handle, temp = tempfile.mkstemp(prefix=".state-", suffix=".tmp", dir=folder)
            try:
                with os.fdopen(handle, "wb") as stream:
                    stream.write(payload)
                    stream.flush()
                    os.fsync(stream.fileno())
                os.chmod(temp, 0o600)
                os.replace(temp, self.path)
            except BaseException:
                try:
                    os.unlink(temp)
                except OSError:
                    pass
                raise
            _fsync_folder(folder)

    def enqueue(self, event):
        """Queue one up event (a PostedEvent) for aster-api. Returns the events dropped to stay within OUTBOX_MAX."""
        if not _posted_event(event):
            raise ValueError("an outbox event needs exactly id (a lowercase uuid4), jobId, type, bridgeAt and body")
        with self._lock:
            self.outbox.append(copy.deepcopy(event))
            return self._trim()

    def outbox_batch(self, limit=OUTBOX_BATCH):
        """The oldest events still to post, in order (at most `limit`)."""
        with self._lock:
            return copy.deepcopy(self.outbox[:limit])

    def acknowledge(self, ids):
        """Remove the events aster-api has handled (stored, duplicates or dropped by a rule). Returns how many."""
        handled = set(ids)
        with self._lock:
            before = len(self.outbox)
            self.outbox = [item for item in self.outbox if item["id"] not in handled]
            return before - len(self.outbox)

    def forget_pairing(self):
        """After a revoke or an unpair: no token, bridge, cursor, jobs or outbox. The halt and paused cron stay."""
        with self._lock:
            self.token = self.bridge_id = self.name = None
            self.inbox_cursor = 0
            self.jobs = {}
            self.outbox = []

    def _trim(self):
        dropped = []
        while len(self.outbox) > OUTBOX_MAX:
            index = next((position for kind in DROP_FIRST
                          for position, item in enumerate(self.outbox) if item["type"] == kind), 0)
            dropped.append(self.outbox.pop(index))
        return dropped


def _posted_event(event):
    return (isinstance(event, dict) and set(event) == EVENT_KEYS
            and isinstance(event["id"], str) and _UUID4.match(event["id"]) is not None
            and (event["jobId"] is None or isinstance(event["jobId"], str))
            and isinstance(event["type"], str) and bool(event["type"])
            and (event["bridgeAt"] is None or isinstance(event["bridgeAt"], str))
            and isinstance(event["body"], dict))


def _fsync_folder(folder):
    try:
        handle = os.open(folder, os.O_RDONLY)
    except OSError:
        return
    try:
        os.fsync(handle)
    except OSError:
        pass
    finally:
        os.close(handle)
