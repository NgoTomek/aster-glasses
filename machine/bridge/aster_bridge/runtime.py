"""The Runtime interface lane.py drives, and the JobRun model a runtime keeps per job (design §4.1, §4.3).

- lane.py (P18) hands a runtime each inbox page with apply_page(), runs its tick() loop (run()), reads
  heartbeat_fields() and busy for the heartbeat and the busy flag, and calls reconcile_halted() with every inbox
  reply's halted flag, revoke() on 401 bridge_revoked, and lane_lost() on every tick once aster-api has been out of
  reach for 60 s, for as long as it stays so. The runtime posts up events through the emit callback it was given
  (state.py's outbox format) and saves state.json with the tick that posted them.
- order_page(): critique B6 and WIRE.md §9. In a page with a stop_all, its last stop_all applies first and every event
  before it is dropped: they belong to jobs the stop ends, and no approval may slip in ahead of the stop.
- JobRun holds what the bridge needs across a restart, as state.json's job records. His words as heard and the request
  are kept only until the run starts (critique B16). Its clocks count running time only: time spent asking him (an open
  question or confirm) is left out (critique B11, WIRE.md §10).
"""

from __future__ import annotations

import abc
import copy
from dataclasses import dataclass, field
from typing import Optional

from .jobtext import KIND_LIMITS, KINDS

class Runtime(abc.ABC):
    """What lane.py drives. Subclasses: OpenClawRuntime (and later the Hermes stub, cut from phase 1)."""

    name = "runtime"

    @abc.abstractmethod
    async def apply_page(self, events):
        """One inbox page of down events, in seq order (B6 ordering inside)."""

    @abc.abstractmethod
    async def tick(self):
        """Do what is due now: start jobs, poll, apply decisions, enforce deadlines, post progress."""

    @abc.abstractmethod
    def heartbeat_fields(self):
        """{"running": n, "queued": m} for the heartbeat."""

    @property
    @abc.abstractmethod
    def busy(self):
        """True while any job is open (the busy flag the nightly updater reads)."""

    @abc.abstractmethod
    def reconcile_halted(self, halted):
        """aster-api's halted flag (every inbox reply): stop or resume when the bridge missed the event. Until the
        first call after a start the runtime starts nothing, applies no decision and allows nothing on its own."""

    @abc.abstractmethod
    async def revoke(self):
        """The bridge was revoked: answer every open confirm no, abort every Aster run, forget the jobs."""

    @abc.abstractmethod
    async def lane_lost(self):
        """aster-api out of reach for 60 s or more: every open confirm fails closed (B5); jobs keep running. Called on
        every tick while the lane stays down, so it must be cheap and change nothing when there is nothing to fail."""

    async def close(self):
        """Stop the runtime's own loop, if one runs."""


def order_page(events):
    """B6: from the page's last stop_all on, in order; without one, the page as it is."""
    events = list(events)
    last = None
    for index, event in enumerate(events):
        if isinstance(event, dict) and event.get("type") == "stop_all":
            last = index
    return events if last is None else events[last:]


def limits_from(value):
    """A job's limits from a down event (WIRE.md §9), or None when they are not usable."""
    if not isinstance(value, dict):
        return None
    wrap, hard, soft = value.get("wrapSec"), value.get("hardSec"), value.get("softSec")
    if not (_seconds(wrap) and _seconds(hard)) or wrap > hard or not (soft is None or _seconds(soft)):
        return None
    return {"softSec": soft, "wrapSec": wrap, "hardSec": hard, "extended": value.get("extended") is True}


def kind_limits(kind, *, extended=False):
    """The kind's own deadlines (WIRE.md limits.kinds), normal or after "keep looking"."""
    table = KIND_LIMITS[kind if kind in KINDS else "other"]
    if extended:
        return {"softSec": table["softSec"], "wrapSec": table["extendedWrapSec"], "hardSec": table["extendedHardSec"],
                "extended": True}
    return {"softSec": table["softSec"], "wrapSec": table["wrapSec"], "hardSec": table["hardSec"], "extended": False}


@dataclass
class PendingItem:
    """The one question or confirm a job has open on the phone (WIRE.md §8: one per job at a time).

    ask_user records may hold 2-3 questions: each is relayed as its own item (its own ref) and the answers are
    collected, then sent in one question.resolve. Approvals (exec, plugin, system-agent) are resolved by their id.
    """

    ref: str
    kind: str  # question | confirm
    source: str  # ask_user | exec | plugin | system-agent
    record_id: str  # the ask_user record id, or the approval id
    question_ids: list = field(default_factory=list)
    questions: list = field(default_factory=list)  # ask_user: the record's questions, to relay the next one
    index: int = 0
    answers: dict = field(default_factory=dict)
    labels: list = field(default_factory=list)  # OpenClaw's own option labels, in the order relayed
    approve_label: Optional[str] = None
    deny_label: Optional[str] = None
    seen_at: float = 0.0
    expires_at: Optional[float] = None  # OpenClaw's own expiry
    deadline: Optional[float] = None  # a confirm's fail-closed time (B5)
    decision: Optional[dict] = None  # the phone's decision, not applied yet
    sent: bool = False  # that decision went out once and its reply never came: it may have landed

    def to_record(self):
        return {"ref": self.ref, "kind": self.kind, "source": self.source, "recordId": self.record_id,
                "questionIds": list(self.question_ids), "questions": copy.deepcopy(self.questions),
                "index": self.index, "answers": copy.deepcopy(self.answers),
                "labels": list(self.labels), "approveLabel": self.approve_label, "denyLabel": self.deny_label,
                "seenAt": self.seen_at, "expiresAt": self.expires_at, "deadline": self.deadline,
                "decision": copy.deepcopy(self.decision), "sent": self.sent}

    @classmethod
    def from_record(cls, data):
        if not isinstance(data, dict) or not all(isinstance(data.get(key), str)
                                                 for key in ("ref", "kind", "source", "recordId")):
            return None
        return cls(ref=data["ref"], kind=data["kind"], source=data["source"], record_id=data["recordId"],
                   question_ids=_strings(data.get("questionIds")),
                   questions=[item for item in data.get("questions") or [] if isinstance(item, dict)],
                   index=_whole(data.get("index"), 0),
                   answers=data["answers"] if isinstance(data.get("answers"), dict) else {},
                   labels=_strings(data.get("labels")), approve_label=_text(data.get("approveLabel")),
                   deny_label=_text(data.get("denyLabel")), seen_at=_number(data.get("seenAt"), 0.0),
                   expires_at=_number(data.get("expiresAt"), None), deadline=_number(data.get("deadline"), None),
                   decision=data["decision"] if isinstance(data.get("decision"), dict) else None,
                   sent=data.get("sent") is True)


@dataclass
class JobRun:
    """One Aster job on the machine, from its down `job` event to its terminal up event."""

    job_id: str
    no: Optional[int]
    kind: str
    label: str
    understood: str
    limits: dict
    off_record: bool = False
    body: Optional[dict] = None  # the down job body, only until the run starts (B16)
    queued_at: float = 0.0
    session_label: str = ""
    key: Optional[str] = None
    session_id: Optional[str] = None
    run_ids: list = field(default_factory=list)
    started_at: Optional[float] = None
    paused: float = 0.0
    needs_you_since: Optional[float] = None
    wrap_sent_for: Optional[int] = None
    repair_sent: bool = False
    repair_deadline: Optional[float] = None
    yielded: bool = False  # the last chat final was a yield (B12) and nothing has come since: the run goes on
    final_text: str = ""
    found: list = field(default_factory=list)
    step: Optional[str] = None
    steers: list = field(default_factory=list)  # [seq, text] waiting for the session to exist
    pending: Optional[PendingItem] = None
    waiting: list = field(default_factory=list)  # approvals waiting for the open item to close (with seenAt)
    seen: dict = field(default_factory=dict)  # ask_user record id -> when the bridge first saw it, until relayed
    cancel_requested: bool = False
    closing: bool = False
    closed: bool = False
    needs_reconcile: bool = False
    next_cost_poll: Optional[float] = None
    create_sent: bool = False  # sessions.create went out once (saved before it went): never again for this job

    @property
    def started(self):
        return self.key is not None

    def running_seconds(self, now):
        """Time since the run started, less every span spent asking him (B11)."""
        if self.started_at is None:
            return 0.0
        asking = (now - self.needs_you_since) if self.needs_you_since is not None else 0.0
        return max(0.0, now - self.started_at - self.paused - asking)

    def pause(self, now):
        if self.needs_you_since is None:
            self.needs_you_since = now

    def unpause(self, now):
        if self.needs_you_since is not None:
            self.paused += max(0.0, now - self.needs_you_since)
            self.needs_you_since = None

    def to_record(self):
        record = {"jobId": self.job_id, "no": self.no, "kind": self.kind, "label": self.label,
                  "understood": self.understood, "limits": dict(self.limits), "offRecord": self.off_record,
                  "body": copy.deepcopy(self.body) if not self.started else None, "queuedAt": self.queued_at,
                  "sessionLabel": self.session_label, "key": self.key, "sessionId": self.session_id,
                  "runIds": list(self.run_ids[-20:]), "startedAt": self.started_at, "paused": self.paused,
                  "needsYouSince": self.needs_you_since, "wrapSentFor": self.wrap_sent_for,
                  "repairSent": self.repair_sent, "repairDeadline": self.repair_deadline, "yielded": self.yielded,
                  "finalText": self.final_text[-2000:], "found": list(self.found), "step": self.step,
                  "steers": copy.deepcopy(self.steers), "pending": self.pending.to_record() if self.pending else None,
                  "waiting": copy.deepcopy(self.waiting), "seen": dict(self.seen),
                  "cancelRequested": self.cancel_requested, "closing": self.closing, "createSent": self.create_sent}
        return record

    @classmethod
    def from_record(cls, data):
        """A JobRun from state.json, or None for a record this version cannot use."""
        if not isinstance(data, dict) or not isinstance(data.get("jobId"), str):
            return None
        kind = data.get("kind") if data.get("kind") in KINDS else "other"
        limits = limits_from(data.get("limits")) or kind_limits(kind)
        job = cls(job_id=data["jobId"], no=_whole(data.get("no"), None), kind=kind,
                  label=_text(data.get("label")) or "", understood=_text(data.get("understood")) or "", limits=limits,
                  off_record=data.get("offRecord") is True,
                  body=data["body"] if isinstance(data.get("body"), dict) else None,
                  queued_at=_number(data.get("queuedAt"), 0.0), session_label=_text(data.get("sessionLabel")) or "",
                  key=_text(data.get("key")), session_id=_text(data.get("sessionId")),
                  run_ids=_strings(data.get("runIds")), started_at=_number(data.get("startedAt"), None),
                  paused=_number(data.get("paused"), 0.0), needs_you_since=_number(data.get("needsYouSince"), None),
                  wrap_sent_for=_whole(data.get("wrapSentFor"), None), repair_sent=data.get("repairSent") is True,
                  repair_deadline=_number(data.get("repairDeadline"), None), yielded=data.get("yielded") is True,
                  final_text=_text(data.get("finalText")) or "", found=_strings(data.get("found"))[-3:],
                  step=_text(data.get("step")),
                  steers=[item for item in data.get("steers") or [] if isinstance(item, list) and len(item) == 2],
                  pending=PendingItem.from_record(data.get("pending")),
                  waiting=[item for item in data.get("waiting") or [] if isinstance(item, dict)],
                  seen={key: float(value) for key, value in (data.get("seen") or {}).items()
                        if isinstance(key, str) and _number(value, None) is not None}
                  if isinstance(data.get("seen"), dict) else {},
                  cancel_requested=data.get("cancelRequested") is True, closing=data.get("closing") is True,
                  create_sent=data.get("createSent") is True)
        if job.body is None and not job.started:
            return None  # neither the message to start it nor a session to adopt: nothing to resume
        return job



def _seconds(value):
    return isinstance(value, int) and not isinstance(value, bool) and value > 0


def _whole(value, default):
    return value if isinstance(value, int) and not isinstance(value, bool) else default


def _number(value, default):
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return float(value)
    return default


def _text(value):
    return value if isinstance(value, str) else None


def _strings(value):
    return [item for item in value if isinstance(item, str)] if isinstance(value, list) else []
