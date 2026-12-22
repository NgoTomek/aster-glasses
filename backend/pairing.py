"""Ephemeral, account-free display pairing. No provider key or AI authority lives here.

The companion owns an opaque random capability; a paired device can only read a
bounded display card and request the supported controls. All decisions and
side effects remain in the companion. Local mode is memory-only; the hosted
adapter transactionally persists its private snapshot in Firestore.
"""

from collections import deque
from copy import deepcopy
import base64
import hashlib
import hmac
import json
import math
import re
import secrets
import threading
import time
import unicodedata
import urllib.parse
import uuid
import zlib


class PairingError(Exception):
    def __init__(self, status, code, message):
        self.status = status
        self.code = code
        self.message = message
        super().__init__(message)

    def to_dict(self):
        return {"error": self.code, "message": self.message}


def _fail(status, code, message):
    raise PairingError(status, code, message)


def _hash(value):
    return hashlib.sha256(value.encode("ascii")).hexdigest()


def _capability(value, kind):
    if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9_-]{32,128}", value):
        _fail(400, "invalid_capability", f"A valid {kind} capability is required.")
    return _hash(value)


def _version(value):
    if type(value) is not int or not 0 <= value <= 9007199254740991:
        _fail(400, "invalid_version", "A valid display version is required.")
    return value


def _command_id(value):
    if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9_-]{8,80}", value):
        _fail(400, "invalid_command", "A valid command identifier is required.")
    return value


def _text(value, limit):
    if not isinstance(value, str) or len(value) > limit:
        _fail(400, "invalid_display", "The display contains an invalid or oversized field.")
    # Preserve literal reviewed wording, permitting normal lines and tabs only.
    if any(ord(char) < 32 and char not in "\n\r\t" for char in value):
        _fail(400, "invalid_display", "The display contains an unsupported control character.")
    if any(0xD800 <= ord(char) <= 0xDFFF for char in value):
        _fail(400, "invalid_display", "The display contains invalid text.")
    return value


def sanitize_display(display):
    """Copy only public card fields. Nested source records and unknown keys drop."""
    if not isinstance(display, dict):
        _fail(400, "invalid_display", "A display card is required.")
    limits = {"kind": 32, "label": 100, "title": 160, "copy": 700,
              "detail": 320, "status": 80, "source": 160,
              "selectLabel": 100, "context": 80, "detailsLabel": 100,
              "undoLabel": 100, "panelId": 64, "attention": 16}
    clean = {}
    for name, limit in limits.items():
        if name in display:
            clean[name] = _text(display[name], limit)
    for name in ("selectDisabled", "previousDisabled", "nextDisabled", "notice",
                 "panelOpen", "detailsAvailable", "undoAvailable"):
        if name in display:
            if type(display[name]) is not bool:
                _fail(400, "invalid_display", "Display controls must be boolean values.")
            clean[name] = display[name]
    for name in ("page", "total", "selectedIndex"):
        if name in display:
            value = display[name]
            if type(value) is not int or not 0 <= value <= 10000:
                _fail(400, "invalid_display", "Display positions must be bounded integers.")
            clean[name] = value
    if "total" in clean and clean["total"] < 1:
        _fail(400, "invalid_display", "A display must contain at least one card.")
    if "page" in clean and "total" in clean and clean["page"] >= clean["total"]:
        _fail(400, "invalid_display", "The display card position is out of range.")
    if "choices" in display:
        choices = display["choices"]
        if not isinstance(choices, list) or len(choices) > 24:
            _fail(400, "invalid_display", "The display has too many choices.")
        clean["choices"] = []
        for item in choices:
            if not isinstance(item, dict):
                _fail(400, "invalid_display", "Display choices must be objects.")
            choice = {}
            for name, limit in (("label", 160), ("description", 320)):
                if name in item:
                    choice[name] = _text(item[name], limit)
            if "disabled" in item:
                if type(item["disabled"]) is not bool:
                    _fail(400, "invalid_display", "Display controls must be boolean values.")
                choice["disabled"] = item["disabled"]
            clean["choices"].append(choice)
        index = clean.get("selectedIndex", 0)
        if clean["choices"] and index >= len(clean["choices"]):
            _fail(400, "invalid_display", "The selected display choice is out of range.")
    return clean


def _pack_note(note):
    """Keep escaped multiline notes within the private snapshot byte budget."""
    packed = base64.b64encode(zlib.compress(note["text"].encode("utf-8"))).decode("ascii")
    if len(packed) + 20 < len(json.dumps(note["text"], ensure_ascii=False).encode("utf-8")):
        note["textCompressed"] = packed
        note.pop("text")


def _unpack_note(note):
    if "textCompressed" not in note:
        return
    decoder = zlib.decompressobj()
    raw = decoder.decompress(base64.b64decode(note.pop("textCompressed"), validate=True), 6001)
    if len(raw) > 6000 or not decoder.eof or decoder.unconsumed_tail or decoder.unused_data:
        raise ValueError("Invalid saved-note snapshot")
    note["text"] = raw.decode("utf-8")


# ---------------------------------------------------------------------------------------------------
# Memory v2 server side (MEMORY_SPEC sections 3.4-3.6, 10.4, 12; wire contract BUILD_PLAN section 3.4).
#
# The server stores only what the phone encrypted: opaque `blob` strings under random doc ids, a version
# and server times. It never sees note text, kind, subject, person, place or keys, and keeps no content
# hash. Workspaces are keyed by wsHash = HMAC-SHA256(server secret, workspace id), so the backup store
# holds no owner capability (hashed or not). The saved-answer shelf ("clips", founder decision D9) is the
# one plaintext exception: AI answers the wearer saved from /glasses, clearly labelled on the phone/web.
# Nothing here is deployed; the founder deploys.
# ---------------------------------------------------------------------------------------------------

CLIP_PREFIX = "AI answer saved by you."
MEMORY_DOC_PATTERN = re.compile(r"[A-Za-z0-9_-]{16,64}")
_RFC3339 = re.compile(r"(\d{4})-(\d{2})-(\d{2})[Tt](\d{2}):(\d{2}):(\d{2})(\.\d{1,9})?([Zz]|[+-]\d{2}:\d{2})")
_CURSOR = re.compile(r"u([0-9]{1,16})")


class MemoryLimits:
    PAGE = 200
    MAX_BLOB_BYTES = 8 * 1024          # decoded nonce || ciphertext || tag
    MAX_DOCS = 6000                    # live (non-tombstone) docs per workspace (Patch M5 D4: was 2500)
    TOMBSTONE_TTL_MS = 30 * 86400 * 1000
    PURGE_INTERVAL_MS = 86400 * 1000   # tombstone purge runs at most daily per workspace
    CLIPS = 50
    MAX_VERSION = 9007199254740991


def rfc3339_ms(value):
    """Integer epoch milliseconds -> "2026-10-01T09:30:00.123Z" (what the phone's parser reads)."""
    import datetime
    stamp = datetime.datetime.fromtimestamp(value // 1000, tz=datetime.timezone.utc)
    return stamp.strftime("%Y-%m-%dT%H:%M:%S") + ".%03dZ" % (value % 1000)


def parse_since(value):
    """RFC 3339 text from the query string -> epoch ms, or None when absent. Anything else is refused."""
    if value is None:
        return None
    import datetime
    if not isinstance(value, str) or len(value) > 40:
        _fail(400, "invalid_since", "A valid since time is required.")
    match = _RFC3339.fullmatch(value)
    if not match:
        _fail(400, "invalid_since", "A valid since time is required.")
    year, month, day, hour, minute, second, fraction, zone = match.groups()
    try:
        offset = datetime.timedelta(0) if zone in ("Z", "z") else datetime.timedelta(
            hours=int(zone[1:3]), minutes=int(zone[4:6])) * (1 if zone[0] == "+" else -1)
        stamp = datetime.datetime(int(year), int(month), int(day), int(hour), int(minute), int(second),
                                  tzinfo=datetime.timezone(offset))
    except (ValueError, OverflowError):
        _fail(400, "invalid_since", "A valid since time is required.")
    millis = int((fraction or ".0")[1:4].ljust(3, "0"))
    return int(stamp.timestamp()) * 1000 + millis


def parse_cursor(value):
    if value is None:
        return None
    match = _CURSOR.fullmatch(value) if isinstance(value, str) else None
    if not match:
        _fail(400, "invalid_cursor", "This page cursor is not valid. Start again without it.")
    return int(match.group(1))


def _memory_doc(value):
    if not isinstance(value, str) or not MEMORY_DOC_PATTERN.fullmatch(value):
        _fail(400, "invalid_doc", "A valid memory document id is required.")
    return value


def _memory_blob(value):
    """base64 of nonce || ciphertext || tag; at most 8 KB decoded (413 blob_too_large above that)."""
    if not isinstance(value, str) or not value:
        _fail(400, "invalid_blob", "A valid encrypted memory item is required.")
    if len(value) > 4 * ((MemoryLimits.MAX_BLOB_BYTES + 2) // 3):
        _fail(413, "blob_too_large", "This memory item is too large to back up.")
    try:
        raw = base64.b64decode(value, validate=True)
    except (ValueError, TypeError):
        _fail(400, "invalid_blob", "A valid encrypted memory item is required.")
    if not raw:
        _fail(400, "invalid_blob", "A valid encrypted memory item is required.")
    if len(raw) > MemoryLimits.MAX_BLOB_BYTES:
        _fail(413, "blob_too_large", "This memory item is too large to back up.")
    return value


def _memory_version(value, name="v", minimum=1):
    if type(value) is not int or not minimum <= value <= MemoryLimits.MAX_VERSION:
        _fail(400, "invalid_version", f"A valid memory {name} is required.")
    return value


def _check_put(existing, version, if_version, live_count):
    """Shared put rule for both stores. existing: stored dict or None. Tombstones beat any later put of
    the same doc (a forgotten item's doc id is never reused); versions only move forward."""
    if existing is not None and "deletedAt" in existing:
        _fail(409, "stale_version", "This memory item was deleted on another device.")
    if if_version is not None:
        current = existing["v"] if existing else 0
        if current != if_version:
            _fail(409, "stale_version", "This memory item changed on another device.")
    if existing is not None and existing["v"] >= version:
        _fail(409, "stale_version", "This memory item changed on another device.")
    if existing is None and live_count >= MemoryLimits.MAX_DOCS:
        _fail(409, "memory_full", "Memory backup is full. Tidy up on your phone.")


def _clip_id(value):
    # Clips reuse the save request id (a lowercase RFC 4122 UUID), or a migrated note's id.
    return PairingRelay._saved_id(value)


def _clip_view(clip):
    return {"id": clip["id"], "title": clip["title"], "text": clip["text"], "savedAt": clip.get("savedAt")}


def _page_rows(rows, after, now_ms):
    """rows: (doc, data) sorted by updatedAt. Returns (wire items, next cursor or None)."""
    items = []
    last = None
    for doc, data in rows:
        if data["updatedAt"] <= after:
            continue
        if len(items) == MemoryLimits.PAGE:
            return items, "u%d" % last
        if "deletedAt" in data:
            if now_ms - data["deletedAt"] >= MemoryLimits.TOMBSTONE_TTL_MS:
                last = data["updatedAt"]
                continue
            items.append({"doc": doc, "deletedAt": rfc3339_ms(data["deletedAt"])})
        else:
            items.append({"doc": doc, "blob": data["blob"], "v": data["v"],
                          "updatedAt": rfc3339_ms(data["updatedAt"])})
        last = data["updatedAt"]
    return items, None


def _page_response(state, items, cursor):
    response = {"items": items}
    if cursor:
        response["next"] = cursor
    if state.get("wipedAt"):
        response["wipedAt"] = rfc3339_ms(state["wipedAt"])
    if state.get("migratedAt"):
        response["migratedAt"] = rfc3339_ms(state["migratedAt"])
    return response


def _summary(state, memory_moved):
    """Owner summary (BUILD_PLAN section 3.4): counts only, never type counts."""
    state = state or {}
    response = {"backup": bool(state.get("backup")), "items": int(state.get("count", 0)),
                "memoryMoved": bool(memory_moved)}
    if state.get("lastChange"):
        response["lastChange"] = rfc3339_ms(state["lastChange"])
    if state.get("wipedAt"):
        response["wipedAt"] = rfc3339_ms(state["wipedAt"])
    return response


class LocalMemoryStore:
    """Memory-only backup and clip store for local mode and tests. Same rules as the Firestore store."""

    def __init__(self, clock=None):
        self._clock = clock or time.time
        self._lock = threading.RLock()
        self._workspaces = {}

    def _now_ms(self):
        return int(round(self._clock() * 1000))

    def _state(self, ws, create=False):
        state = self._workspaces.get(ws)
        if state is None and create:
            state = self._workspaces[ws] = {"count": 0, "last": 0, "items": {}, "clips": {}}
        return state

    def _stamp(self, state):
        stamp = max(self._now_ms(), state["last"] + 1)
        state["last"] = stamp
        return stamp

    def dump(self):
        """Tests only (MG1): everything this store holds."""
        with self._lock:
            return deepcopy(self._workspaces)

    def page(self, ws, after):
        with self._lock:
            state = self._state(ws)
            if state is None:
                _fail(404, "memory_backup_off", "No memory backup exists for this workspace yet.")
            now = self._now_ms()
            for doc, data in list(state["items"].items()):
                if "deletedAt" in data and now - data["deletedAt"] >= MemoryLimits.TOMBSTONE_TTL_MS:
                    state["items"].pop(doc)
            rows = sorted(state["items"].items(), key=lambda row: row[1]["updatedAt"])
            items, cursor = _page_rows(deepcopy(rows), after, now)
            return _page_response(state, items, cursor)

    def put(self, ws, doc, blob, version, if_version):
        with self._lock:
            state = self._state(ws, create=True)
            existing = state["items"].get(doc)
            _check_put(existing, version, if_version, state["count"])
            stamp = self._stamp(state)
            state["items"][doc] = {"blob": blob, "v": version, "updatedAt": stamp}
            if existing is None:
                state["count"] += 1
            state["backup"] = True
            state["lastChange"] = stamp
            return {"doc": doc, "v": version, "updatedAt": rfc3339_ms(stamp)}

    def delete(self, ws, doc):
        with self._lock:
            state = self._state(ws)
            existing = state["items"].get(doc) if state else None
            if existing is None:
                # Never stored here: nothing to delete and no tombstone to keep.
                return {"doc": doc, "deletedAt": rfc3339_ms(self._now_ms())}
            if "deletedAt" in existing:
                return {"doc": doc, "deletedAt": rfc3339_ms(existing["deletedAt"])}
            stamp = self._stamp(state)
            state["items"][doc] = {"deletedAt": stamp, "updatedAt": stamp}
            state["count"] -= 1
            state["lastChange"] = stamp
            return {"doc": doc, "deletedAt": rfc3339_ms(stamp)}

    def wipe(self, ws):
        with self._lock:
            state = self._state(ws, create=True)
            stamp = self._stamp(state)
            state["items"].clear()
            state["clips"].clear()
            state.update(count=0, backup=False, wipedAt=stamp, lastChange=stamp)
            return {"wipedAt": rfc3339_ms(stamp)}

    def clear_backup(self, ws):
        """Backup turned off on the phone (not Forget everything): deletes every item and tombstone,
        keeps the saved-answer shelf and writes no wipedAt, so other phones never run a wipe."""
        with self._lock:
            state = self._state(ws)
            if state is None:
                return {"backup": False}
            stamp = self._stamp(state)
            state["items"].clear()
            state.update(count=0, backup=False, lastChange=stamp)
            return {"backup": False}

    def mark_migrated(self, ws):
        with self._lock:
            state = self._state(ws, create=True)
            state.setdefault("migratedAt", self._now_ms())

    def summary(self, ws, memory_moved):
        with self._lock:
            return _summary(self._state(ws), memory_moved)

    def clips(self, ws):
        with self._lock:
            state = self._state(ws)
            rows = sorted((state or {"clips": {}})["clips"].values(), key=lambda clip: (clip.get("savedAt") or 0, clip["id"]))
            return [_clip_view(clip) for clip in rows]

    def clip_save(self, ws, clip_id, title, text, saved_at=..., allow_over=False):
        with self._lock:
            state = self._state(ws, create=True)
            existing = state["clips"].get(clip_id)
            if existing:
                if (existing["title"], existing["text"]) != (title, text):
                    _fail(409, "save_request_reused", "Use a new request identifier for a different note.")
                return _clip_view(existing)
            if len(state["clips"]) >= MemoryLimits.CLIPS and not allow_over:
                _fail(409, "saved_answers_full", "Delete a saved answer before saving another one.")
            # A migrated note keeps its own savedAt (null when it never had one: no invented dates).
            clip = {"id": clip_id, "title": title, "text": text,
                    "savedAt": self._clock() if saved_at is ... else saved_at}
            state["clips"][clip_id] = clip
            return _clip_view(clip)

    def clip_delete(self, ws, clip_id):
        with self._lock:
            state = self._state(ws)
            if state:
                state["clips"].pop(clip_id, None)
        return self.clips(ws)


class MemoryRoutes:
    """The section 3.4 operations, shared by the local relay and the hosted adapter. Each needs
    `memory_store` and the scope methods `_memory_scope(device)` / `_memory_scope_owner(owner)`,
    which authorise (assistant device or workspace capability) and return the server-internal
    {"ws", "memoryMoved", "savedVersion"}; that dict is never sent to a client."""

    def memory_page(self, device, since=None, cursor=None):
        since_ms, cursor_ms = parse_since(since), parse_cursor(cursor)
        after = max(since_ms or 0, cursor_ms or 0)
        scope = self._memory_scope(device)
        return self.memory_store.page(scope["ws"], after)

    def memory_put(self, device, doc, blob, version, if_version=None):
        doc, blob = _memory_doc(doc), _memory_blob(blob)
        version = _memory_version(version)
        if if_version is not None:
            if_version = _memory_version(if_version, "ifVersion", minimum=0)
        scope = self._memory_scope(device)
        return self.memory_store.put(scope["ws"], doc, blob, version, if_version)

    def memory_delete(self, device, doc):
        doc = _memory_doc(doc)
        scope = self._memory_scope(device)
        return self.memory_store.delete(scope["ws"], doc)

    def memory_wipe(self, device, confirm):
        """confirm "wipe" = Forget everything (items, tombstones, saved answers, wipedAt);
        confirm "backup_off" = the wearer turned the backup off (items and tombstones only)."""
        if confirm not in ("wipe", "backup_off"):
            _fail(400, "confirm_required", "Confirm the wipe to continue.")
        scope = self._memory_scope(device)
        if confirm == "backup_off":
            return self.memory_store.clear_backup(scope["ws"])
        return self.memory_store.wipe(scope["ws"])

    def migrate_out(self, device, note_ids):
        """Section 12 step 5. Notes starting "AI answer saved by you." are copied to the saved-answer shelf
        first (idempotent by note id), then ONE relay transaction deletes exactly the listed notes, clears
        deletedNote and saveReceipts and sets memoryMoved. Nothing is deleted if the set differs."""
        if not isinstance(note_ids, list) or len(note_ids) > PairingRelay.SAVED_LIMIT:
            _fail(400, "invalid_note_ids", "A valid list of saved-note identifiers is required.")
        note_ids = [PairingRelay._saved_id(value) for value in note_ids]
        if len(set(note_ids)) != len(note_ids):
            _fail(400, "invalid_note_ids", "A valid list of saved-note identifiers is required.")
        scope = self._memory_scope(device, notes=True)
        if not scope["memoryMoved"]:
            if set(note_ids) != {note["id"] for note in scope["notes"]}:
                _fail(409, "notes_changed", "Your saved notes changed. Bring them over again.")
            for note in scope["notes"]:
                if note["text"].startswith(CLIP_PREFIX):
                    self.memory_store.clip_save(scope["ws"], note["id"], note["title"], note["text"],
                                                saved_at=note.get("savedAt"), allow_over=True)
        result = self._migrate_out_commit(device, note_ids)
        self.memory_store.mark_migrated(scope["ws"])
        return result

    def assistant_save_routed(self, device, request_id, title, text):
        """POST /api/device/assistant/save. Before the move: today's server note. After it, an answer saved
        from /glasses (text starts "AI answer saved by you.") goes to the saved-answer shelf with the same
        response shape (decision 6); anything else stays refused with 409 memory_moved."""
        try:
            return self.assistant_save(device, request_id, title, text)
        except PairingError as error:
            if error.code != "memory_moved" or not isinstance(text, str) or not text.startswith(CLIP_PREFIX):
                raise
        request_id = PairingRelay._saved_id(request_id)
        title, text = _text(title, 120), _text(text, 6000)
        if not title.strip() or not text.strip() or len(text.encode("utf-8")) > 6000:
            _fail(400, "invalid_saved_note", "Use a title up to 120 characters and note text up to 6000 UTF-8 bytes.")
        scope = self._memory_scope(device)
        self.memory_store.clip_save(scope["ws"], request_id, title, text)
        return {"id": request_id, "saved": [], "version": scope["savedVersion"]}

    def clips(self, device):
        scope = self._memory_scope(device)
        return {"clips": self.memory_store.clips(scope["ws"]), "limit": MemoryLimits.CLIPS}

    def clip_delete(self, device, clip_id):
        clip_id = _clip_id(clip_id)
        scope = self._memory_scope(device)
        return {"clips": self.memory_store.clip_delete(scope["ws"], clip_id), "limit": MemoryLimits.CLIPS}

    def owner_memory(self, owner):
        scope = self._memory_scope_owner(owner)
        return self.memory_store.summary(scope["ws"], scope["memoryMoved"])

    def owner_memory_wipe(self, owner, confirm):
        if confirm != "wipe":
            _fail(400, "confirm_required", "Confirm the wipe to continue.")
        scope = self._memory_scope_owner(owner)
        return self.memory_store.wipe(scope["ws"])

    def owner_clips(self, owner):
        scope = self._memory_scope_owner(owner)
        return {"clips": self.memory_store.clips(scope["ws"]), "limit": MemoryLimits.CLIPS}

    def owner_clip_delete(self, owner, clip_id):
        clip_id = _clip_id(clip_id)
        scope = self._memory_scope_owner(owner)
        return {"clips": self.memory_store.clip_delete(scope["ws"], clip_id), "limit": MemoryLimits.CLIPS}


# ---------------------------------------------------------------------------------------------------
# Hands lane (cloud bridge, wave 2). The wire contract is docs/cloud-bridge/WIRE.md v1, and its synthetic
# examples are ios/AsterPocketTests/Fixtures/hands-wire-v1.json.
#
# A job, event and decision mailbox between the phone (device routes, its existing device token) and the
# bridge on Aster's machine (bridge routes, the bridge's own token; only its SHA-256 is stored). Every rule
# and state transition lives in HandsStore. LocalHandsBackend keeps the documents in memory for local mode
# and tests; the Firestore backend is in cloud_pairing.py. The lane runs only when ASTER_HANDS_LANE is
# exactly "on" (make_hands_store returns None otherwise, and server.py answers 404). Server log lines carry
# codes, counts and milliseconds only, never a request, a label, heard words, steps, options, previews or
# results. Nothing here is deployed; the founder deploys.
# ---------------------------------------------------------------------------------------------------

HANDS_DEVICE_GETS = frozenset({"/api/device/hands/status", "/api/device/hands/jobs", "/api/device/hands/events",
                               "/api/device/hands/bridges"})
HANDS_DEVICE_POSTS = frozenset({"/api/device/hands/jobs", "/api/device/hands/decide", "/api/device/hands/steer",
                                "/api/device/hands/cancel", "/api/device/hands/stop_all", "/api/device/hands/resume",
                                "/api/device/hands/pair/claim", "/api/device/hands/pair/approve",
                                "/api/device/hands/bridges/revoke"})
HANDS_BRIDGE_GETS = frozenset({"/api/bridge/inbox"})
HANDS_BRIDGE_POSTS = frozenset({"/api/bridge/events", "/api/bridge/heartbeat", "/api/bridge/pair/start",
                                "/api/bridge/pair/poll"})
# Bridge routes that run their own checks: start has no token, and poll compares the token with the pairing.
HANDS_PAIR_POSTS = frozenset({"/api/bridge/pair/start", "/api/bridge/pair/poll"})

# The error messages of WIRE.md section 7 (the fixture's envelopes). Clients act on the code only.
_HANDS_MESSAGES = {
    "not_found": "That resource is not available.",
    "invalid_request": "The machine request is invalid.",
    "bridge_unknown": "This machine is not paired. Run aster-bridge pair.",
    "bridge_revoked": "This machine was removed. Run aster-bridge pair to connect it again.",
    "native_only": "Your machine is available only from the Aster phone app.",
    "device_scope": "Use only the approved phone connection for your machine.",
    "device_required": "Connect this view with a new code.",
    "assistant_pair_required": "Pair again and approve assistant access on the glasses.",
    "device_disconnected": "This device is disconnected. Pair again on the companion.",
    "bridge_scope": "Use only the machine's own connection for these routes.",
    "job_not_found": "That machine job is not here any more.",
    "ref_not_found": "That question is not open on this job.",
    "pairing_not_found": "That pairing code is not valid.",
    "hands_halted": "Your machine is stopped. Resume it on your phone first.",
    "machine_not_paired": "No machine is paired yet.",
    "machine_offline": "Your machine is offline right now.",
    "too_many_jobs": "Your machine already has 5 open jobs.",
    "already_resolved": "That was already answered.",
    "job_closed": "That machine job has already finished.",
    "ref_expired": "That question expired.",
    "pairing_expired": "That pairing code expired. Start pairing again on the machine.",
    "length_required": "Send one valid Content-Length header.",
    "request_too_large": "This request is too large.",
    "invalid_content_type": "Send JSON for this request.",
    "hands_rate_limited": "Too many machine requests. Try again in a minute.",
    "pair_rate_limited": "Too many pairing attempts. Wait a minute and try again.",
    "connection_unavailable": "The connection is temporarily unavailable. Try again shortly.",
}


class HandsError(PairingError):
    """A hands lane refusal. A PairingError, so server.py's existing handlers render it with the envelope
    {"error": {"code", "message"}}; HandsRoutes renders it the same way."""

    # For 503 connection_unavailable from the Firestore backend: the class name of the error it replaced (never its
    # message), so the server's log line tells a store bug inside a transaction from an outage. None otherwise.
    cause = None

    def __init__(self, status, code, message=None):
        super().__init__(status, code, message or _HANDS_MESSAGES.get(code, _HANDS_MESSAGES["invalid_request"]))

    def envelope(self):
        return {"error": {"code": self.code, "message": self.message}}


def _hands_fail(status, code):
    raise HandsError(status, code)


def hands_lane_enabled(environ):
    """The lane runs only when ASTER_HANDS_LANE is exactly "on"; unset, "off" or anything else leaves it off."""
    return environ.get("ASTER_HANDS_LANE") == "on"


class HandsLimits:
    """Every number of the wire contract, one copy: WIRE equals WIRE.md's fenced limits block (tested)."""
    WIRE = {
        "create": {"requestMin": 8, "request": 1200, "label": 20, "understood": 40, "heard": 2, "heardLine": 300,
                   "timezone": 64, "city": 60},
        "decide": {"text": 300},
        "steer": {"text": 300},
        "started": {"sessionLabel": 120},
        "progress": {"step": 40, "found": 3, "foundLine": 40, "minIntervalSec": 3},
        "question": {"header": 12, "question": 160, "optionsMin": 0, "optionsMax": 4, "option": 40},
        "confirm": {"title": 24, "target": 60, "recipients": 5, "recipient": 60, "preview": 280,
                    "decideWithinSec": 120, "expiryMarginSec": 5},
        "result": {"hero": 14, "label": 40, "rows": 3, "rowLabel": 16, "rowValue": 10, "summary": 300,
                   "sources": 5, "sourceName": 40, "sourceUrl": 300},
        "failed": {"text": 120},
        "notice": {"header": 40},
        "log": {"text": 200, "perJob": 50},
        "jobs": {"maxOpen": 5, "maxRunning": 3, "upEventsPerJob": 600},
        "kinds": {
            "prices": {"softSec": 20, "wrapSec": 45, "hardSec": 60, "extendedWrapSec": 165, "extendedHardSec": 180,
                       "whenOffline": "refuse", "queuedMaxSec": None},
            "lookup": {"softSec": 20, "wrapSec": 45, "hardSec": 60, "extendedWrapSec": 165, "extendedHardSec": 180,
                       "whenOffline": "refuse", "queuedMaxSec": None},
            "errand": {"softSec": None, "wrapSec": 570, "hardSec": 600, "extendedWrapSec": 870, "extendedHardSec": 900,
                       "whenOffline": "queue", "queuedMaxSec": 21600},
            "other": {"softSec": None, "wrapSec": 270, "hardSec": 300, "extendedWrapSec": 450, "extendedHardSec": 480,
                      "whenOffline": "queue", "queuedMaxSec": 21600},
        },
        "clocks": {"backstopGraceSec": 30, "pendingGraceSec": 30, "cancelWithoutBridgeSec": 60, "laneLossSec": 60,
                   "heartbeatSec": 20, "onlineWithinSec": 60, "stalledAfterSec": 90},
        "poll": {"deviceWaitMaxSec": 20, "bridgeWaitMaxSec": 25, "pageMax": 100, "deviceRereadSec": 1.5,
                 "bridgeRereadSec": 2.0, "waitSlots": 8, "busyRetryAfterMs": 1000},
        "bodies": {"deviceBytes": 16384, "bridgeEventsBytes": 65536, "bridgeEvents": 20, "bridgeOtherBytes": 4096},
        "bridge": {"name": 40, "version": 20, "runtimeVersion": 40, "warnings": 5, "warning": 80,
                   "flushMinIntervalSec": 1, "outboxMax": 500},
        "retention": {"closedJobSec": 86400, "openJobSec": 604800, "pairingAfterExpirySec": 600, "sweepEverySec": 600,
                      "sweepBatch": 200, "seenIds": 64},
        "pairing": {"codeDigits": 6, "expiresSec": 600, "words": 4, "codeRetries": 5},
        "rates": {"createPerHour": 30, "actionsPerMinute": 60, "readsPerMinute": 60, "bridgeEventsPerMinute": 120,
                  "heartbeatsPerMinute": 10, "pairStartsPerHour": 10, "pairClaimsPerHour": 10},
    }
    KINDS = WIRE["kinds"]
    MAX_OPEN = WIRE["jobs"]["maxOpen"]
    MAX_RUNNING = WIRE["jobs"]["maxRunning"]
    UP_PER_JOB = WIRE["jobs"]["upEventsPerJob"]
    LOG_PER_JOB = WIRE["log"]["perJob"]
    BACKSTOP_GRACE = WIRE["clocks"]["backstopGraceSec"]
    PENDING_GRACE = WIRE["clocks"]["pendingGraceSec"]
    CANCEL_WITHOUT_BRIDGE = WIRE["clocks"]["cancelWithoutBridgeSec"]
    ONLINE_WITHIN = WIRE["clocks"]["onlineWithinSec"]
    STALLED_AFTER = WIRE["clocks"]["stalledAfterSec"]
    DEVICE_WAIT_MAX = WIRE["poll"]["deviceWaitMaxSec"]
    BRIDGE_WAIT_MAX = WIRE["poll"]["bridgeWaitMaxSec"]
    PAGE = WIRE["poll"]["pageMax"]
    DEVICE_REREAD = WIRE["poll"]["deviceRereadSec"]
    BRIDGE_REREAD = WIRE["poll"]["bridgeRereadSec"]
    WAIT_SLOTS = WIRE["poll"]["waitSlots"]
    BUSY_RETRY_MS = WIRE["poll"]["busyRetryAfterMs"]
    BRIDGE_EVENTS = WIRE["bodies"]["bridgeEvents"]
    BRIDGE_EVENTS_BYTES = WIRE["bodies"]["bridgeEventsBytes"]
    CLOSED_JOB_TTL = WIRE["retention"]["closedJobSec"]
    OPEN_JOB_TTL = WIRE["retention"]["openJobSec"]
    PAIRING_AFTER_EXPIRY = WIRE["retention"]["pairingAfterExpirySec"]
    SWEEP_EVERY = WIRE["retention"]["sweepEverySec"]
    SWEEP_BATCH = WIRE["retention"]["sweepBatch"]
    SEEN_IDS = WIRE["retention"]["seenIds"]
    PAIRING_EXPIRES = WIRE["pairing"]["expiresSec"]
    CODE_RETRIES = WIRE["pairing"]["codeRetries"]
    # Server-side bounds of this implementation (not on the wire).
    WRITES_PER_TRANSACTION = 25   # design section 3.8; the local backend records the most a transaction wrote
    EVENTS_PER_TRANSACTION = 10   # a bridge batch is applied 10 events per transaction (at most 21 writes)
    CLIENT_IDS = 16               # the phone's recent clientIds kept per job and per workspace, for retries
    DONE_REFS = 16                # resolved refs kept per job, so a late pinch is "already_resolved"
    APPROVALS_KEPT = 8            # unacknowledged allow-once approvals that stop everything can void


_HANDS_UP_TYPES = ("started", "progress", "question", "confirm", "resolved", "result", "failed", "cancelled", "notice",
                   "log")
_HANDS_KINDS = ("prices", "lookup", "errand", "other")
_HANDS_OPEN = ("queued", "running", "needs_you", "stalled", "cancelling", "stopping")
_HANDS_CLOSED = ("done", "failed", "cancelled", "stopped")
_HANDS_RUNTIMES = ("openclaw", "hermes", "standin")
_HANDS_SOURCES = ("lens", "band", "phone", "voice")
_HANDS_FAILED_CODES = ("blocked", "timeout", "gateway_down", "lost", "refused", "budget", "error", "machine_offline",
                       "machine_replaced", "machine_removed", "expired")
_HANDS_NOTICE_CODES = ("secret_requested", "payment_denied", "standing_grant_denied", "halted", "resumed")
_HANDS_UUID4 = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
_HANDS_JOB_ID = re.compile(r"j_[0-9a-f]{16}")
_HANDS_REF = re.compile(r"[qc]_[0-9a-f]{12}")
_HANDS_BRIDGE_ID = re.compile(r"b_[0-9a-f]{12}")
_HANDS_CODE = re.compile(r"[0-9]{6}")
_HANDS_TOKEN_HASH = re.compile(r"[0-9a-f]{64}")
_HANDS_TOKEN = re.compile(r"[A-Za-z0-9_-]{43}")   # 32 random bytes in base64url, no padding
_HANDS_LOCAL = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}")
_HANDS_INT = re.compile(r"[0-9]{1,16}")
_HANDS_CONTROL = re.compile("[\u0000-\u001f\u007f-\u009f\ud800-\udfff]")
_HANDS_TAILS = (" ·", ",", ";", ":", "-")
_HANDS_EPOCH_RANGE = (946684800000, 4102444800000)   # 2000-01-01 .. 2100-01-01 in epoch ms
_HANDS_MAX_INT = 9007199254740991

# words_for: 4 x 8 bits of sha256("aster-words|" + tokenHash) index this fixed list of 256 short, common words
# with no homophones. Both screens show the same four words, so he approves the machine he is looking at.
_WORDS = (
    "acorn", "anchor", "apple", "arrow", "atlas", "autumn", "badge", "bagel", "bamboo", "banjo", "barley", "basket",
    "beacon", "beetle", "bench", "birch", "bloom", "bolt", "bottle", "branch", "breeze", "brick", "bridge", "brook",
    "brush", "north", "bubble", "bucket", "butter", "button", "cabin", "cable", "cactus", "camel", "candle",
    "camera", "canal", "canoe", "canyon", "cargo", "carpet", "castle", "chalk", "cherry", "chess", "cinema",
    "circle", "cliff", "clock", "cloud", "clover", "coast", "cocoa", "comet", "cookie", "copper", "cotton", "crane",
    "crown", "daisy", "dolphin", "dragon", "drum", "dune", "eagle", "earth", "echo", "elbow", "ember", "engine",
    "falcon", "feather", "fence", "fern", "field", "finch", "flag", "flame", "flint", "forest", "fossil", "garden",
    "ginger", "globe", "glove", "goose", "grape", "gravel", "guitar", "hammer", "harbor", "harp", "hazel", "hedge",
    "helmet", "heron", "honey", "island", "ivory", "jacket", "jade", "jelly", "jungle", "kayak", "kettle", "kitten",
    "kite", "ladder", "lake", "lamp", "lantern", "lava", "leaf", "lemon", "lever", "lily", "linen", "lion", "lizard",
    "lotus", "magnet", "mango", "marble", "meadow", "melon", "mint", "mirror", "moon", "moss", "mountain", "muffin",
    "needle", "nest", "nickel", "noodle", "ocean", "olive", "onion", "opal", "orange", "orbit", "orca", "otter",
    "owl", "paddle", "panda", "paper", "parrot", "pasta", "peach", "pebble", "pencil", "penguin", "pepper", "piano",
    "pickle", "pillow", "maple", "pirate", "pixel", "planet", "plaza", "pocket", "pond", "river", "poppy", "pumpkin",
    "puzzle", "rabbit", "radar", "radio", "raft", "rainbow", "raven", "ribbon", "robin", "rocket", "ruby", "saddle",
    "salmon", "satin", "scarf", "shell", "shield", "signal", "silk", "silver", "skate", "sled", "slope", "snail",
    "snow", "socket", "sofa", "spark", "sparrow", "spice", "spider", "sponge", "spoon", "spring", "statue", "stool",
    "stream", "sugar", "summit", "sunset", "sushi", "swan", "syrup", "table", "tablet", "taco", "tango", "teapot",
    "tent", "thunder", "ticket", "tiger", "toast", "tomato", "topaz", "torch", "toucan", "tower", "tractor", "trail",
    "trumpet", "tuba", "tulip", "tundra", "tunnel", "turtle", "umbrella", "unicorn", "valley", "vase", "velvet",
    "violet", "violin", "volcano", "waffle", "wagon", "wallet", "walnut", "walrus", "water", "whistle", "willow",
    "window", "winter", "wizard", "wolf", "yogurt", "zebra", "zipper",
)


def words_for(token_hash):
    digest = hashlib.sha256(("aster-words|" + token_hash).encode("ascii")).digest()
    return " ".join(_WORDS[byte] for byte in digest[:4])


# -- text, ids and times ---------------------------------------------------------------------------------------

def _hands_cut(text, limit):
    """WIRE.md section 2: keep the longest prefix that fits and ends just before a space; then drop trailing
    spaces and one trailing " ·", ",", ";", ":" or "-". No space inside the limit gives "": never cut a word."""
    if len(text) <= limit:
        return text
    index = text.rfind(" ", 0, limit + 1)
    if index <= 0:
        return ""
    out = text[:index].rstrip(" ")
    for tail in _HANDS_TAILS:
        if out.endswith(tail):
            out = out[:-len(tail)].rstrip(" ")
            break
    return out


def _hands_clean(value, limit, newlines=False):
    """Bridge text: control characters removed (newlines kept in a preview), NFC, outer spaces gone, cut at a
    word. The server never refuses a bridge text for its length."""
    if not isinstance(value, str):
        _hands_fail(400, "invalid_request")
    if newlines:
        value = "\n".join(_HANDS_CONTROL.sub("", line) for line in value.split("\n"))
    else:
        value = _HANDS_CONTROL.sub("", value)
    return _hands_cut(unicodedata.normalize("NFC", value).strip(), limit)


def _hands_text(value, limit, minimum=1):
    """Phone text: the phone cleans it first, so a control character or a length outside the range is a 400."""
    if not isinstance(value, str) or _HANDS_CONTROL.search(value):
        _hands_fail(400, "invalid_request")
    value = unicodedata.normalize("NFC", value).strip()
    if not minimum <= len(value) <= limit:
        _hands_fail(400, "invalid_request")
    return value


def _hands_match(pattern, value):
    if not isinstance(value, str) or not pattern.fullmatch(value):
        _hands_fail(400, "invalid_request")
    return value


def _hands_choice(value, options):
    if not isinstance(value, str) or value not in options:
        _hands_fail(400, "invalid_request")
    return value


def _hands_flag(value):
    if type(value) is not bool:
        _hands_fail(400, "invalid_request")
    return value


def _hands_count(value, maximum=1000):
    if type(value) is not int or not 0 <= value <= maximum:
        _hands_fail(400, "invalid_request")
    return value


def _hands_exact(body, keys):
    if not isinstance(body, dict) or set(body) != set(keys):
        _hands_fail(400, "invalid_request")
    return body


def _hands_need(body, keys):
    """Bridge bodies: every listed key must be there; keys from a newer bridge are dropped."""
    if not isinstance(body, dict) or not set(keys) <= set(body):
        _hands_fail(400, "invalid_request")
    return body


def _hands_ms(value):
    """RFC 3339 text -> epoch milliseconds, or None."""
    import datetime
    if not isinstance(value, str) or len(value) > 40:
        return None
    match = _RFC3339.fullmatch(value)
    if not match:
        return None
    year, month, day, hour, minute, second, fraction, zone = match.groups()
    try:
        offset = datetime.timedelta(0) if zone in ("Z", "z") else datetime.timedelta(
            hours=int(zone[1:3]), minutes=int(zone[4:6])) * (1 if zone[0] == "+" else -1)
        stamp = datetime.datetime(int(year), int(month), int(day), int(hour), int(minute), int(second),
                                  tzinfo=datetime.timezone(offset))
    except (ValueError, OverflowError):
        return None
    millis = int(stamp.timestamp()) * 1000 + int((fraction or ".0")[1:4].ljust(3, "0"))
    return millis if _HANDS_EPOCH_RANGE[0] <= millis <= _HANDS_EPOCH_RANGE[1] else None


def _hands_time(value):
    """A bridge time, normalised to the wire form (UTC with milliseconds)."""
    millis = _hands_ms(value)
    if millis is None:
        _hands_fail(400, "invalid_request")
    return rfc3339_ms(millis)


def _hands_iso(millis):
    return None if millis is None else rfc3339_ms(millis)


def _hands_remember(items, value, keep):
    items.append(value)
    del items[:-keep]


# -- validators (WIRE.md sections 4, 5, 8) -----------------------------------------------------------------------

def validate_create(body):
    _hands_exact(body, ("clientJobId", "kind", "label", "understood", "request", "heard", "context", "offRecord"))
    limits = HandsLimits.WIRE["create"]
    heard, context = body["heard"], _hands_exact(body["context"], ("timezone", "local", "city"))
    if not isinstance(heard, list) or len(heard) > limits["heard"]:
        _hands_fail(400, "invalid_request")
    local = _hands_match(_HANDS_LOCAL, context["local"])
    if _hands_ms(local) is None:
        _hands_fail(400, "invalid_request")
    return {"clientJobId": _hands_match(_HANDS_UUID4, body["clientJobId"]),
            "kind": _hands_choice(body["kind"], _HANDS_KINDS),
            "label": _hands_text(body["label"], limits["label"]),
            "understood": _hands_text(body["understood"], limits["understood"], minimum=0),
            "request": _hands_text(body["request"], limits["request"], minimum=limits["requestMin"]),
            "heard": [_hands_text(line, limits["heardLine"]) for line in heard],
            "context": {"timezone": _hands_text(context["timezone"], limits["timezone"]), "local": local,
                        "city": None if context["city"] is None else _hands_text(context["city"], limits["city"])},
            "offRecord": _hands_flag(body["offRecord"])}


def validate_decide(body):
    kind = body.get("kind") if isinstance(body, dict) else None
    if kind == "question":
        _hands_exact(body, ("jobId", "ref", "kind", "choice", "text", "source", "clientId"))
        choice, text = body["choice"], body["text"]
        if (choice is None) == (text is None):
            _hands_fail(400, "invalid_request")   # exactly one of a choice and a free-text answer
        if choice is not None and (type(choice) is not int or
                                   not 1 <= choice <= HandsLimits.WIRE["question"]["optionsMax"]):
            _hands_fail(400, "invalid_request")
        clean = {"choice": choice, "text": None if text is None else _hands_text(text, HandsLimits.WIRE["decide"]["text"])}
        prefix = "q_"
    elif kind == "confirm":
        _hands_exact(body, ("jobId", "ref", "kind", "decision", "source", "shownMs", "clientId"))
        decision = _hands_choice(body["decision"], ("approve", "deny"))
        if decision == "approve" and body["source"] == "voice":
            _hands_fail(400, "invalid_request")   # the voice model has no approve tool: nothing is approved by voice
        clean = {"decision": decision, "shownMs": _hands_count(body["shownMs"], 86_400_000)}
        prefix = "c_"
    else:
        _hands_fail(400, "invalid_request")
    ref = _hands_match(_HANDS_REF, body["ref"])
    if not ref.startswith(prefix):
        _hands_fail(400, "invalid_request")
    return {"jobId": _hands_match(_HANDS_JOB_ID, body["jobId"]), "ref": ref, "kind": kind, **clean,
            "source": _hands_choice(body["source"], _HANDS_SOURCES), "clientId": _hands_match(_HANDS_UUID4, body["clientId"])}


def validate_steer(body):
    _hands_exact(body, ("jobId", "text", "extend", "clientId"))
    return {"jobId": _hands_match(_HANDS_JOB_ID, body["jobId"]),
            "text": _hands_text(body["text"], HandsLimits.WIRE["steer"]["text"]),
            "extend": _hands_flag(body["extend"]), "clientId": _hands_match(_HANDS_UUID4, body["clientId"])}


def validate_heartbeat(body):
    _hands_need(body, ("version", "runtime", "runtimeVersion", "gateway", "running", "queued", "admin", "update",
                       "updateAt", "warnings"))
    limits = HandsLimits.WIRE["bridge"]
    version = _hands_clean(body["version"], limits["version"])
    warnings = body["warnings"]
    if not version or not isinstance(warnings, list):
        _hands_fail(400, "invalid_request")
    warnings = [line for line in (_hands_clean(item, limits["warning"]) for item in warnings) if line]
    update = body["update"]
    if update is not None:
        _hands_choice(update, ("ok", "rolled_back", "rolled_back_bridge", "failed"))
    return {"version": version, "runtime": _hands_choice(body["runtime"], _HANDS_RUNTIMES),
            "runtimeVersion": _hands_clean(body["runtimeVersion"], limits["runtimeVersion"]),
            "gateway": _hands_choice(body["gateway"], ("up", "down", "incompatible")),
            "running": _hands_count(body["running"]), "queued": _hands_count(body["queued"]),
            "admin": _hands_flag(body["admin"]), "update": update,
            "updateAt": None if body["updateAt"] is None else _hands_time(body["updateAt"]),
            "warnings": warnings[:limits["warnings"]]}


def validate_pair_start(body):
    _hands_exact(body, ("name", "runtime", "version", "tokenHash"))
    limits = HandsLimits.WIRE["bridge"]
    return {"name": _hands_text(body["name"], limits["name"]), "runtime": _hands_choice(body["runtime"], _HANDS_RUNTIMES),
            "version": _hands_text(body["version"], limits["version"]),
            "tokenHash": _hands_match(_HANDS_TOKEN_HASH, body["tokenHash"])}


def _clean_started(body):
    _hands_need(body, ("runtime", "sessionLabel"))
    return {"runtime": _hands_choice(body["runtime"], _HANDS_RUNTIMES),
            "sessionLabel": _hands_clean(body["sessionLabel"], HandsLimits.WIRE["started"]["sessionLabel"])}


def _clean_progress(body):
    _hands_need(body, ("step", "found", "slot"))
    limits = HandsLimits.WIRE["progress"]
    step = _hands_clean(body["step"], limits["step"])
    if not any(char.isalpha() for char in step) or not isinstance(body["found"], list):
        _hands_fail(400, "invalid_request")
    found = []
    for line in body["found"]:   # distinct lines, newest last
        line = _hands_clean(line, limits["foundLine"])
        if line:
            if line in found:
                found.remove(line)
            found.append(line)
    return {"step": step, "found": found[-limits["found"]:], "slot": _hands_choice(body["slot"], ("running", "waiting"))}


def _clean_question(body):
    _hands_need(body, ("ref", "header", "question", "options", "multi", "other", "expiresAt"))
    limits = HandsLimits.WIRE["question"]
    ref, question = _hands_match(_HANDS_REF, body["ref"]), _hands_clean(body["question"], limits["question"])
    if not ref.startswith("q_") or not question or not isinstance(body["options"], list):
        _hands_fail(400, "invalid_request")
    options = [option for option in (_hands_clean(item, limits["option"]) for item in body["options"]) if option]
    options = options[:limits["optionsMax"]]
    other = _hands_flag(body["other"]) or len(options) <= 1   # 0 or 1 options: always a free-text question
    return {"ref": ref, "header": _hands_clean(body["header"], limits["header"]), "question": question,
            "options": options, "multi": _hands_flag(body["multi"]), "other": other,
            "expiresAt": _hands_time(body["expiresAt"])}


def _clean_confirm(body):
    _hands_need(body, ("ref", "verb", "title", "target", "recipients", "preview", "risk", "source", "expiresAt"))
    limits = HandsLimits.WIRE["confirm"]
    ref, title = _hands_match(_HANDS_REF, body["ref"]), _hands_clean(body["title"], limits["title"])
    if not ref.startswith("c_") or not title or not isinstance(body["recipients"], list):
        _hands_fail(400, "invalid_request")
    recipients = [name for name in (_hands_clean(item, limits["recipient"]) for item in body["recipients"]) if name]
    return {"ref": ref, "verb": _hands_choice(body["verb"], ("send", "post", "delete", "allow")), "title": title,
            "target": _hands_clean(body["target"], limits["target"]), "recipients": recipients[:limits["recipients"]],
            "preview": _hands_clean(body["preview"], limits["preview"], newlines=True),
            "risk": _hands_choice(body["risk"], ("external", "public", "destructive", "other")),
            "source": _hands_choice(body["source"], ("ask_user", "exec", "plugin", "system-agent")),
            "expiresAt": _hands_time(body["expiresAt"])}


def _clean_resolved(body):
    _hands_need(body, ("ref", "outcome", "by"))
    ref = _hands_match(_HANDS_REF, body["ref"])
    outcomes = (("answered", "cancelled", "expired", "rejected") if ref.startswith("q_")
                else ("approved", "denied", "cancelled", "expired", "rejected"))
    return {"ref": ref, "outcome": _hands_choice(body["outcome"], outcomes),
            "by": _hands_choice(body["by"], ("aster", "elsewhere", "timeout"))}


def _clean_result(body):
    _hands_need(body, ("hero", "label", "rows", "summary", "sources", "checkedAt", "confidence", "private", "stoppedAt"))
    limits = HandsLimits.WIRE["result"]
    hero, summary = _hands_clean(body["hero"], 10 ** 6), _hands_clean(body["summary"], 10 ** 6)
    if len(hero) > limits["hero"]:   # a hero is never cut: a long one moves to the front of the summary
        summary, hero = ("%s. %s" % (hero, summary)).strip(), ""
    if not isinstance(body["rows"], list) or not isinstance(body["sources"], list):
        _hands_fail(400, "invalid_request")
    rows = []
    for row in body["rows"]:   # invalid rows are dropped, never the result
        if not isinstance(row, dict) or not isinstance(row.get("label"), str) or not isinstance(row.get("value"), str):
            continue
        label, value = _hands_clean(row["label"], limits["rowLabel"]), _hands_clean(row["value"], limits["rowValue"])
        if label and value and len(rows) < limits["rows"]:
            rows.append({"label": label, "value": value})
    sources = []
    for source in body["sources"]:   # pages actually read, https only
        if not isinstance(source, dict) or not isinstance(source.get("name"), str) or not isinstance(source.get("url"), str):
            continue
        url, name = source["url"], _hands_clean(source["name"], limits["sourceName"])
        if (url.startswith("https://") and len(url) <= limits["sourceUrl"] and not _HANDS_CONTROL.search(url)
                and " " not in url and name and len(sources) < limits["sources"]):
            sources.append({"name": name, "url": url})
    stopped = body["stoppedAt"]
    if stopped is not None and (type(stopped) is not int or not 0 < stopped <= 100_000):
        _hands_fail(400, "invalid_request")
    return {"hero": hero, "label": _hands_clean(body["label"], limits["label"]), "rows": rows,
            "summary": _hands_cut(summary, limits["summary"]), "sources": sources,
            "checkedAt": _hands_time(body["checkedAt"]),
            "confidence": _hands_choice(body["confidence"], ("checked", "estimate", "unsure")),
            "private": _hands_flag(body["private"]), "stoppedAt": stopped}


def _clean_failed(body):
    _hands_need(body, ("code", "text"))
    return {"code": _hands_choice(body["code"], _HANDS_FAILED_CODES),
            "text": _hands_clean(body["text"], HandsLimits.WIRE["failed"]["text"])}


def _clean_cancelled(body):
    _hands_need(body, ("by",))
    return {"by": _hands_choice(body["by"], ("aster", "stop_all", "elsewhere"))}


def _clean_notice(body):
    _hands_need(body, ("code", "header", "aborted", "cronPaused"))
    code = _hands_choice(body["code"], _HANDS_NOTICE_CODES)
    header = _hands_clean(body["header"], HandsLimits.WIRE["notice"]["header"]) if code == "secret_requested" else None
    counts = {key: (_hands_count(body[key], 10_000) if code == "halted" else None) for key in ("aborted", "cronPaused")}
    return {"code": code, "header": header, **counts}


def _clean_log(body):
    _hands_need(body, ("text",))
    return {"text": _hands_clean(body["text"], HandsLimits.WIRE["log"]["text"])}


_HANDS_CLEANERS = {"started": _clean_started, "progress": _clean_progress, "question": _clean_question,
                   "confirm": _clean_confirm, "resolved": _clean_resolved, "result": _clean_result,
                   "failed": _clean_failed, "cancelled": _clean_cancelled, "notice": _clean_notice, "log": _clean_log}


def validate_up_batch(body):
    """POST /api/bridge/events. A structural problem anywhere refuses the whole batch with 400 (the bridge then
    posts it one event at a time); more than 20 events or 64 KB is 413. Texts are cleaned and cut, never refused."""
    if not isinstance(body, dict) or set(body) != {"events"} or not isinstance(body["events"], list):
        _hands_fail(400, "invalid_request")
    if len(body["events"]) > HandsLimits.BRIDGE_EVENTS:
        _hands_fail(413, "request_too_large")
    try:
        size = len(json.dumps(body, ensure_ascii=False).encode("utf-8", "surrogatepass"))
    except (TypeError, ValueError):
        _hands_fail(400, "invalid_request")
    if size > HandsLimits.BRIDGE_EVENTS_BYTES:
        _hands_fail(413, "request_too_large")
    clean = []
    for event in body["events"]:
        _hands_need(event, ("id", "jobId", "type", "bridgeAt", "body"))
        kind = _hands_choice(event["type"], _HANDS_UP_TYPES)
        event_body = _HANDS_CLEANERS[kind](event["body"])
        workspace_notice = kind == "notice" and event_body["code"] in ("halted", "resumed")
        if event["jobId"] is None:
            if not workspace_notice:
                _hands_fail(400, "invalid_request")
        elif workspace_notice:
            _hands_fail(400, "invalid_request")
        else:
            _hands_match(_HANDS_JOB_ID, event["jobId"])
        clean.append({"id": _hands_match(_HANDS_UUID4, event["id"]), "jobId": event["jobId"], "type": kind,
                      "bridgeAt": _hands_time(event["bridgeAt"]), "body": event_body})
    return clean


def _hands_object(body):
    if not isinstance(body, dict):
        _hands_fail(400, "invalid_request")
    return body


def _hands_client(body, keys):
    _hands_exact(body, keys)
    _hands_match(_HANDS_UUID4, body["clientId"])
    return body


def _hands_query(query, spec, required=()):
    """A strict query string: only the keys in spec, each once. A tuple of strings is a set of values; a pair of
    integers (minimum, maximum or None) is a whole-number range."""
    fields = {}
    if query:
        try:
            parsed = urllib.parse.parse_qs(query, keep_blank_values=True, strict_parsing=True)
        except ValueError:
            _hands_fail(400, "invalid_request")
        for name, values in parsed.items():
            if name not in spec or len(values) != 1:
                _hands_fail(400, "invalid_request")
            allowed, value = spec[name], values[0]
            if isinstance(allowed[0], str):
                fields[name] = _hands_choice(value, allowed)
            else:
                if not _HANDS_INT.fullmatch(value):
                    _hands_fail(400, "invalid_request")
                number, (low, high) = int(value), allowed
                if number < low or (high is not None and number > high) or number > _HANDS_MAX_INT:
                    _hands_fail(400, "invalid_request")
                fields[name] = number
    if any(name not in fields for name in required):
        _hands_fail(400, "invalid_request")
    return fields


# -- storage ---------------------------------------------------------------------------------------------------

class _LocalHandsTx:
    """One local transaction. Like Firestore's: every read comes before the first write, and the writes land
    together at commit (or not at all)."""

    def __init__(self, backend):
        self._backend = backend
        self.writes = {}

    def _read(self, key):
        if self.writes:
            raise AssertionError("A hands transaction read a document after writing one.")
        return deepcopy(self._backend._get(key))

    def head(self, ws):
        return self._read(("head", ws))

    def job(self, ws, job_id):
        return self._read(("jobs", ws, job_id))

    def up(self, ws, seq):
        return self._read(("up", ws, seq))

    def down(self, ws, seq):
        return self._read(("down", ws, seq))

    def bridge(self, token_hash):
        return self._read(("bridges", token_hash))

    def pairing(self, code):
        return self._read(("pairings", code))

    def set_head(self, ws, doc):
        self.writes[("head", ws)] = deepcopy(doc)

    def set_job(self, ws, doc):
        self.writes[("jobs", ws, doc["jobId"])] = deepcopy(doc)

    def set_up(self, ws, doc):
        self.writes[("up", ws, doc["seq"])] = deepcopy(doc)

    def set_down(self, ws, doc):
        self.writes[("down", ws, doc["seq"])] = deepcopy(doc)

    def set_bridge(self, token_hash, doc):
        self.writes[("bridges", token_hash)] = deepcopy(doc)

    def set_pairing(self, code, doc):
        self.writes[("pairings", code)] = deepcopy(doc)

    def delete_pairing(self, code):
        self.writes[("pairings", code)] = None


class LocalHandsBackend:
    """In-memory hands documents for local mode, development and tests, laid out like the Firestore backend:
    per workspace a head, jobs and up/down events named by seq; globally the paired bridges (by token hash)
    and the pairing codes. Never used on a hosted service (cloud_pairing.py brings Firestore there)."""

    def __init__(self):
        self._lock = threading.RLock()
        self._spaces = {}
        self._global = {"bridges": {}, "pairings": {}}
        self.max_writes = 0      # the most documents one transaction wrote (tests check the 25-write bound)
        self.transactions = 0

    def _get(self, key):
        if key[0] in self._global:
            return self._global[key[0]].get(key[1])
        space = self._spaces.get(key[1])
        if space is None:
            return None
        return space["head"] if key[0] == "head" else space[key[0]].get(key[2])

    def _put(self, key, doc):
        if key[0] in self._global:
            table, name = self._global[key[0]], key[1]
        else:
            space = self._spaces.setdefault(key[1], {"head": None, "jobs": {}, "up": {}, "down": {}})
            if key[0] == "head":
                space["head"] = doc
                return
            table, name = space[key[0]], key[2]
        if doc is None:
            table.pop(name, None)
        else:
            table[name] = doc

    def transact(self, callback):
        with self._lock:
            tx = _LocalHandsTx(self)
            result = callback(tx)
            for key, doc in tx.writes.items():
                self._put(key, doc)
            self.transactions += 1
            self.max_writes = max(self.max_writes, len(tx.writes))
            return result

    def head(self, ws):
        with self._lock:
            return deepcopy(self._get(("head", ws)))

    def job(self, ws, job_id):
        with self._lock:
            return deepcopy(self._get(("jobs", ws, job_id)))

    def jobs(self, ws):
        with self._lock:
            return deepcopy(list((self._spaces.get(ws) or {"jobs": {}})["jobs"].values()))

    def _page(self, ws, name, after, limit):
        with self._lock:
            events = (self._spaces.get(ws) or {name: {}})[name]
            return deepcopy([events[seq] for seq in sorted(events) if seq > after][:limit])

    def up_page(self, ws, after, limit):
        return self._page(ws, "up", after, limit)

    def down_page(self, ws, after, limit):
        return self._page(ws, "down", after, limit)

    def events_before(self, ws, name, before_ms, limit):
        """Up or down events written before before_ms, oldest first (the sweep's candidates)."""
        with self._lock:
            events = (self._spaces.get(ws) or {name: {}})[name].values()
            return deepcopy(sorted((doc for doc in events if doc["at"] < before_ms), key=lambda doc: (doc["at"], doc["seq"]))[:limit])

    def bridge(self, token_hash):
        with self._lock:
            return deepcopy(self._global["bridges"].get(token_hash))

    def pairings_before(self, before_ms, limit):
        """Codes of pairing documents that expired before before_ms."""
        with self._lock:
            return sorted(code for code, doc in self._global["pairings"].items() if doc["expiresAt"] < before_ms)[:limit]

    def delete(self, ws, jobs=(), up=(), down=()):
        with self._lock:
            for name, keys in (("jobs", jobs), ("up", up), ("down", down)):
                for key in keys:
                    self._put((name, ws, key), None)

    def delete_pairings(self, codes):
        with self._lock:
            for code in codes:
                self._put(("pairings", code), None)

    def dump(self):
        """Tests only: everything this backend holds."""
        with self._lock:
            return deepcopy({"spaces": self._spaces, **self._global})


# -- the store ---------------------------------------------------------------------------------------------------

class _HandsReply:
    """A work operation's reply with an explicit write flag (write=False: nothing changed, nothing is written)."""

    def __init__(self, value, write=True):
        self.value, self.write = value, write


class _HandsWork:
    """One transaction's worth of lane changes. It reads the head, every open job and the down job events that
    may still hold heard words up front; changes happen in memory; flush() writes everything at the end (so a
    read never follows a write, as Firestore requires)."""

    def __init__(self, store, tx, ws, now, head, also=()):
        self.store, self.tx, self.ws, self.now, self.head = store, tx, ws, now, head
        self.jobs, self.downs = {}, {}
        self.changed, self.rewritten, self.new_up, self.new_down = set(), set(), [], []
        self.load(list(head["open"]) + [job_id for job_id in also if job_id])
        # Transactional writes never leave an open id without its job document; should one ever appear, it is dropped
        # here, once, so every loop over the open jobs can rely on it.
        head["open"] = [job_id for job_id in head["open"] if self.jobs.get(job_id) is not None]
        for job_id in head["open"]:
            job = self.jobs[job_id]
            if job["startedAt"] is None and job["jobSeq"] is not None:
                self.downs[job["jobSeq"]] = tx.down(ws, job["jobSeq"])

    def load(self, job_ids):
        for job_id in job_ids:
            if job_id not in self.jobs:
                self.jobs[job_id] = self.tx.job(self.ws, job_id)

    def read_down(self, seq):
        if seq not in self.downs:
            self.downs[seq] = self.tx.down(self.ws, seq)
        return self.downs[seq]

    def touch(self, job):
        job["updatedAt"] = self.now
        self.changed.add(job["jobId"])

    def emit_up(self, job, kind, body, bridge_at=None):
        self.head["upSeq"] += 1
        doc = {"seq": self.head["upSeq"], "jobId": job["jobId"] if job else None, "type": kind, "at": self.now,
               "bridgeAt": bridge_at, "body": deepcopy(body)}
        self.new_up.append(doc)
        if job is not None:
            job["upCount"] += 1
            self.touch(job)
        return doc

    def emit_down(self, job_id, kind, body):
        self.head["downSeq"] += 1
        doc = {"seq": self.head["downSeq"], "jobId": job_id, "type": kind, "at": self.now, "body": deepcopy(body)}
        self.new_down.append(doc)
        return doc

    @staticmethod
    def end_pause(job, at):
        if job["needsYouSince"] is not None:
            job["pausedMs"] += max(0, at - job["needsYouSince"])
            job["needsYouSince"] = None

    def remember_ref(self, job, ref):
        _hands_remember(job["doneRefs"], ref, HandsLimits.DONE_REFS)

    def forget_heard(self, job):
        """B16: his words as heard live only in the job's down event, until it starts or closes."""
        doc = self.downs.get(job["jobSeq"])
        if doc is not None and doc["body"].get("heard"):
            doc["body"]["heard"] = []
            self.rewritten.add(doc["seq"])

    def close(self, job, state):
        self.end_pause(job, self.now)
        job["state"], job["closedAt"] = state, self.now
        if job["pending"] is not None:
            self.remember_ref(job, job["pending"]["ref"])
            job["pending"] = None
        if job["jobId"] in self.head["open"]:
            self.head["open"].remove(job["jobId"])
        if job["startedAt"] is None:
            self.forget_heard(job)
        self.touch(job)

    def fail(self, job, code, text):
        job["error"] = {"code": code, "text": text}
        self.emit_up(job, "failed", {"code": code, "text": text})
        self.close(job, "failed")

    def revive(self):
        """The bridge was heard from: stalled jobs run again, or wait for him when an undecided item is open."""
        self.head["bridge"]["lastHeard"] = self.now
        for job_id in self.head["open"]:
            job = self.jobs.get(job_id)
            if job is not None and job["state"] == "stalled":
                waiting = job["pending"] is not None and not job["pending"]["decided"]
                job["state"] = "needs_you" if waiting else "running"
                self.touch(job)

    def flush(self):
        self.head["updatedAt"] = self.now
        self.head["dueAt"] = self.store._due(self.head, self.jobs)
        for job_id in sorted(self.changed):
            self.tx.set_job(self.ws, self.jobs[job_id])
        for seq in sorted(self.rewritten):
            self.tx.set_down(self.ws, self.downs[seq])
        for doc in self.new_up:
            self.tx.set_up(self.ws, doc)
        for doc in self.new_down:
            self.tx.set_down(self.ws, doc)
        self.tx.set_head(self.ws, self.head)


class HandsStore:
    """Every hands lane rule and state transition (WIRE.md sections 4-13), over a backend. Each change is one
    backend transaction (reads first, at most 25 writes). Cloud Run gives CPU only during requests, so the
    time rules (stalled, the 60 s closes, the backstop, the queue limit, 7 days, the pending grace) run when the
    workspace is next touched, and retention sweeps run at most every 10 minutes per workspace. Long-polls wait
    on one Condition that every local write notifies, and re-read only the head document otherwise."""

    def __init__(self, backend, clock=None, monotonic=None, wait=None, slots=None):
        self.backend = backend
        self._clock = clock or time.time
        self._monotonic = monotonic or time.monotonic
        self._wait = wait or (lambda condition, timeout: condition.wait(timeout))
        self._slots = slots if slots is not None else threading.BoundedSemaphore(HandsLimits.WAIT_SLOTS)
        self._changed = threading.Condition()
        self._version = 0
        self._serial = 0
        self._live = {}

    # -- helpers -----------------------------------------------------------------------------------------------

    def _now(self):
        value = self._clock()
        if not isinstance(value, (int, float)) or not math.isfinite(value):
            raise RuntimeError("The hands clock is unavailable.")
        return int(round(value * 1000))

    @staticmethod
    def _draw_code():
        return "%06d" % secrets.randbelow(10 ** 6)

    @staticmethod
    def _new_bridge_id():
        return "b_" + secrets.token_hex(6)

    @staticmethod
    def _new_head(now):
        return {"upSeq": 0, "downSeq": 0, "downAck": 0, "nextNo": 1, "halted": False, "haltedAt": None, "open": [],
                "seenIds": [], "clientIds": [], "approveSeqs": [], "bridge": None, "upPurged": 0, "downPurged": 0,
                "dueAt": None, "updatedAt": now, "sweptAt": 0, "noticeDue": None}

    def _notify(self):
        with self._changed:
            self._version += 1
            self._changed.notify_all()

    def _transact(self, callback):
        result = self.backend.transact(callback)
        self._notify()
        return result

    def _run(self, ws, operation, also=(), create_head=True):
        """One work transaction for workspace ws. operation(work) changes the work and returns the reply, which is
        then written; a _HandsReply with write=False is returned without writing; raising writes nothing. With
        create_head=False and no workspace yet, operation(None) runs instead."""
        def commit(tx):
            now = self._now()
            head = tx.head(ws)
            if head is None and not create_head:
                reply = operation(None)
                return reply.value if isinstance(reply, _HandsReply) else reply
            work = _HandsWork(self, tx, ws, now, head or self._new_head(now), also)
            reply = operation(work)
            if isinstance(reply, _HandsReply):
                if reply.write:
                    work.flush()
                return reply.value
            work.flush()
            return reply
        return self._transact(commit)

    @staticmethod
    def _online(bridge, now):
        last = bridge.get("lastSeen")
        return last is not None and now - last < HandsLimits.ONLINE_WITHIN * 1000 and bridge.get("gateway") == "up"

    def _machine(self, head, now):
        bridge = (head or {}).get("bridge")
        if not bridge:
            return {"state": "never", "bridgeId": None, "name": None, "runtime": None, "version": None,
                    "runtimeVersion": None, "gateway": "unknown", "admin": None, "update": None, "updateAt": None,
                    "lastSeen": None}
        return {"state": "online" if self._online(bridge, now) else "offline", "bridgeId": bridge["bridgeId"],
                "name": bridge["name"], "runtime": bridge["runtime"], "version": bridge["version"],
                "runtimeVersion": bridge["runtimeVersion"], "gateway": bridge["gateway"], "admin": bridge["admin"],
                "update": bridge["update"], "updateAt": bridge["updateAt"], "lastSeen": _hands_iso(bridge["lastSeen"])}

    @staticmethod
    def _view(job):
        return {"jobId": job["jobId"], "no": job["no"], "state": job["state"], "kind": job["kind"], "label": job["label"],
                "understood": job["understood"], "createdAt": rfc3339_ms(job["createdAt"]),
                "startedAt": _hands_iso(job["startedAt"]), "closedAt": _hands_iso(job["closedAt"]),
                "lastStep": job["lastStep"], "found": list(job["found"]), "pending": deepcopy(job["pending"]),
                "result": deepcopy(job["result"]), "error": deepcopy(job["error"]), "limits": dict(job["limits"])}

    @staticmethod
    def _up_view(doc):
        return {"seq": doc["seq"], "jobId": doc["jobId"], "type": doc["type"], "at": rfc3339_ms(doc["at"]),
                "bridgeAt": _hands_iso(doc["bridgeAt"]), "body": deepcopy(doc["body"])}

    @staticmethod
    def _down_view(doc):
        return {"seq": doc["seq"], "jobId": doc["jobId"], "type": doc["type"], "at": rfc3339_ms(doc["at"]),
                "body": deepcopy(doc["body"])}

    @staticmethod
    def _running_ms(job, now):
        """Running time leaves out every span in which he was being asked (B11)."""
        if job["startedAt"] is None:
            return 0
        paused = job["pausedMs"] + (now - job["needsYouSince"] if job["needsYouSince"] is not None else 0)
        return now - job["startedAt"] - paused

    @staticmethod
    def _due(head, jobs):
        """The earliest epoch ms at which a time rule may change this workspace, or None."""
        times = []
        bridge = head.get("bridge")
        heard = bridge.get("lastHeard") if bridge else None
        for job_id in head["open"]:
            job = jobs[job_id]
            state, kind = job["state"], HandsLimits.KINDS[job["kind"]]
            times.append(job["createdAt"] + HandsLimits.OPEN_JOB_TTL * 1000)
            if state == "queued" and kind["queuedMaxSec"] is not None:
                times.append(job["createdAt"] + kind["queuedMaxSec"] * 1000)
            if job["pending"] is not None:
                times.append(_hands_ms(job["pending"]["expiresAt"]) + HandsLimits.PENDING_GRACE * 1000 + 1)
            if state in ("running", "needs_you") and heard is not None:
                times.append(heard + HandsLimits.STALLED_AFTER * 1000)
            if state in ("running", "stalled") and job["needsYouSince"] is None:
                limit = (job["limits"]["hardSec"] + HandsLimits.BACKSTOP_GRACE) * 1000
                times.append(job["startedAt"] + job["pausedMs"] + limit + 1)
            if state in ("cancelling", "stopping"):
                times.append(job["closingAt"] + HandsLimits.CANCEL_WITHOUT_BRIDGE * 1000)
        return min(times) if times else None

    def _prepare(self, ws):
        """Apply the time rules that are due, and sweep at most every 10 minutes. Returns the head (or None)."""
        head = self.backend.head(ws)
        if head is None:
            return None
        now, changed = self._now(), False
        if head.get("dueAt") is not None and now >= head["dueAt"]:
            self._run(ws, self._clocks, create_head=False)
            changed = True
        if now - (head.get("sweptAt") or 0) >= HandsLimits.SWEEP_EVERY * 1000:
            self.sweep(ws)
            changed = True
        return self.backend.head(ws) if changed else head

    def _clocks(self, work):
        if work is None:
            return _HandsReply(None, write=False)
        now, head = work.now, work.head
        bridge = head.get("bridge")
        heard = bridge.get("lastHeard") if bridge else None
        for job_id in list(head["open"]):
            job = work.jobs[job_id]
            kind = HandsLimits.KINDS[job["kind"]]
            if now - job["createdAt"] >= HandsLimits.OPEN_JOB_TTL * 1000:
                work.fail(job, "expired", "This job was open for 7 days, so it was closed.")
                continue
            if (job["state"] == "queued" and kind["queuedMaxSec"] is not None
                    and now - job["createdAt"] >= kind["queuedMaxSec"] * 1000):
                hours = kind["queuedMaxSec"] // 3600
                work.fail(job, "machine_offline", "Your machine was offline for %d hours, so the job never started." % hours)
                continue
            pending = job["pending"]
            if pending is not None:
                lapsed = _hands_ms(pending["expiresAt"]) + HandsLimits.PENDING_GRACE * 1000
                if now > lapsed:   # a dead bridge: the server resolves the item so the job can't wait forever
                    work.end_pause(job, lapsed)
                    work.emit_up(job, "resolved", {"ref": pending["ref"], "outcome": "expired", "by": "timeout"})
                    work.remember_ref(job, pending["ref"])
                    job["pending"] = None
                    if job["state"] == "needs_you":
                        job["state"] = "running"
                    work.touch(job)
            if (job["state"] in ("running", "needs_you") and heard is not None
                    and now - heard >= HandsLimits.STALLED_AFTER * 1000):
                job["state"] = "stalled"
                work.touch(job)
            if (job["state"] in ("running", "stalled")
                    and self._running_ms(job, now) > (job["limits"]["hardSec"] + HandsLimits.BACKSTOP_GRACE) * 1000):
                work.fail(job, "timeout", "Your machine stopped answering, so the job was ended.")
                continue
            if (job["state"] in ("cancelling", "stopping")
                    and now - job["closingAt"] >= HandsLimits.CANCEL_WITHOUT_BRIDGE * 1000):
                by = "aster" if job["state"] == "cancelling" else "stop_all"
                work.emit_up(job, "cancelled", {"by": by})
                work.close(job, "cancelled" if by == "aster" else "stopped")
        return None

    @staticmethod
    def _check_bridge(head, bridge):
        """A replaced or revoked bridge is refused at once, even while another instance still caches its token."""
        if head is None or head.get("bridge") is None or head["bridge"]["bridgeId"] != bridge["bridgeId"]:
            _hands_fail(401, "bridge_revoked")

    @staticmethod
    def _job(work, job_id):
        job = work.jobs.get(job_id)
        if job is None:
            _hands_fail(404, "job_not_found")
        return job

    # -- device side ----------------------------------------------------------------------------------------------

    def status(self, ws):
        head = self._prepare(ws)
        now = self._now()
        head = head or self._new_head(now)
        return {"lane": 1, "halted": head["halted"], "open": len(head["open"]), "upSeq": head["upSeq"],
                "machine": self._machine(head, now),
                "limits": {"maxOpen": HandsLimits.MAX_OPEN, "maxRunning": HandsLimits.MAX_RUNNING}}

    def create_job(self, ws, body):
        """POST jobs -> (201, reply) for a new job, (200, reply) for a retry with the same clientJobId."""
        clean = validate_create(body)
        self._prepare(ws)
        job_id = "j_" + hashlib.sha256(("aster-job|%s|%s" % (ws, clean["clientJobId"])).encode("ascii")).hexdigest()[:16]

        def operation(work):
            head, now = work.head, work.now
            existing = work.jobs.get(job_id)
            if existing is not None:
                return _HandsReply((200, {"job": self._view(existing), "machine": self._machine(head, now)}), write=False)
            if head["halted"]:
                _hands_fail(409, "hands_halted")
            if head["bridge"] is None:
                _hands_fail(409, "machine_not_paired")
            kind = HandsLimits.KINDS[clean["kind"]]
            if kind["whenOffline"] == "refuse" and not self._online(head["bridge"], now):
                _hands_fail(409, "machine_offline")
            if len(head["open"]) >= HandsLimits.MAX_OPEN:
                _hands_fail(409, "too_many_jobs")
            limits = {"softSec": kind["softSec"], "wrapSec": kind["wrapSec"], "hardSec": kind["hardSec"], "extended": False}
            number = head["nextNo"]
            head["nextNo"] += 1
            down = work.emit_down(job_id, "job", {"no": number, "request": clean["request"], "label": clean["label"],
                                                  "understood": clean["understood"], "kind": clean["kind"],
                                                  "heard": clean["heard"], "context": clean["context"],
                                                  "limits": limits, "offRecord": clean["offRecord"]})
            job = {"jobId": job_id, "no": number, "clientJobId": clean["clientJobId"], "state": "queued",
                   "kind": clean["kind"], "label": clean["label"], "understood": clean["understood"],
                   "request": clean["request"], "context": deepcopy(clean["context"]), "limits": dict(limits),
                   "createdAt": now, "updatedAt": now, "startedAt": None, "closedAt": None, "closingAt": None,
                   "needsYouSince": None, "pausedMs": 0, "lastStep": None, "found": [], "pending": None,
                   "result": None, "error": None, "upCount": 0, "logCount": 0, "seenIds": [], "clientIds": [],
                   "doneRefs": [], "jobSeq": down["seq"], "offRecord": clean["offRecord"]}
            work.jobs[job_id] = job
            work.touch(job)
            head["open"].append(job_id)
            return 201, {"job": self._view(job), "machine": self._machine(head, now)}
        return self._run(ws, operation, also=(job_id,))

    def list_jobs(self, ws, open_only=True):
        """GET jobs: the open jobs (open=1), or also the jobs closed in the last 24 h (open=0), oldest first."""
        head = self._prepare(ws)
        if head is None:
            return {"jobs": [], "upSeq": 0}
        now = self._now()
        if open_only:
            jobs = [self.backend.job(ws, job_id) for job_id in head["open"]]
        else:
            jobs = [job for job in self.backend.jobs(ws)
                    if job["closedAt"] is None or now - job["closedAt"] < HandsLimits.CLOSED_JOB_TTL * 1000]
        jobs = sorted((job for job in jobs if job is not None), key=lambda job: (job["createdAt"], job["no"]))
        return {"jobs": [self._view(job) for job in jobs], "upSeq": head["upSeq"]}

    def _up_page(self, ws, after, head):
        """One events page. It holds only events at or below the upSeq of the head that its halted and machine come
        from: an event written after that read (a stop everything's cancelled, the bridge's notice halted) comes on the
        next poll, so its halted is never older than the page (WIRE section 4)."""
        now = self._now()
        head = head or self._new_head(now)
        top = head["upSeq"]
        base = {"halted": head["halted"], "machine": self._machine(head, now), "retryAfterMs": None}
        if after > top or after < head["upPurged"]:
            return {"events": [], "next": top, "resync": True, **base}
        docs = self.backend.up_page(ws, after, HandsLimits.PAGE) if top > after else []
        events = [self._up_view(doc) for doc in docs if doc["seq"] <= top]
        return {"events": events, "next": events[-1]["seq"] if events else after, "resync": False, **base}

    def up_events(self, ws, after):
        return self._up_page(ws, after, self._prepare(ws))

    def wait_up(self, ws, after, wait, caller=None, peer_gone=None, info=None):
        """GET events: one page now, or hold up to `wait` seconds (at most 20) until an event comes."""
        return self._long_poll("up", ws, after, min(wait, HandsLimits.DEVICE_WAIT_MAX), caller, peer_gone, info)

    def decide(self, ws, body):
        clean = validate_decide(body)
        self._prepare(ws)

        def operation(work):
            head, now = work.head, work.now
            job = self._job(work, clean["jobId"])
            if clean["clientId"] in job["clientIds"]:
                return _HandsReply({"ok": True}, write=False)
            if clean["kind"] == "confirm" and clean["decision"] == "approve" and head["halted"]:
                _hands_fail(409, "hands_halted")   # B6: nothing is approved while the machine is stopped
            if job["state"] in _HANDS_CLOSED or job["state"] in ("cancelling", "stopping"):
                _hands_fail(409, "job_closed")
            pending = job["pending"]
            if pending is None or pending["ref"] != clean["ref"]:
                if clean["ref"] in job["doneRefs"]:
                    _hands_fail(409, "already_resolved")
                _hands_fail(404, "ref_not_found")
            if pending["decided"]:
                _hands_fail(409, "already_resolved")   # the first answer wins
            if now > _hands_ms(pending["expiresAt"]):
                _hands_fail(410, "ref_expired")
            if clean["kind"] == "question":
                if clean["choice"] is not None and clean["choice"] > len(pending["options"]):
                    _hands_fail(400, "invalid_request")
                label = pending["options"][clean["choice"] - 1] if clean["choice"] is not None else None
                work.emit_down(job["jobId"], "answer", {"ref": clean["ref"], "choice": clean["choice"], "label": label,
                                                        "text": clean["text"]})
            else:
                if pending["verb"] == "delete" and clean["decision"] == "approve" and clean["source"] != "phone":
                    _hands_fail(400, "invalid_request")   # no lens delete card in phase 1: deletes are phone-only
                decision = "allow-once" if clean["decision"] == "approve" else "deny"
                doc = work.emit_down(job["jobId"], "approve", {"ref": clean["ref"], "decision": decision, "voided": None})
                if decision == "allow-once":
                    head["approveSeqs"].append(doc["seq"])
                    del head["approveSeqs"][:-HandsLimits.APPROVALS_KEPT]
            pending["decided"] = True
            work.end_pause(job, now)
            if job["state"] == "needs_you":
                job["state"] = "running"   # optimistic; the bridge's resolved confirms it
            _hands_remember(job["clientIds"], clean["clientId"], HandsLimits.CLIENT_IDS)
            work.touch(job)
            return {"ok": True}
        return self._run(ws, operation, also=(clean["jobId"],))

    def steer(self, ws, body):
        clean = validate_steer(body)
        self._prepare(ws)

        def operation(work):
            job = self._job(work, clean["jobId"])
            if clean["clientId"] in job["clientIds"]:
                return _HandsReply({"ok": True, "hardSec": job["limits"]["hardSec"]}, write=False)
            if job["state"] in _HANDS_CLOSED or job["state"] in ("cancelling", "stopping"):
                _hands_fail(409, "job_closed")
            extend = clean["extend"] and not job["limits"]["extended"]
            if extend:   # "keep looking": the extended deadlines, once
                kind = HandsLimits.KINDS[job["kind"]]
                job["limits"] = {"softSec": kind["softSec"], "wrapSec": kind["extendedWrapSec"],
                                 "hardSec": kind["extendedHardSec"], "extended": True}
            work.emit_down(job["jobId"], "steer", {"text": clean["text"], "extend": extend, "limits": dict(job["limits"])})
            _hands_remember(job["clientIds"], clean["clientId"], HandsLimits.CLIENT_IDS)
            work.touch(job)
            return {"ok": True, "hardSec": job["limits"]["hardSec"]}
        return self._run(ws, operation, also=(clean["jobId"],))

    def cancel(self, ws, body):
        _hands_client(body, ("jobId", "clientId"))
        job_id = _hands_match(_HANDS_JOB_ID, body["jobId"])
        self._prepare(ws)

        def operation(work):
            job = self._job(work, job_id)
            state = job["state"]
            if body["clientId"] in job["clientIds"]:
                return _HandsReply({"ok": True, "state": state if state in ("cancelling", "stopping") else "cancelled"},
                                   write=False)
            if state in _HANDS_CLOSED:
                _hands_fail(409, "job_closed")
            if state in ("cancelling", "stopping"):
                return _HandsReply({"ok": True, "state": state}, write=False)
            work.emit_down(job_id, "cancel", {})   # also for a queued job, in case the bridge already took it
            if state == "queued":
                work.emit_up(job, "cancelled", {"by": "aster"})
                work.close(job, "cancelled")
            else:
                job["state"], job["closingAt"] = "cancelling", work.now
            _hands_remember(job["clientIds"], body["clientId"], HandsLimits.CLIENT_IDS)
            work.touch(job)
            return {"ok": True, "state": job["state"]}
        return self._run(ws, operation, also=(job_id,))

    def stop_all(self, ws, body):
        """B6: halts the workspace, stops every open job, and voids every allow-once approval the bridge has not
        acknowledged (rewritten in the same transaction to a deny marked voided)."""
        _hands_client(body, ("clientId", "source"))
        _hands_choice(body["source"], ("voice", "voice_tool", "phone"))
        self._prepare(ws)

        def operation(work):
            head, now = work.head, work.now
            if body["clientId"] in head["clientIds"] or head["halted"]:
                return _HandsReply({"ok": True, "jobs": 0, "halted": head["halted"]}, write=False)
            unacknowledged = [seq for seq in head["approveSeqs"] if seq > head["downAck"]]
            approvals = [work.read_down(seq) for seq in unacknowledged]
            head["halted"], head["haltedAt"] = True, now
            head["noticeDue"] = "halted"   # the bridge's notice halted is taken once (WIRE section 8)
            stopped = 0
            for job_id in list(head["open"]):
                job = work.jobs[job_id]
                stopped += 1
                if job["state"] == "queued":
                    work.emit_up(job, "cancelled", {"by": "stop_all"})
                    work.close(job, "stopped")
                elif job["state"] != "stopping":
                    job["state"], job["closingAt"] = "stopping", now
                    work.touch(job)
            for doc in approvals:
                if doc is not None and doc["type"] == "approve" and doc["body"]["decision"] == "allow-once":
                    doc["body"] = {"ref": doc["body"]["ref"], "decision": "deny", "voided": "stop_all"}
                    work.rewritten.add(doc["seq"])
            head["approveSeqs"] = []
            work.emit_down(None, "stop_all", {})
            _hands_remember(head["clientIds"], body["clientId"], HandsLimits.CLIENT_IDS)
            return {"ok": True, "jobs": stopped, "halted": True}
        return self._run(ws, operation)

    def resume(self, ws, body):
        _hands_client(body, ("clientId",))
        self._prepare(ws)

        def operation(work):
            if work is None:
                return {"ok": True, "halted": False}
            head = work.head
            if body["clientId"] in head["clientIds"] or not head["halted"]:
                return _HandsReply({"ok": True, "halted": head["halted"]}, write=False)
            head["halted"], head["haltedAt"] = False, None
            head["noticeDue"] = "resumed"   # and its notice resumed once
            work.emit_down(None, "resume", {})
            _hands_remember(head["clientIds"], body["clientId"], HandsLimits.CLIENT_IDS)
            return {"ok": True, "halted": False}
        return self._run(ws, operation, create_head=False)

    def pair_claim(self, ws, body):
        _hands_exact(body, ("code",))
        code = _hands_match(_HANDS_CODE, body["code"])
        self._prepare(ws)

        def commit(tx):
            now = self._now()
            doc, head = tx.pairing(code), tx.head(ws)
            if doc is None:
                _hands_fail(404, "pairing_not_found")
            if doc["status"] == "pending" and now >= doc["expiresAt"]:
                _hands_fail(410, "pairing_expired")
            if doc["status"] != "pending" or doc["ws"] not in (None, ws):
                _hands_fail(404, "pairing_not_found")
            replaces = head["bridge"]["name"] if head and head.get("bridge") else None
            doc["ws"], doc["replaces"] = ws, replaces
            tx.set_pairing(code, doc)
            return {"name": doc["name"], "runtime": doc["runtime"], "version": doc["version"], "words": doc["words"],
                    "replaces": replaces, "expiresIn": max(0, math.ceil((doc["expiresAt"] - now) / 1000))}
        return self._transact(commit)

    def pair_approve(self, ws, body):
        """Approve makes the bridge record and replaces the workspace's previous bridge (one active bridge in
        phase 1): the old token is revoked and its open jobs fail machine_replaced. Decline ends the pairing."""
        _hands_exact(body, ("code", "approve"))
        code, approve = _hands_match(_HANDS_CODE, body["code"]), _hands_flag(body["approve"])
        self._prepare(ws)

        def commit(tx):
            now = self._now()
            doc, head = tx.pairing(code), tx.head(ws)
            if doc is None:
                _hands_fail(404, "pairing_not_found")
            if doc["status"] == "pending" and now >= doc["expiresAt"]:
                _hands_fail(410, "pairing_expired")
            if doc["ws"] != ws:
                _hands_fail(404, "pairing_not_found")   # never claimed here (or not claimed at all)
            if doc["status"] != "pending":
                if doc["status"] == "approved" and approve:
                    return {"bridge": {"bridgeId": doc["bridgeId"], "name": doc["name"]}, "declined": False}
                if doc["status"] == "declined" and not approve:
                    return {"bridge": None, "declined": True}
                _hands_fail(404, "pairing_not_found")
            if not approve:
                doc["status"] = "declined"
                tx.set_pairing(code, doc)
                return {"bridge": None, "declined": True}
            head = head or self._new_head(now)
            old = head["bridge"]
            old_record = tx.bridge(old["tokenHash"]) if old else None
            work = _HandsWork(self, tx, ws, now, head)
            for job_id in list(head["open"]):
                work.fail(work.jobs[job_id], "machine_replaced", "Your machine was replaced, so this job stopped.")
            bridge_id = self._new_bridge_id()
            # fromSeq: the down cursor at this approve. The new bridge's inbox serves only events above it, so the
            # replaced machine's retained down events never reach it, and a job created from now on does (WIRE
            # section 5).
            head["bridge"] = {"bridgeId": bridge_id, "tokenHash": doc["tokenHash"], "name": doc["name"],
                              "runtime": doc["runtime"], "version": doc["version"], "runtimeVersion": None,
                              "gateway": "unknown", "running": 0, "queued": 0, "admin": None, "update": None,
                              "updateAt": None, "warnings": [], "lastSeen": None, "lastHeard": now, "pairedAt": now,
                              "fromSeq": head["downSeq"]}
            doc["status"], doc["bridgeId"], doc["fromSeq"] = "approved", bridge_id, head["downSeq"]
            work.flush()
            if old_record is not None and old["tokenHash"] != doc["tokenHash"]:
                old_record["revokedAt"] = now
                tx.set_bridge(old["tokenHash"], old_record)
            tx.set_bridge(doc["tokenHash"], {"ws": ws, "bridgeId": bridge_id, "name": doc["name"],
                                             "runtime": doc["runtime"], "pairedAt": now, "revokedAt": None})
            tx.set_pairing(code, doc)
            return {"bridge": {"bridgeId": bridge_id, "name": doc["name"]}, "declined": False}
        return self._transact(commit)

    def bridges(self, ws):
        head = self._prepare(ws)
        now = self._now()
        bridge = (head or {}).get("bridge")
        if not bridge:
            return {"bridges": []}
        return {"bridges": [{"bridgeId": bridge["bridgeId"], "name": bridge["name"], "runtime": bridge["runtime"],
                             "pairedAt": rfc3339_ms(bridge["pairedAt"]), "lastSeen": _hands_iso(bridge["lastSeen"]),
                             "state": "online" if self._online(bridge, now) else "offline"}]}

    def revoke_bridge(self, ws, body):
        """The phone removes its machine: the token stops working at once and its open jobs fail machine_removed.
        Revoking a machine that is not (or no longer) the workspace's answers ok too."""
        _hands_exact(body, ("bridgeId",))
        bridge_id = _hands_match(_HANDS_BRIDGE_ID, body["bridgeId"])
        self._prepare(ws)

        def commit(tx):
            now = self._now()
            head = tx.head(ws)
            bridge = head.get("bridge") if head else None
            if bridge is None or bridge["bridgeId"] != bridge_id:
                return {"ok": True}
            record = tx.bridge(bridge["tokenHash"])
            work = _HandsWork(self, tx, ws, now, head)
            for job_id in list(head["open"]):
                work.fail(work.jobs[job_id], "machine_removed", "Your machine was removed, so this job stopped.")
            head["bridge"] = None
            work.flush()
            if record is not None:
                record["revokedAt"] = now
                tx.set_bridge(bridge["tokenHash"], record)
            return {"ok": True}
        return self._transact(commit)

    # -- bridge side ----------------------------------------------------------------------------------------------

    def pair_start(self, body):
        """The bridge sends only its token's hash; the server keeps that, a 6-digit code and the four words."""
        clean = validate_pair_start(body)
        self._sweep_pairings()

        def commit(tx):
            now = self._now()
            for _ in range(1 + HandsLimits.CODE_RETRIES):
                code = self._draw_code()
                existing = tx.pairing(code)
                if existing is None or now >= existing["expiresAt"]:
                    break
            else:
                _hands_fail(429, "pair_rate_limited")
            words = words_for(clean["tokenHash"])
            tx.set_pairing(code, {"code": code, "words": words, "tokenHash": clean["tokenHash"], "name": clean["name"],
                                  "runtime": clean["runtime"], "version": clean["version"], "createdAt": now,
                                  "expiresAt": now + HandsLimits.PAIRING_EXPIRES * 1000, "status": "pending",
                                  "ws": None, "bridgeId": None, "replaces": None, "fromSeq": None})
            return {"code": code, "words": words, "expiresIn": HandsLimits.PAIRING_EXPIRES}
        return self._transact(commit)

    def pair_poll(self, token, body):
        if not isinstance(token, str) or not _HANDS_TOKEN.fullmatch(token):
            _hands_fail(401, "bridge_unknown")
        _hands_exact(body, ("code",))
        code, token_hash = _hands_match(_HANDS_CODE, body["code"]), _hash(token)

        def commit(tx):
            now = self._now()
            doc = tx.pairing(code)
            if doc is None:
                _hands_fail(404, "pairing_not_found")
            if not hmac.compare_digest(doc["tokenHash"], token_hash):
                _hands_fail(401, "bridge_unknown")
            if doc["status"] == "approved":
                tx.delete_pairing(code)
                return {"status": "approved", "bridgeId": doc["bridgeId"], "fromSeq": doc["fromSeq"]}
            if doc["status"] == "declined":
                return {"status": "declined", "bridgeId": None, "fromSeq": None}
            return {"status": "expired" if now >= doc["expiresAt"] else "pending", "bridgeId": None, "fromSeq": None}
        return self._transact(commit)

    def bridge_for_token(self, token):
        """X-Aster-Bridge -> {"ws", "bridgeId", "tokenHash"} (server-internal; never sent to a client)."""
        if not isinstance(token, str) or not _HANDS_TOKEN.fullmatch(token):
            _hands_fail(401, "bridge_unknown")
        return self.bridge_for_token_hash(_hash(token))

    def bridge_for_token_hash(self, token_hash):
        record = self.backend.bridge(token_hash)
        if record is None:
            _hands_fail(401, "bridge_unknown")
        if record.get("revokedAt") is not None:
            _hands_fail(401, "bridge_revoked")
        return {"ws": record["ws"], "bridgeId": record["bridgeId"], "tokenHash": token_hash}

    def _down_page(self, bridge, after, acknowledge):
        """(one inbox page, the downSeq it was read at). Every page checks that this bridge is still the workspace's
        machine, also the later pages of a poll that was already waiting when the phone approved a replacement or
        revoked it, so a replaced or revoked bridge never reads the next machine's events (WIRE section 5). The page is
        read after the head that check used, so a page that holds events is checked again against a fresh head read
        before it is returned: a replacement (or a revoke) and a create that another instance commits between the two
        reads are refused too. A replaced bridge never comes back (every approve makes a new bridgeId), so a bridge
        still in place at the second read was in place when every event on its page was written.
        The page holds only events above the bridge's fromSeq (the downSeq when the phone approved it; an after below
        it counts as fromSeq) and at or below the downSeq of the head it was checked against, whose halted the reply
        carries. So a new machine never replays the replaced one's down events, a stop_all or resume written after
        the head read comes on the next poll (halted is never older than the page), and every event served was
        written while the checked bridge was in place: the re-check above stays as a second line of defence."""
        ws = bridge["ws"]
        head = self._prepare(ws)
        if acknowledge:
            head = self._acknowledge(bridge, after)
        self._check_bridge(head, bridge)
        top, start = head["downSeq"], max(after, head["bridge"]["fromSeq"])   # nothing from before its pairing
        if start > top:   # no resync for the bridge: it goes on from downSeq (a long-poll answers this page at once)
            return {"events": [], "next": top, "halted": head["halted"], "retryAfterMs": None}, top
        # Only events at or below the head that halted comes from: a stop_all or resume written after that read comes
        # on the next poll, so the halted the bridge reconciles to is never older than the page.
        docs = self.backend.down_page(ws, start, HandsLimits.PAGE) if top > start else []
        docs = [doc for doc in docs if doc["seq"] <= top]
        if docs:
            self._check_bridge(self.backend.head(ws), bridge)
        events = [self._down_view(doc) for doc in docs]
        return ({"events": events, "next": events[-1]["seq"] if events else start, "halted": head["halted"],
                 "retryAfterMs": None}, top)

    def _acknowledge(self, bridge, after):
        """The `after` of the bridge's inbox poll is what it has applied (downAck): stop everything voids only
        approvals above it. An after below the bridge's fromSeq counts as fromSeq, as it does for the page."""
        ws = bridge["ws"]

        def commit(tx):
            head = tx.head(ws)
            self._check_bridge(head, bridge)
            ack = min(max(after, head["bridge"]["fromSeq"]), head["downSeq"])
            if ack != head["downAck"] or any(seq <= ack for seq in head["approveSeqs"]):
                head["downAck"] = ack
                head["approveSeqs"] = [seq for seq in head["approveSeqs"] if seq > ack]
                tx.set_head(ws, head)
            return head
        return self.backend.transact(commit)

    def down_events(self, bridge, after):
        return self._down_page(bridge, after, acknowledge=True)[0]

    def wait_down(self, bridge, after, wait, caller=None, peer_gone=None, info=None):
        """GET inbox: one page now, or hold up to `wait` seconds (at most 25) until a down event comes. An after above
        downSeq is never held: its empty page, whose next is the downSeq read, comes back at once (WIRE section 5)."""
        return self._long_poll("down", bridge, after, min(wait, HandsLimits.BRIDGE_WAIT_MAX), caller, peer_gone, info)

    def post_up(self, bridge, body):
        """POST events: every event is stored, counted as a duplicate or dropped by a rule; a 200 means the
        bridge never sends them again. Applied 10 events per transaction to stay within 25 writes."""
        events = validate_up_batch(body)
        ws = bridge["ws"]
        self._prepare(ws)
        step = HandsLimits.EVENTS_PER_TRANSACTION
        reply = {"accepted": 0, "duplicates": 0, "closed": [], "upSeq": 0}
        for start in range(0, max(len(events), 1), step):
            chunk = events[start:start + step]
            accepted, duplicates, closed, up_seq = self._run(ws, lambda work, chunk=chunk: self._post_chunk(work, bridge, chunk),
                                                             also=[event["jobId"] for event in chunk], create_head=False)
            reply["accepted"] += accepted
            reply["duplicates"] += duplicates
            reply["closed"].extend(job_id for job_id in closed if job_id not in reply["closed"])
            reply["upSeq"] = up_seq
        return reply

    def _post_chunk(self, work, bridge, chunk):
        self._check_bridge(work.head if work else None, bridge)
        work.revive()
        accepted = duplicates = 0
        closed = []
        for event in chunk:
            outcome = self._apply_up(work, event)
            if outcome == "stored":
                accepted += 1
            elif outcome in ("duplicate", "duplicate_closed"):
                duplicates += 1
            if outcome in ("closed", "duplicate_closed") and event["jobId"] not in closed:
                closed.append(event["jobId"])
        return accepted, duplicates, closed, work.head["upSeq"]

    def _apply_up(self, work, event):
        kind, body, job_id, head = event["type"], event["body"], event["jobId"], work.head
        bridge_at = _hands_ms(event["bridgeAt"])
        if job_id is None:   # a workspace notice (halted, resumed)
            if event["id"] in head["seenIds"]:
                return "duplicate"
            # WIRE section 8: the bridge's acknowledgement of a stop everything or a resume, one per change. Any other
            # (nothing to acknowledge, a repeat, the other code) is dropped, so a bridge that loops on them stores one.
            if body["code"] != head["noticeDue"]:
                return "dropped"
            head["noticeDue"] = None
            _hands_remember(head["seenIds"], event["id"], HandsLimits.SEEN_IDS)
            work.emit_up(None, kind, body, bridge_at)
            return "stored"
        job = work.jobs.get(job_id)
        if job is None:
            return "closed"
        if event["id"] in job["seenIds"]:
            return "duplicate_closed" if job["state"] in _HANDS_CLOSED else "duplicate"
        if job["state"] in _HANDS_CLOSED:
            return "closed"
        if not self._accepts(job, kind, body) or self._over_cap(job, kind, body):
            return "dropped"
        if kind == "log" and (job["logCount"] >= HandsLimits.LOG_PER_JOB or not body["text"]):
            return "dropped"
        _hands_remember(job["seenIds"], event["id"], HandsLimits.SEEN_IDS)
        work.emit_up(job, kind, body, bridge_at)
        self._effect(work, job, kind, body)
        return "stored"

    @staticmethod
    def _accepts(job, kind, body):
        state, pending = job["state"], job["pending"]
        if state in ("cancelling", "stopping") and kind not in ("resolved", "log", "result", "failed", "cancelled"):
            return False
        if kind == "started":
            return state == "queued"
        if kind in ("question", "confirm"):
            return state == "running" and pending is None   # one open item per job
        if kind == "resolved":
            return pending is not None and pending["ref"] == body["ref"]
        return True

    @staticmethod
    def _over_cap(job, kind, body):
        """WIRE section 8: past 600 up events a job takes only its one-way moves, each of which can come at most once
        more: started (out of queued), a resolved that closes the open item, and the result, failed or cancelled that
        closes the job. Everything else is dropped, a rejected resolved too (it opens the item again), so even a bridge
        that loops never takes a job past 602."""
        if job["upCount"] < HandsLimits.UP_PER_JOB:
            return False
        if kind == "resolved":
            return body["outcome"] == "rejected"
        return kind not in ("started", "result", "failed", "cancelled")

    @staticmethod
    def _effect(work, job, kind, body):
        now = work.now
        if kind == "started":
            job["state"], job["startedAt"] = "running", now
            work.forget_heard(job)
        elif kind == "progress":
            job["lastStep"], job["found"] = body["step"], list(body["found"])
        elif kind in ("question", "confirm"):
            job["pending"] = {**deepcopy(body), "kind": kind, "decided": False}
            job["state"] = "needs_you"
            if job["needsYouSince"] is None:
                job["needsYouSince"] = now   # B11: every clock stops while he is asked
        elif kind == "resolved":
            if body["outcome"] == "rejected":   # S24: the machine refused the answer; the item opens again
                job["pending"]["decided"] = False
                if job["state"] == "running":
                    job["state"] = "needs_you"
                if job["needsYouSince"] is None:
                    job["needsYouSince"] = now
            else:
                work.remember_ref(job, job["pending"]["ref"])
                job["pending"] = None
                work.end_pause(job, now)
                if job["state"] == "needs_you":
                    job["state"] = "running"
        elif kind == "result":
            job["result"] = deepcopy(body)
            work.close(job, "done")
        elif kind == "failed":
            job["error"] = {"code": body["code"], "text": body["text"]}
            work.close(job, "failed")
        elif kind == "cancelled":
            work.close(job, "stopped" if body["by"] == "stop_all" else "cancelled")
        elif kind == "log":
            job["logCount"] += 1
        work.touch(job)

    def heartbeat(self, bridge, body):
        clean = validate_heartbeat(body)
        ws = bridge["ws"]
        self._prepare(ws)

        def operation(work):
            self._check_bridge(work.head if work else None, bridge)
            work.head["bridge"].update(clean, lastSeen=work.now)
            work.revive()
            return {"ok": True, "halted": work.head["halted"], "serverTime": rfc3339_ms(work.now)}
        return self._run(ws, operation, create_head=False)

    # -- long-polls -----------------------------------------------------------------------------------------------

    def _enter(self, caller):
        if caller is None:
            return None
        with self._changed:
            self._serial += 1
            self._live[caller] = self._serial
            self._version += 1
            self._changed.notify_all()   # a newer poll from the same caller ends the older one
            return self._serial

    def _leave(self, caller, token):
        if caller is not None:
            with self._changed:
                if self._live.get(caller) == token:
                    del self._live[caller]

    def _superseded(self, caller, token):
        with self._changed:
            return caller is not None and self._live.get(caller) != token

    def _poll_page(self, side, target, after, first):
        """(one page, the head's seq it was read at); the bridge's first page also acknowledges its cursor."""
        if side == "up":
            head = self._prepare(target)
            return self._up_page(target, after, head), (head or {}).get("upSeq", 0)
        return self._down_page(target, after, acknowledge=first)

    def _head_seq(self, side, target):
        """The long-poll's re-read: the head document only (plus any time rule that is due). A bridge's re-read also
        checks that it is still the workspace's machine, so a replacement or a revoke ends its wait at once."""
        if side == "up":
            return (self._prepare(target) or {}).get("upSeq", 0)
        head = self._prepare(target["ws"])
        self._check_bridge(head, target)
        return head["downSeq"]

    def _long_poll(self, side, target, after, wait, caller, peer_gone, info):
        info = {} if info is None else info
        started = self._monotonic()
        token = self._enter(caller)
        try:
            page, seq = self._poll_page(side, target, after, first=True)
            # An after above the head's seq comes back at once, never held: the phone's resync, and the bridge's empty
            # page whose next is the downSeq read. Held, that poll's later pages would read from its after and skip an
            # event written during the hold at a seq that after covers (WIRE section 5).
            if page["events"] or page.get("resync") or after > seq or wait <= 0:
                info.update(woke="now", waitedMs=0, n=len(page["events"]))
                return page
            if not self._slots.acquire(blocking=False):
                page["retryAfterMs"] = HandsLimits.BUSY_RETRY_MS
                info.update(woke="busy", waitedMs=0, n=0)
                return page
            try:
                reread = HandsLimits.DEVICE_REREAD if side == "up" else HandsLimits.BRIDGE_REREAD
                deadline, woke = started + wait, "timeout"
                with self._changed:
                    seen = self._version
                while True:
                    if self._superseded(caller, token):
                        woke = "replaced"
                        break
                    if peer_gone is not None and peer_gone():
                        woke = "gone"   # an abandoned poll frees its slot
                        break
                    remaining = deadline - self._monotonic()
                    if remaining <= 0:
                        break
                    with self._changed:
                        if self._version == seen:
                            self._wait(self._changed, min(reread, remaining))
                        notified, seen = self._version != seen, self._version
                    if self._superseded(caller, token):
                        woke = "replaced"
                        break
                    if self._head_seq(side, target) != seq:
                        page, seq = self._poll_page(side, target, after, first=False)
                        if page["events"] or page.get("resync"):
                            woke = "local" if notified else "reread"
                            break
                if woke in ("replaced", "gone"):
                    page = dict(page, events=[], next=after)
                info.update(woke=woke, waitedMs=int(round((self._monotonic() - started) * 1000)), n=len(page["events"]))
                return page
            finally:
                self._slots.release()
        finally:
            self._leave(caller, token)

    # -- retention ------------------------------------------------------------------------------------------------

    def sweep(self, ws):
        """Closed jobs and their events go 24 h after closedAt, workspace events after 24 h, in batches of up to
        200. The head is marked first (upPurged, downPurged), so a poll racing the deletes resyncs."""
        now = self._now()
        cutoff = now - HandsLimits.CLOSED_JOB_TTL * 1000
        jobs = self.backend.jobs(ws)
        old = sorted(job["jobId"] for job in jobs if job["closedAt"] is not None and job["closedAt"] <= cutoff)
        live = {job["jobId"] for job in jobs} - set(old)
        batch = HandsLimits.SWEEP_BATCH
        doomed = {name: [doc["seq"] for doc in self.backend.events_before(ws, name, cutoff + 1, batch)
                         if doc["jobId"] is None or doc["jobId"] not in live] for name in ("up", "down")}

        def commit(tx):
            head = tx.head(ws)
            if head is not None:
                head["sweptAt"] = now
                head["upPurged"] = max([head["upPurged"]] + doomed["up"])
                head["downPurged"] = max([head["downPurged"]] + doomed["down"])
                tx.set_head(ws, head)
        self.backend.transact(commit)
        self.backend.delete(ws, jobs=old[:batch], up=doomed["up"], down=doomed["down"])
        return {"jobs": len(old[:batch]), "events": len(doomed["up"]) + len(doomed["down"])}

    def _sweep_pairings(self):
        """Pairing documents go 10 minutes after they expire."""
        before = self._now() - HandsLimits.PAIRING_AFTER_EXPIRY * 1000 + 1
        codes = self.backend.pairings_before(before, HandsLimits.SWEEP_BATCH)
        if codes:
            self.backend.delete_pairings(codes)


class HandsRoutes:
    """The hands route handlers, each returning (status, json). server.py runs the HTTP checks (host, origin,
    headers, its rate buckets and the device's workspace through _memory_scope) and passes the parsed body,
    the raw query string, a caller key for "one live poll per caller", and peer_gone for abandoned polls.
    bridge_lookup resolves a bridge token (server.py passes its 60 s cache); the store still refuses a replaced
    or revoked bridge on every change and poll, so a cached record never outlives a revoke. A refusal that carries
    a cause (the class name behind a 503 connection_unavailable) leaves it in info["cause"] for the log line."""

    def __init__(self, store, bridge_lookup=None):
        self.store = store
        self.bridge_lookup = bridge_lookup or store.bridge_for_token

    def device(self, method, path, ws, body=None, query=None, caller=None, peer_gone=None, info=None):
        try:
            return self._device(method, path, ws, body, query, caller, peer_gone, info)
        except HandsError as error:
            return self._refused(error, info)

    def bridge(self, method, path, token, body=None, query=None, caller=None, peer_gone=None, info=None):
        try:
            return self._bridge(method, path, token, body, query, caller, peer_gone, info)
        except HandsError as error:
            return self._refused(error, info)

    @staticmethod
    def _refused(error, info):
        if error.cause is not None and isinstance(info, dict):
            info["cause"] = error.cause
        return error.status, error.envelope()

    def _device(self, method, path, ws, body, query, caller, peer_gone, info):
        store = self.store
        if method == "GET" and path in HANDS_DEVICE_GETS:
            if path == "/api/device/hands/events":
                fields = _hands_query(query, {"after": (0, None), "wait": (0, HandsLimits.DEVICE_WAIT_MAX)}, ("after",))
                return 200, store.wait_up(ws, fields["after"], fields.get("wait", 0), caller, peer_gone, info)
            if path == "/api/device/hands/jobs":
                fields = _hands_query(query, {"open": ("0", "1")})
                return 200, store.list_jobs(ws, open_only=fields.get("open", "1") == "1")
            _hands_query(query, {})
            return 200, store.status(ws) if path == "/api/device/hands/status" else store.bridges(ws)
        if method == "POST" and path in HANDS_DEVICE_POSTS:
            body = _hands_object(body)
            if path == "/api/device/hands/jobs":
                return store.create_job(ws, body)
            handler = {"/api/device/hands/decide": store.decide, "/api/device/hands/steer": store.steer,
                       "/api/device/hands/cancel": store.cancel, "/api/device/hands/stop_all": store.stop_all,
                       "/api/device/hands/resume": store.resume, "/api/device/hands/pair/claim": store.pair_claim,
                       "/api/device/hands/pair/approve": store.pair_approve,
                       "/api/device/hands/bridges/revoke": store.revoke_bridge}[path]
            return 200, handler(ws, body)
        _hands_fail(404, "not_found")

    def _bridge(self, method, path, token, body, query, caller, peer_gone, info):
        store = self.store
        if method == "POST" and path == "/api/bridge/pair/start":
            return 200, store.pair_start(_hands_object(body))
        if method == "POST" and path == "/api/bridge/pair/poll":
            return 200, store.pair_poll(token, _hands_object(body))
        if method == "GET" and path == "/api/bridge/inbox":
            identity = self.bridge_lookup(token)
            fields = _hands_query(query, {"after": (0, None), "wait": (0, HandsLimits.BRIDGE_WAIT_MAX)}, ("after",))
            return 200, store.wait_down(identity, fields["after"], fields.get("wait", 0), caller, peer_gone, info)
        if method == "POST" and path in ("/api/bridge/events", "/api/bridge/heartbeat"):
            identity = self.bridge_lookup(token)
            if path == "/api/bridge/events":
                return 200, store.post_up(identity, _hands_object(body))
            return 200, store.heartbeat(identity, _hands_object(body))
        _hands_fail(404, "not_found")


def make_hands_store(relay, environ, slots=None):
    """The lane's store, or None when ASTER_HANDS_LANE is not exactly "on". A hosted relay brings its own
    backend (FirestorePairingRelay.make_hands_backend, so pairing.py never imports cloud_pairing); local mode
    keeps the documents in memory. slots: the server's own wait slots for the long-polls (else the store's)."""
    if not hands_lane_enabled(environ):
        return None
    factory = getattr(relay, "make_hands_backend", None)
    backend = factory() if callable(factory) else LocalHandsBackend()
    return HandsStore(backend, clock=getattr(relay, "clock", None) or getattr(relay, "_clock", None), slots=slots)


class PairingRelay(MemoryRoutes):
    PAIR_TTL = 60
    RECEIPT_TTL = 60
    LIVE_TTL = 15
    COMMAND_TTL = 15
    HISTORY_TTL = 300
    OWNER_TTL = 86400
    # Persistent pairing (BIG_ROUND_PLAN D5): a device stays paired until it is revoked, or until it has
    # not reached the workspace for 30 days (rolling: every device-authenticated call extends it).
    DEVICE_IDLE_TTL = 30 * 86400
    DEVICE_TTL = DEVICE_IDLE_TTL  # older name, kept for callers and tests
    # lastSeen/expires are refreshed at most once per device per 5 minutes, so the hosted relay
    # writes its Firestore document no more often for an active device than it did before.
    LAST_SEEN_INTERVAL = 300
    DEVICE_NAME_CHARS = 40
    MAX_PENDING = 20
    MAX_RECEIPTS = 80
    MAX_OWNERS = 64
    MAX_DEVICES = 5
    MAX_HISTORY = 128
    SAVED_LIMIT = 5
    SAVE_RECEIPTS = 32
    # Memory v2 step S0 (MEMORY_SPEC section 10.4): the latest deleted note is kept for its undo only
    # (60 s, longer than the phone's 30 s maximum Undo), and save receipts are keyed HMACs kept 10 minutes.
    DELETED_NOTE_TTL = 60
    SAVE_RECEIPT_TTL = 600
    COMMANDS = frozenset(("up", "down", "select", "back", "quiet", "resume", "details", "undo"))

    def __init__(self, clock=None, owner_touch_interval=0, heartbeat_interval=0):
        self._clock = clock or time.time
        self._owner_touch_interval = owner_touch_interval
        self._heartbeat_interval = heartbeat_interval
        self._lock = threading.RLock()
        self._changed = threading.Condition(self._lock)
        self._owners = {}
        self._pending = {}
        self._receipts = {}
        self._issuance_key = secrets.token_bytes(32)
        self._codes = {}
        self._devices = {}
        self._claims = deque()
        # Local (memory-only) backup and saved-answer shelf. The hosted adapter brings its own store.
        self.memory_store = LocalMemoryStore(clock=self._clock)

    def snapshot(self):
        """Private durable representation; never return it from an HTTP route.

        Owner/device capabilities remain hashes. The issuance key is server
        secret material needed to recover a completed approval after restart.
        Commands are represented by identifier so restored history and the
        pending-command pointer retain the same object identity.
        """
        with self._lock:
            owners = deepcopy(self._owners)
            for owner in owners.values():
                owner["claims"] = list(owner["claims"])
                owner["command"] = owner["command"]["commandId"] if owner["command"] else None
                for note in owner.get("saved", {}).values():
                    _pack_note(note)
                if owner.get("deletedNote"):
                    _pack_note(owner["deletedNote"]["record"])
            devices = deepcopy(self._devices)
            for device in devices.values():
                device["commands"] = list(device["commands"])
            return {"schema": 1, "owners": owners, "pending": deepcopy(self._pending),
                    "receipts": deepcopy(self._receipts), "codes": deepcopy(self._codes),
                    "devices": devices, "claims": list(self._claims),
                    "issuanceKey": base64.b64encode(self._issuance_key).decode("ascii")}

    @classmethod
    def restore(cls, snapshot, clock=None, owner_touch_interval=0, heartbeat_interval=0):
        """Restore only an application-owned snapshot, with no unsafe pickle."""
        if not isinstance(snapshot, dict) or snapshot.get("schema") != 1:
            raise ValueError("Unsupported pairing snapshot")
        relay = cls(clock=clock, owner_touch_interval=owner_touch_interval, heartbeat_interval=heartbeat_interval)
        relay._owners = deepcopy(snapshot["owners"])
        relay._pending = deepcopy(snapshot["pending"])
        relay._receipts = deepcopy(snapshot["receipts"])
        relay._codes = deepcopy(snapshot["codes"])
        relay._devices = deepcopy(snapshot["devices"])
        relay._claims = deque(snapshot["claims"])
        relay._issuance_key = base64.b64decode(snapshot["issuanceKey"], validate=True)
        if len(relay._issuance_key) != 32:
            raise ValueError("Invalid pairing issuance key")
        for owner in relay._owners.values():
            owner.setdefault("saved", {})
            owner.setdefault("saveReceipts", {})
            owner.setdefault("savedVersion", 0)
            owner.setdefault("deletedNote", None)
            owner.setdefault("assistantWorkspace", False)
            owner.setdefault("memoryMoved", False)
            owner.setdefault("migratedAt", None)
            # Per-workspace server secrets, generated once and kept in the private snapshot (never returned
            # by a route). They live on the owner record because an older revision keeps owner fields
            # untouched when it rewrites the snapshot, so a rollback never changes a workspace's wsHash.
            for field in ("receiptKey", "memoryKey"):
                if not owner.get(field):
                    owner[field] = base64.b64encode(secrets.token_bytes(32)).decode("ascii")
            # S0: receipts from before this change were plain SHA-256 content hashes. Drop them; an
            # existing note still answers a retried save by its id.
            owner["saveReceipts"] = {key: value for key, value in owner["saveReceipts"].items()
                                     if isinstance(value, dict)}
            for note in owner["saved"].values():
                _unpack_note(note)
            if owner["deletedNote"]:
                _unpack_note(owner["deletedNote"]["record"])
                # A deleted note from before S0 has no time: it is purged on the next touch.
                owner["deletedNote"].setdefault("at", 0)
            owner["claims"] = deque(owner["claims"])
            command = owner["command"]
            owner["command"] = owner["history"][command] if command else None
        for device in relay._devices.values():
            device["commands"] = deque(device["commands"])
            device.setdefault("assistant", False)
            # Snapshots from before persistent pairing: keep their stored expiry (24 h after approval);
            # the first call after restore refreshes lastSeen and moves the device to the rolling expiry.
            device.setdefault("lastSeen", device.get("pairedAt", 0))
            device.setdefault("name", None)
        return relay

    def _now(self):
        value = self._clock()
        if not isinstance(value, (int, float)) or not math.isfinite(value):
            raise RuntimeError("The pairing clock is unavailable.")
        return value

    def _prune(self, now):
        for key, receipt in list(self._receipts.items()):
            if now >= receipt["expires"]:
                self._receipts.pop(key, None)
        for key, pending in list(self._pending.items()):
            if now >= pending["expires"]:
                self._pending.pop(key, None)
                if self._codes.get(pending["code"]) == key:
                    self._codes.pop(pending["code"], None)
        for key, device in list(self._devices.items()):
            if now >= device["expires"]:
                self._devices.pop(key, None)
                owner = self._owners.get(device["owner"])
                command = owner["command"] if owner else None
                if command and command["deviceId"] == device["id"]:
                    command["status"] = "stale"
                    owner["command"] = None
                    owner["version"] += 1
                self._changed.notify_all()
        for key, owner in list(self._owners.items()):
            valid_device = any(item["owner"] == key and now < item["expires"] for item in self._devices.values())
            if (now - owner["touched"] >= self.OWNER_TTL and not valid_device and not owner.get("saved")
                    and not owner.get("memoryMoved")):
                self._revoke(key, owner)
                self._owners.pop(key, None)
                continue
            self._prune_saved(owner, now)
            pending = owner["command"]
            if pending and now - pending["created"] >= self.COMMAND_TTL:
                pending["status"] = "expired"
                owner["command"] = None
                # A delivered side effect may have completed with a lost ack.
                # Retire its version as well as its identifier: no later replay.
                owner["version"] += 1
                self._changed.notify_all()
            for command_id, item in list(owner["history"].items()):
                if now - item["created"] >= self.HISTORY_TTL:
                    owner["history"].pop(command_id, None)
            while len(owner["history"]) > self.MAX_HISTORY:
                owner["history"].pop(next(iter(owner["history"])))
        while self._claims and now - self._claims[0] >= 60:
            self._claims.popleft()

    def _prune_saved(self, owner, now):
        """S0: drop the undo copy of a deleted note after 60 s and save receipts after 10 minutes."""
        deleted = owner.get("deletedNote")
        if deleted and now - deleted.get("at", 0) >= self.DELETED_NOTE_TTL:
            owner["deletedNote"] = None
        receipts = owner.get("saveReceipts")
        if receipts:
            for key, receipt in list(receipts.items()):
                if not isinstance(receipt, dict) or now - receipt.get("at", 0) >= self.SAVE_RECEIPT_TTL:
                    receipts.pop(key, None)

    def _owner(self, owner_key, now):
        key = _capability(owner_key, "workspace")
        owner = self._owners.get(key)
        if owner is None:
            _fail(401, "workspace_unavailable", "Open the web companion to connect this workspace.")
        if self._owner_touch_interval <= 0 or now - owner["touched"] >= self._owner_touch_interval:
            owner["touched"] = now
        return key, owner

    def _device(self, device_token, now):
        key = _capability(device_token, "device")
        device = self._devices.get(key)
        if device is None or now >= device["expires"]:
            _fail(401, "device_disconnected", "This device is disconnected. Pair again on the companion.")
        owner = self._owners.get(device["owner"])
        if owner is None:
            _fail(401, "device_disconnected", "This device is disconnected. Pair again on the companion.")
        # Rolling inactivity expiry, throttled: at most one change per device per LAST_SEEN_INTERVAL.
        if now - device.get("lastSeen", 0) >= self.LAST_SEEN_INTERVAL:
            device["lastSeen"] = now
            device["expires"] = now + self.DEVICE_IDLE_TTL
        return device, owner

    @classmethod
    def _device_name(cls, value):
        """None clears the name. Otherwise plain text, whitespace collapsed, 1-40 characters."""
        if value is None:
            return None
        if not isinstance(value, str) or len(value) > 200:
            _fail(400, "invalid_device_name", "Use a name of up to 40 characters.")
        if any(unicodedata.category(char) in {"Cc", "Cf", "Cs", "Zl", "Zp"} for char in value):
            _fail(400, "invalid_device_name", "Use a name without control characters.")
        name = " ".join(value.split())
        if len(name) > cls.DEVICE_NAME_CHARS:
            _fail(400, "invalid_device_name", "Use a name of up to 40 characters.")
        return name or None

    @staticmethod
    def _device_id(value):
        if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9_-]{8,64}", value):
            _fail(400, "invalid_device_id", "A valid device identifier is required.")
        return value

    @staticmethod
    def _device_view(item):
        view = {"id": item["id"], "pairedAt": item["pairedAt"],
                "lastSeen": item.get("lastSeen", item["pairedAt"]), "expiresAt": item["expires"]}
        if item.get("name"):
            view["name"] = item["name"]
        return view

    def _connected(self, owner, now):
        return owner["display"] is not None and now - owner["published"] < self.LIVE_TTL

    def _connection(self, key, owner, now):
        if owner["display"] is None or not any(item["owner"] == key for item in self._devices.values()):
            return "waiting"
        return "connected" if self._connected(owner, now) else "offline"

    def _response(self, item, owner):
        response = {"commandId": item["commandId"], "status": item["status"],
                    "version": item.get("version", owner["version"])}
        if "result" in item:
            response["result"] = item["result"]
        return response

    def attach(self, owner_key):
        key = _capability(owner_key, "workspace")
        with self._lock:
            now = self._now()
            self._prune(now)
            owner = self._owners.get(key)
            if owner is None:
                if len(self._owners) >= self.MAX_OWNERS:
                    _fail(429, "pairing_busy", "Pairing is busy. Try again later.")
                owner = {"sessionId": secrets.token_urlsafe(18), "version": 0,
                         "display": None, "published": 0, "touched": now,
                         "command": None, "history": {}, "claims": deque(), "saved": {}, "saveReceipts": {},
                         "savedVersion": 0, "deletedNote": None, "assistantWorkspace": False,
                         "receiptKey": base64.b64encode(secrets.token_bytes(32)).decode("ascii"),
                         "memoryKey": base64.b64encode(secrets.token_bytes(32)).decode("ascii"),
                         "memoryMoved": False, "migratedAt": None}
                self._owners[key] = owner
            owner["touched"] = now
            devices = [self._device_view(item) for item in self._devices.values() if item["owner"] == key]
            return {"sessionId": owner["sessionId"], "version": owner["version"],
                    "connection": self._connection(key, owner, now), "devices": devices}

    def start(self):
        with self._lock:
            now = self._now()
            self._prune(now)
            if len(self._pending) >= self.MAX_PENDING:
                _fail(429, "pairing_busy", "There are too many pending codes. Try again shortly.")
            code = f"{secrets.randbelow(1000000):06d}"
            while code in self._codes:
                code = f"{secrets.randbelow(1000000):06d}"
            secret = secrets.token_urlsafe(32)
            key = _hash(secret)
            self._pending[key] = {"code": code, "expires": now + self.PAIR_TTL, "owner": None}
            self._codes[code] = key
            return {"code": code, "pairSecret": secret, "expiresIn": self.PAIR_TTL}

    def claim(self, owner_key, code, assistant=False):
        if type(assistant) is not bool:
            _fail(400, "invalid_assistant_grant", "Choose whether to enable the glasses assistant.")
        if not isinstance(code, str) or not re.fullmatch(r"[0-9]{6}", code):
            _fail(400, "invalid_code", "Enter the six-digit code shown on the display.")
        with self._lock:
            now = self._now()
            self._prune(now)
            key, owner = self._owner(owner_key, now)
            attempts = owner["claims"]
            while attempts and now - attempts[0] >= 60:
                attempts.popleft()
            if len(self._claims) >= 60 or len(attempts) >= 10:
                _fail(429, "too_many_attempts", "Too many pairing attempts. Wait a minute and try again.")
            self._claims.append(now)
            attempts.append(now)
            pending_key = self._codes.get(code)
            pending = self._pending.get(pending_key)
            if pending is None or pending["owner"] is not None:
                _fail(404, "code_unavailable", "This code has expired or was already used. Get a new code.")
            paired = sum(item["owner"] == key for item in self._devices.values())
            claimed = sum(item["owner"] == key for item in self._pending.values())
            if paired + claimed >= self.MAX_DEVICES:
                _fail(429, "device_limit", "Disconnect a device before pairing another one.")
            pending["owner"] = key
            pending["assistant"] = assistant
            return {"status": "claimed", "expiresIn": max(0, math.ceil(pending["expires"] - now))}

    def poll(self, pair_secret):
        key = _capability(pair_secret, "pairing")
        with self._lock:
            now = self._now()
            self._prune(now)
            receipt = self._receipts.get(key)
            if receipt is not None:
                return self._receipt_response(pair_secret, receipt)
            pending = self._pending.get(key)
            if pending is None:
                _fail(410, "pairing_expired", "This pairing attempt is finished or expired. Get a new code.")
            if pending["owner"] is None:
                return {"status": "waiting", "expiresIn": max(0, math.ceil(pending["expires"] - now))}
            return {"status": "awaitingApproval", "assistant": pending.get("assistant", False), "expiresIn": max(0, math.ceil(pending["expires"] - now))}

    def _device_token(self, pair_secret):
        # Recover a completed approval after a lost response without storing a
        # plaintext token or ever issuing another device for the same attempt.
        digest = hmac.new(self._issuance_key, pair_secret.encode("ascii"), hashlib.sha256).digest()
        return base64.urlsafe_b64encode(digest).decode("ascii").rstrip("=")

    def _receipt_response(self, pair_secret, receipt):
        if receipt["status"] == "rejected":
            return {"status": "rejected", "requiresNewCode": True}
        token = self._device_token(pair_secret)
        device = self._devices.get(_hash(token))
        owner = self._owners.get(receipt["owner"])
        if device is None or owner is None or device["id"] != receipt["deviceId"]:
            _fail(410, "pairing_expired", "This connection ended. Get a new code.")
        return {"status": "paired", "deviceToken": token, "deviceId": device["id"],
                "sessionId": owner["sessionId"], "assistant": device.get("assistant", False)}

    def _save_receipt(self, key, receipt):
        self._receipts[key] = receipt
        while len(self._receipts) > self.MAX_RECEIPTS:
            self._receipts.pop(next(iter(self._receipts)))

    def approve(self, pair_secret, approved, name=None):
        """Only an explicit wearer decision can turn a claimed code into access."""
        key = _capability(pair_secret, "pairing")
        if type(approved) is not bool:
            _fail(400, "invalid_approval", "Choose Approve or Reject on the display.")
        name = self._device_name(name)
        with self._lock:
            now = self._now()
            self._prune(now)
            receipt = self._receipts.get(key)
            if receipt is not None:
                if (receipt["status"] == "paired") == approved:
                    return self._receipt_response(pair_secret, receipt)
                _fail(410, "pairing_finished", "This pairing decision is finished. Get a new code.")
            pending = self._pending.get(key)
            if pending is None:
                _fail(410, "pairing_expired", "This code expired. Get a new code.")
            if not approved:
                self._pending.pop(key, None)
                if self._codes.get(pending["code"]) == key:
                    self._codes.pop(pending["code"], None)
                self._save_receipt(key, {"status": "rejected", "expires": now + self.RECEIPT_TTL,
                                         "owner": None})
                self._changed.notify_all()
                return {"status": "rejected", "requiresNewCode": True}
            if pending["owner"] is None:
                _fail(409, "approval_unavailable", "Enter this code on your companion before approving.")
            owner = self._owners.get(pending["owner"])
            if owner is None:
                _fail(410, "pairing_expired", "The companion is unavailable. Get a new code.")
            token = self._device_token(pair_secret)
            if pending.get("assistant") and not owner["assistantWorkspace"]:
                owner["assistantWorkspace"] = True
                owner["display"] = None
                owner["published"] = 0
                owner["command"] = None
                owner["history"].clear()
                owner["version"] += 1
            device_id = secrets.token_urlsafe(12)
            self._devices[_hash(token)] = {"id": device_id, "owner": pending["owner"],
                                          "pairedAt": now, "lastSeen": now, "expires": now + self.DEVICE_IDLE_TTL,
                                          "name": name, "commands": deque(), "lastCommand": None,
                                          "assistant": pending.get("assistant", False)}
            self._pending.pop(key, None)
            if self._codes.get(pending["code"]) == key:
                self._codes.pop(pending["code"], None)
            self._save_receipt(key, {"status": "paired", "deviceId": device_id,
                                     "owner": pending["owner"], "expires": now + self.RECEIPT_TTL})
            self._changed.notify_all()
            return {"status": "paired", "deviceToken": token, "deviceId": device_id,
                    "sessionId": owner["sessionId"], "assistant": self._devices[_hash(token)]["assistant"]}

    def _assistant_owner(self, token):
        now = self._now()
        self._prune(now)
        device, owner = self._device(token, now)
        if device.get("assistant") is not True:
            _fail(403, "assistant_pair_required", "Pair again and approve assistant access on the glasses.")
        if self._owner_touch_interval <= 0 or now - owner["touched"] >= self._owner_touch_interval:
            owner["touched"] = now
        return owner

    def assistant(self, token):
        with self._lock:
            owner = self._assistant_owner(token)
            response = {"enabled": True, "saved": deepcopy(list(owner["saved"].values())), "limit": self.SAVED_LIMIT,
                        "version": owner["savedVersion"]}
            if owner.get("memoryMoved"):
                # Memory v2 (BUILD_PLAN section 3.4): after migrate-out there are no server notes. The key is
                # sent only once true, so a workspace that never moved keeps today's exact response.
                response["saved"] = []
                response["memoryMoved"] = True
            return response

    @staticmethod
    def _saved_id(value):
        try:
            if not isinstance(value, str) or len(value) != 36:
                raise ValueError
            identifier = uuid.UUID(value)
            if identifier.variant != uuid.RFC_4122 or identifier.version not in range(1, 9):
                raise ValueError
            parsed = str(identifier)
            if parsed != value.lower():
                raise ValueError
            return parsed
        except (ValueError, AttributeError):
            _fail(400, "invalid_saved_id", "A valid saved-note identifier is required.")

    def assistant_save(self, token, request_id, title, text):
        request_id = self._saved_id(request_id)
        title = _text(title, 120)
        text = _text(text, 6000)
        if not title.strip() or not text.strip() or len(text.encode("utf-8")) > 6000:
            _fail(400, "invalid_saved_note", "Use a title up to 120 characters and note text up to 6000 UTF-8 bytes.")
        with self._lock:
            owner = self._assistant_owner(token)
            if owner.get("memoryMoved"):
                _fail(409, "memory_moved", "Memory moved to your phone. Save notes in the Aster app.")
            now = self._now()
            # S0: a keyed HMAC with a per-workspace secret, so a short code cannot be recovered from a
            # stored receipt by guessing; kept 10 minutes for retry idempotency (MEMORY_SPEC section 10.4).
            fingerprint = hmac.new(base64.b64decode(owner["receiptKey"]),
                                   json.dumps([title, text], ensure_ascii=False).encode("utf-8"),
                                   hashlib.sha256).hexdigest()
            existing = owner["saved"].get(request_id)
            if existing:
                if (existing["title"], existing["text"]) != (title, text):
                    _fail(409, "save_request_reused", "Use a new request identifier for a different note.")
                return {"id": request_id, "saved": deepcopy(list(owner["saved"].values())), "version": owner["savedVersion"]}
            old = owner["saveReceipts"].get(request_id)
            if old:
                if not hmac.compare_digest(old["h"], fingerprint):
                    _fail(409, "save_request_reused", "Use a new request identifier for a different note.")
                return {"id": request_id, "saved": deepcopy(list(owner["saved"].values())), "version": owner["savedVersion"]}
            if len(owner["saved"]) >= self.SAVED_LIMIT:
                _fail(409, "saved_notes_full", "Delete a saved note before saving another one.")
            owner["saved"][request_id] = {"id": request_id, "title": title, "text": text, "savedAt": now}
            owner["savedVersion"] += 1
            owner["saveReceipts"][request_id] = {"h": fingerprint, "at": now}
            while len(owner["saveReceipts"]) > self.SAVE_RECEIPTS:
                owner["saveReceipts"].pop(next(iter(owner["saveReceipts"])))
            return {"id": request_id, "saved": deepcopy(list(owner["saved"].values())), "version": owner["savedVersion"]}

    def assistant_delete(self, token, record_id):
        record_id = self._saved_id(record_id)
        with self._lock:
            return self._saved_delete(self._assistant_owner(token), record_id)

    def assistant_restore(self, token, record_id):
        record_id = self._saved_id(record_id)
        with self._lock:
            return self._saved_restore(self._assistant_owner(token), record_id)

    # Owner-scoped saved notes (web page W5, API_CONTRACT G1): the same records and the same
    # latest-deletion undo as the device routes, authorised by the workspace capability instead.
    def owner_saved(self, owner_key):
        with self._lock:
            now = self._now()
            self._prune(now)
            _, owner = self._owner(owner_key, now)
            response = {"saved": self._saved_list(owner), "limit": self.SAVED_LIMIT, "version": owner["savedVersion"]}
            if owner.get("memoryMoved"):
                response["memoryMoved"] = True
            return response

    def owner_saved_delete(self, owner_key, record_id):
        record_id = self._saved_id(record_id)
        with self._lock:
            now = self._now()
            self._prune(now)
            _, owner = self._owner(owner_key, now)
            result = self._saved_delete(owner, record_id)
            return {**result, "saved": self._saved_list(owner), "limit": self.SAVED_LIMIT}

    def owner_saved_restore(self, owner_key, record_id):
        record_id = self._saved_id(record_id)
        with self._lock:
            now = self._now()
            self._prune(now)
            _, owner = self._owner(owner_key, now)
            result = self._saved_restore(owner, record_id)
            return {**result, "saved": self._saved_list(owner), "limit": self.SAVED_LIMIT}

    @staticmethod
    def _saved_list(owner):
        # Notes saved before savedAt existed report null rather than an invented date.
        return [{"id": note["id"], "title": note["title"], "text": note["text"], "savedAt": note.get("savedAt")}
                for note in owner["saved"].values()]

    def _saved_delete(self, owner, record_id):
        deleted = owner["saved"].pop(record_id, None)
        if deleted:
            owner["savedVersion"] += 1
            owner["deletedNote"] = {"record": deleted, "version": owner["savedVersion"], "at": self._now()}
        return {"saved": deepcopy(list(owner["saved"].values())), "version": owner["savedVersion"]}

    def _saved_restore(self, owner, record_id):
        self._prune_saved(owner, self._now())
        receipt = owner["deletedNote"]
        if not receipt or receipt["record"]["id"] != record_id:
            _fail(409, "undo_unavailable", "That deletion can no longer be undone.")
        existing = owner["saved"].get(record_id)
        if existing == receipt["record"]:
            return {"saved": deepcopy(list(owner["saved"].values())), "version": owner["savedVersion"]}
        if existing or owner["savedVersion"] != receipt["version"]:
            _fail(409, "undo_unavailable", "A later saved change prevents restoring this deletion.")
        if len(owner["saved"]) >= self.SAVED_LIMIT:
            _fail(409, "saved_notes_full", "Delete a saved note before restoring this one.")
        owner["saved"][record_id] = deepcopy(receipt["record"])
        owner["savedVersion"] += 1
        return {"saved": deepcopy(list(owner["saved"].values())), "version": owner["savedVersion"]}

    def _publish(self, owner, display, now, force=False):
        if owner.get("assistantWorkspace") and len(json.dumps(display, ensure_ascii=False, separators=(",", ":")).encode("utf-8")) > 16 * 1024:
            _fail(400, "invalid_display", "This companion display is too large. Choose a shorter card.")
        changed = display != owner["display"]
        if changed or force:
            owner["version"] += 1
            pending = owner["command"]
            if pending:
                pending["status"] = "stale"
                owner["command"] = None
        owner["display"] = display
        heartbeat = self._heartbeat_interval <= 0 or changed or force or now - owner["published"] >= self._heartbeat_interval
        if heartbeat:
            owner["published"] = now
            self._changed.notify_all()

    def publish(self, owner_key, display, expected_version):
        expected_version = _version(expected_version)
        display = sanitize_display(display)
        with self._lock:
            now = self._now()
            self._prune(now)
            key, owner = self._owner(owner_key, now)
            if expected_version != owner["version"]:
                _fail(409, "stale_display", "The display changed. Refresh before continuing.")
            self._publish(owner, display, now)
            return {"version": owner["version"], "connection": self._connection(key, owner, now)}

    def read(self, device_token):
        with self._lock:
            now = self._now()
            self._prune(now)
            device, owner = self._device(device_token, now)
            connected = self._connected(owner, now)
            pending = owner["history"].get(device["lastCommand"])
            command_state = None
            if pending:
                command_state = {"id": pending["commandId"], "status": pending["status"]}
                if "result" in pending:
                    command_state["result"] = pending["result"]
            return {"sessionId": owner["sessionId"], "deviceId": device["id"],
                    "version": owner["version"], "connection": "connected" if connected else "offline",
                    "display": deepcopy(owner["display"]) if connected else None,
                    "pendingCommand": command_state}

    def enqueue(self, device_token, command, expected_version, command_id):
        if not isinstance(command, str) or command not in self.COMMANDS:
            _fail(400, "invalid_command", "This display control is not supported.")
        expected_version = _version(expected_version)
        command_id = _command_id(command_id)
        with self._lock:
            now = self._now()
            self._prune(now)
            device, owner = self._device(device_token, now)
            old = owner["history"].get(command_id)
            if old:
                if (old["deviceId"], old["command"], old["expectedVersion"]) != (device["id"], command, expected_version):
                    _fail(409, "command_reused", "That command identifier has already been used.")
                return self._response(old, owner)
            if not self._connected(owner, now):
                _fail(409, "companion_offline", "Keep the web companion open to use the display controls.")
            if expected_version != owner["version"]:
                _fail(409, "stale_display", "The display changed. Refresh before continuing.")
            if owner["command"]:
                _fail(409, "command_pending", "The previous control is still being handled.")
            recent = device["commands"]
            while recent and now - recent[0] >= 1:
                recent.popleft()
            if len(recent) >= 12:
                _fail(429, "controls_too_fast", "Wait a moment before using another control.")
            recent.append(now)
            item = {"commandId": command_id, "deviceId": device["id"], "command": command,
                    "expectedVersion": expected_version, "created": now, "status": "queued"}
            owner["history"][command_id] = item
            owner["command"] = item
            device["lastCommand"] = command_id
            while len(owner["history"]) > self.MAX_HISTORY:
                owner["history"].pop(next(iter(owner["history"])))
            self._changed.notify_all()
            return self._response(item, owner)

    def poll_commands(self, owner_key):
        with self._lock:
            now = self._now()
            self._prune(now)
            key, owner = self._owner(owner_key, now)
            item = owner["command"]
            if not item or item["status"] != "queued":
                return {"commands": []}
            if not self._connected(owner, now) or item["expectedVersion"] != owner["version"]:
                item["status"] = "stale"
                owner["command"] = None
                return {"commands": []}
            item["status"] = "delivered"
            return {"commands": [{name: item[name] for name in
                                   ("commandId", "deviceId", "command", "expectedVersion")}]}

    def wait_commands(self, owner_key, timeout=8):
        """Bounded long poll. Enqueue wakes the owner immediately; delivery is once."""
        timeout = self._timeout(timeout)
        deadline = time.monotonic() + timeout
        with self._changed:
            _, owner = self._owner(owner_key, self._now())
            initial_version = owner["version"]
            while True:
                response = self.poll_commands(owner_key)
                if response["commands"]:
                    return response
                remaining = deadline - time.monotonic()
                if remaining <= 0 or (owner["version"] != initial_version and owner["display"] is None):
                    return response
                self._changed.wait(remaining)

    @staticmethod
    def _timeout(value):
        if type(value) not in (int, float) or not math.isfinite(value) or not 0 <= value <= 8:
            _fail(400, "invalid_wait", "A wait duration between zero and eight seconds is required.")
        return value

    def wait_state(self, device_token, known_version, timeout=8):
        """Wait for a new rendered card, an ack, disconnection, or a bounded timeout."""
        known_version = _version(known_version)
        timeout = self._timeout(timeout)
        deadline = time.monotonic() + timeout
        with self._changed:
            while True:
                response = self.read(device_token)
                remaining = deadline - time.monotonic()
                if response["version"] != known_version or response["connection"] != "connected" or remaining <= 0:
                    return response
                _, owner = self._device(device_token, self._now())
                until_offline = max(0, self.LIVE_TTL - (self._now() - owner["published"]))
                self._changed.wait(min(remaining, until_offline))

    def acknowledge(self, owner_key, command_id, display, result="applied", expected_version=None):
        command_id = _command_id(command_id)
        aliases = {"success": "applied", "blocked": "stale", "error": "failed"}
        result = aliases.get(result, result) if isinstance(result, str) else result
        if result not in ("applied", "stale", "failed"):
            _fail(400, "invalid_result", "A valid command outcome is required.")
        if expected_version is not None:
            expected_version = _version(expected_version)
        display = sanitize_display(display)
        with self._lock:
            now = self._now()
            self._prune(now)
            key, owner = self._owner(owner_key, now)
            item = owner["history"].get(command_id)
            if item and item["status"] == "acknowledged":
                return {**self._response(item, owner), "connection": self._connection(key, owner, now)}
            if not item or owner["command"] is not item or item["status"] != "delivered":
                _fail(409, "command_unavailable", "This control is no longer pending.")
            if item["expectedVersion"] != owner["version"] or (expected_version is not None and expected_version != item["expectedVersion"]):
                _fail(409, "stale_display", "The display changed. Refresh before continuing.")
            owner["command"] = None
            self._publish(owner, display, now, force=True)
            item["status"] = "acknowledged"
            item["result"] = result
            item["version"] = owner["version"]
            return {**self._response(item, owner), "connection": self._connection(key, owner, now)}

    def _revoke(self, key, owner):
        devices = [token for token, item in self._devices.items() if item["owner"] == key]
        for token in devices:
            self._devices.pop(token, None)
        for pending_key, pending in list(self._pending.items()):
            if pending["owner"] == key:
                self._pending.pop(pending_key, None)
                if self._codes.get(pending["code"]) == pending_key:
                    self._codes.pop(pending["code"], None)
        for receipt_key, receipt in list(self._receipts.items()):
            if receipt["owner"] == key:
                self._receipts.pop(receipt_key, None)
        owner["command"] = None
        owner["history"].clear()
        owner["display"] = None
        owner["published"] = 0
        owner["version"] += 1
        self._changed.notify_all()
        return len(devices)

    def _revoke_device(self, token, owner):
        """Remove one device (by its hashed token): its pending command goes stale, its receipts go,
        the workspace version moves on. Saved notes live on the workspace and are kept."""
        device = self._devices.pop(token)
        device_id = device["id"]
        command = owner["command"]
        if command and command["deviceId"] == device_id:
            command["status"] = "stale"
            owner["command"] = None
        for receipt_key, receipt in list(self._receipts.items()):
            if receipt.get("deviceId") == device_id:
                self._receipts.pop(receipt_key, None)
        owner["version"] += 1
        self._changed.notify_all()

    def revoke(self, owner_key, device_id=None, revoked_keys=None):
        """Without a device id: every device in the workspace (unchanged). With one: only that device.
        Saved notes live on the workspace and are kept either way. `revoked_keys` (server-internal, never
        returned to a client) collects the hashed device tokens that were removed, so the server can hang
        up their open voice calls."""
        if device_id is not None:
            device_id = self._device_id(device_id)
        with self._lock:
            now = self._now()
            self._prune(now)
            key, owner = self._owner(owner_key, now)
            if device_id is None:
                tokens = [token for token, item in self._devices.items() if item["owner"] == key]
                count = self._revoke(key, owner)
                if revoked_keys is not None:
                    revoked_keys.extend(tokens)
                return {"revoked": count, "version": owner["version"]}
            token = next((token for token, item in self._devices.items()
                          if item["owner"] == key and item["id"] == device_id), None)
            if token is None:
                _fail(404, "device_unknown", "That device is not paired with this workspace.")
            self._revoke_device(token, owner)
            if revoked_keys is not None:
                revoked_keys.append(token)
            return {"revoked": 1, "version": owner["version"]}

    def unpair(self, device_token, revoked_keys=None):
        """A device removes only itself (the phone's Forget pairing, or before it stores a new pairing).
        Device-authenticated: the token is the authority, so no other device or workspace is touched."""
        with self._lock:
            now = self._now()
            self._prune(now)
            device, owner = self._device(device_token, now)
            token = _hash(device_token)
            self._revoke_device(token, owner)
            if revoked_keys is not None:
                revoked_keys.append(token)
            return {"revoked": 1}

    # Transaction-friendly wrappers for the hosted relay: each attempt appends its own list to `sink`,
    # so a retried transaction reports only the keys of the attempt that committed (the last one).
    def _revoke_collect(self, owner_key, device_id, sink):
        keys = []
        result = self.revoke(owner_key, device_id, keys)
        sink.append(keys)
        return result

    def _unpair_collect(self, device_token, sink):
        keys = []
        result = self.unpair(device_token, keys)
        sink.append(keys)
        return result

    # Memory v2 scopes (server-internal; the dicts never reach a client).
    @staticmethod
    def _workspace_hash(key, owner):
        """wsHash = HMAC-SHA256(server-held per-workspace secret, workspace id) (BUILD_PLAN section 3.4)."""
        return hmac.new(base64.b64decode(owner["memoryKey"]), key.encode("ascii"), hashlib.sha256).hexdigest()

    def _memory_scope(self, device_token, notes=False):
        with self._lock:
            owner = self._assistant_owner(device_token)
            key = self._devices[_hash(device_token)]["owner"]
            scope = {"ws": self._workspace_hash(key, owner), "memoryMoved": bool(owner.get("memoryMoved")),
                     "savedVersion": owner["savedVersion"]}
            if notes:
                scope["notes"] = deepcopy(list(owner["saved"].values()))
            return scope

    def _memory_scope_owner(self, owner_key):
        with self._lock:
            now = self._now()
            self._prune(now)
            key, owner = self._owner(owner_key, now)
            return {"ws": self._workspace_hash(key, owner), "memoryMoved": bool(owner.get("memoryMoved")),
                    "savedVersion": owner["savedVersion"]}

    def _migrate_out_commit(self, device_token, note_ids):
        """One relay change (one Firestore transaction when hosted): delete exactly these notes, clear
        deletedNote and saveReceipts, set memoryMoved. A retry after a lost response succeeds again."""
        with self._lock:
            owner = self._assistant_owner(device_token)
            if owner.get("memoryMoved"):
                return {"memoryMoved": True}
            if set(note_ids) != set(owner["saved"]):
                _fail(409, "notes_changed", "Your saved notes changed. Bring them over again.")
            owner["saved"] = {}
            owner["savedVersion"] += 1
            owner["deletedNote"] = None
            owner["saveReceipts"] = {}
            owner["memoryMoved"] = True
            owner["migratedAt"] = self._now()
            return {"memoryMoved": True}

    def rename_device(self, owner_key, device_id, name):
        device_id = self._device_id(device_id)
        name = self._device_name(name)
        with self._lock:
            now = self._now()
            self._prune(now)
            key, owner = self._owner(owner_key, now)
            device = next((item for item in self._devices.values()
                           if item["owner"] == key and item["id"] == device_id), None)
            if device is None:
                _fail(404, "device_unknown", "That device is not paired with this workspace.")
            device["name"] = name
            return {"device": self._device_view(device)}
