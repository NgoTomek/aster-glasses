"""Per-job progress pacing (design §4.6; critique S3; WIRE.md limits.progress).

- A progress event goes out only when (step, found, slot) changed, and at least 3 s after the job's last one. In
  between, the newest state is held. The first one goes at once.
- flush() sends the held change when a run ends (final, aborted, error), even inside the 3 s, so the phone's step log
  is complete before the result or the failure.
- A STEP: line from the agent sets the step. A tool event gives a coarse step (browser -> "Browsing") only when no
  STEP: line came in the last 6 s: narration-mode tool events carry no arguments, so the tool name is all there is.
- found keeps the 3 newest distinct lines, newest last; a repeated line is not news.
- Steps and found lines are cleaned like the agent's own STEP and FOUND lines (lens fields: no URL, cut at a word).
Times are the caller's monotonic seconds, so tests drive the clock.
"""

from __future__ import annotations

from .jobtext import clean_found, clean_step

MIN_INTERVAL_SEC = 3  # WIRE.md limits.progress.minIntervalSec
FOUND_MAX = 3  # WIRE.md limits.progress.found
TOOL_QUIET_SEC = 6
TOOL_STEPS = {"browser": "Browsing", "web_search": "Searching the web", "exec": "Working"}
WAITING_STEP = "Waiting for a free slot"
FALLBACK_STEP = "Working"


class ProgressThrottle:
    """The progress events of one job."""

    def __init__(self, *, min_interval=MIN_INTERVAL_SEC, tool_quiet=TOOL_QUIET_SEC):
        self.min_interval = min_interval
        self.tool_quiet = tool_quiet
        self.step = None
        self.found = []
        self.waiting = False
        self._step_line_at = None
        self._sent = None
        self._sent_at = None

    def step_line(self, text, now):
        """The agent's STEP: line. Returns True when the step changed."""
        step = clean_step(text)
        if step is None:
            return False
        self._step_line_at = now
        return self._set_step(step)

    def tool(self, name, now):
        """A tool event's name. Returns True when it changed the step."""
        step = TOOL_STEPS.get(str(name or "").split(".")[0].split(":")[0].strip().lower())
        if step is None:
            return False
        if self._step_line_at is not None and now - self._step_line_at < self.tool_quiet:
            return False
        return self._set_step(step)

    def found_line(self, text):
        """The agent's FOUND: line. Returns True when it is new."""
        found = clean_found(text)
        if found is None or found in self.found:
            return False
        self.found = (self.found + [found])[-FOUND_MAX:]
        return True

    def set_waiting(self, waiting):
        """True while the job waits for one of the machine's run slots."""
        changed = self.waiting != bool(waiting)
        self.waiting = bool(waiting)
        return changed

    def body(self):
        """The progress body for the current state, or None when there is nothing to show yet."""
        if self.waiting:
            return {"step": WAITING_STEP, "found": [], "slot": "waiting"}
        if self.step is None and not self.found:
            return None
        return {"step": self.step or FALLBACK_STEP, "found": list(self.found), "slot": "running"}

    def take(self, now):
        """The progress body to post now, or None (nothing new, or the last one was under 3 s ago)."""
        if self.due_at() is None or now < self.due_at():
            return None
        return self._send(now)

    def flush(self, now):
        """At the end of a run: the held change, if any, whatever the interval."""
        if self.due_at() is None:
            return None
        return self._send(now)

    def due_at(self):
        """When take() will send the held change (a time on the caller's clock), or None when nothing is held."""
        body = self.body()
        if body is None or body == self._sent:
            return None
        return float("-inf") if self._sent_at is None else self._sent_at + self.min_interval

    def _send(self, now):
        body = self.body()
        self._sent, self._sent_at = body, now
        return {"step": body["step"], "found": list(body["found"]), "slot": body["slot"]}

    def _set_step(self, step):
        if step == self.step:
            return False
        self.step = step
        return True
