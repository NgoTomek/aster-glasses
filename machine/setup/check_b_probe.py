#!/usr/bin/env python3
"""check B's browser probe (docs/cloud-jarvis/PLAN.md decision D1). It runs on the throwaway check-b VM.

For one fixed search (London to Barcelona, one way, on a given date) it opens Google Flights and Skyscanner, each in a
fresh Google Chrome with its own temporary profile and no accounts, and keeps what each page showed: a screenshot, the
title, the visible text and the prices in it, and whether it looks like a challenge page (a bot wall) or a cookie page.
A challenge page is a result, not a failure: finding out is what check B is for.

It drives Chrome over the DevTools protocol on a pipe (--remote-debugging-pipe: Chrome reads commands on fd 3 and
writes replies on fd 4, each a JSON text ending in a NUL byte), so it needs only Python's standard library (3.9 or
newer; Debian 12 has 3.11). It does not solve CAPTCHAs or hide that Chrome is automated. Its only click is a cookie
page's "Reject all", as a person would do.

  python3 check_b_probe.py run --date 2026-11-08 --out DIR [--mode headless|headed] [--sites google-flights,skyscanner]
  python3 check_b_probe.py summarize --date 2026-11-08 --out DIR [--modes headless,headed]
  python3 check_b_probe.py urls --date 2026-11-08

For each page, run writes <site>-<mode>.png (screenshot), .txt (visible text), .json (details) and .chrome.log
(Chrome's own messages). summarize writes summary.txt and summary.json from those files and prints the summary.
"""

from __future__ import annotations

import argparse
import base64
import collections
import datetime
import fcntl
import json
import os
import re
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote

SITES = (("google-flights", "Google Flights"), ("skyscanner", "Skyscanner"))
SITE_NAMES = dict(SITES)
MODES = ("headless", "headed")
WINDOW = (1366, 1600)
MIN_FARES = 3        # this many prices on a page or more counts as results
STABLE_POLLS = 3     # the price count unchanged over this many looks ends the wait early
TEXT_LIMIT = 500000  # characters of visible text kept per page

Timing = collections.namedtuple("Timing", "min_wait poll max_wait site_timeout")
# Wait at least 8 s for a page to fill, look every 2 s, stop looking after 40 s, give up on a site after 150 s.
DEFAULT_TIMING = Timing(min_wait=8.0, poll=2.0, max_wait=40.0, site_timeout=150.0)


def search_urls(day: datetime.date) -> dict:
    """The fixed search on both sites: London (all airports) to Barcelona, one way, 1 adult, economy, in pounds.

    check-b.sh builds the same two URLs for its dry run; a test keeps the two in step.
    """
    query = quote("Flights to BCN from LON on %s oneway" % day.isoformat())
    return {
        "google-flights": "https://www.google.com/travel/flights?q=%s&curr=GBP&hl=en-GB&gl=GB" % query,
        "skyscanner": ("https://www.skyscanner.net/transport/flights/lond/bcn/%s/"
                       "?adultsv2=1&cabinclass=economy&rtn=0&preferdirects=false" % day.strftime("%y%m%d")),
    }


# --- what a page shows ------------------------------------------------------------------------------------------------
PRICE_RE = re.compile(r"£\s?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{2})?")


def find_prices(text: str) -> list:
    """The pound prices in a page's visible text, in order: "£38", "£1,204", "£99.50"."""
    return [re.sub(r"\s", "", m.group(0)) for m in PRICE_RE.finditer(text or "")]


def price_value(token: str) -> float:
    return float(token.lstrip("£").replace(",", ""))


# Phrases of the bot walls these sites, and the services in front of them, show (matched in lower case).
CHALLENGE_TEXT = (
    "unusual traffic from your computer network",          # Google's /sorry page
    "not a robot",                                         # reCAPTCHA
    "are you a person or a robot", "press & hold", "press and hold",  # PerimeterX / HUMAN (Skyscanner)
    "human or a bot", "made us think you were a bot",
    "verify you are human", "verify you are a human", "confirm you are a human",
    "checking your browser", "checking if the site connection is secure",  # Cloudflare
    "you don't have permission to access",                 # Akamai
    "request unsuccessful", "pardon our interruption",     # Imperva, Distil
)
CHALLENGE_URL = ("google.com/sorry", "/sttc/px/captcha", "captcha-delivery.com", "/captcha", "challenges.cloudflare.com")
CHALLENGE_TITLE = ("just a moment", "attention required", "access denied", "are you a robot", "captcha")
CONSENT_URL = ("consent.google.", "consent.youtube.")
CONSENT_TEXT = ("before you continue to google", "before you continue")


def challenge_markers(title: str, url: str, text: str) -> list:
    """What makes a page look like a bot wall; empty for an ordinary page."""
    low_title = (title or "").lower()
    low_url = (url or "").lower()
    low_text = (text or "").lower().replace("’", "'")
    found = [phrase for phrase in CHALLENGE_TEXT if phrase in low_text or phrase in low_title]
    found += ["address: " + part for part in CHALLENGE_URL if part in low_url]
    found += ["title: " + word for word in CHALLENGE_TITLE if word in low_title and word not in found]
    return found


def looks_like_consent(title: str, url: str, text: str) -> bool:
    """A cookie question in front of the site (Google's "Before you continue")."""
    if any(part in (url or "").lower() for part in CONSENT_URL):
        return True
    head = ((title or "") + "\n" + (text or "")[:2000]).lower()
    return any(phrase in head for phrase in CONSENT_TEXT)


def classify(fare_count: int, markers: list, consent: bool, error: str) -> str:
    """The verdict for one page: results, challenge, consent, no-fares or error."""
    if markers:
        return "challenge"
    if fare_count >= MIN_FARES:
        return "results"
    if error:
        return "error"
    if consent:
        return "consent"
    return "no-fares"


# --- Chrome over the DevTools pipe ------------------------------------------------------------------------------------
def chrome_args(chrome: str, profile: str, mode: str, extra=()) -> list:
    """Chrome's command line: a fresh profile, a fixed window, British English, and DevTools on the pipe."""
    args = [chrome]
    if mode == "headless":
        args.append("--headless=new")
    args += ["--user-data-dir=" + profile, "--no-first-run", "--no-default-browser-check",
             "--window-size=%d,%d" % WINDOW, "--lang=en-GB", "--password-store=basic", "--use-mock-keychain",
             "--remote-debugging-pipe"]
    args += list(extra)
    args.append("about:blank")
    return args


class CDPError(Exception):
    """Chrome answered a DevTools call with an error."""


class ChromeGone(CDPError):
    """Chrome could not start, exited, closed its pipe or stopped answering."""


def _high_fd(fd: int) -> int:
    """A close-on-exec copy of fd numbered 10 or more, so the child's dup2 onto 3 and 4 never overwrites it."""
    cloexec = getattr(fcntl, "F_DUPFD_CLOEXEC", None)
    if cloexec is not None:
        return fcntl.fcntl(fd, cloexec, 10)
    copy = fcntl.fcntl(fd, fcntl.F_DUPFD, 10)
    os.set_inheritable(copy, False)
    return copy


class PipeCDP:
    """The Chrome DevTools protocol over --remote-debugging-pipe, for one Chrome process."""

    def __init__(self, argv: list, log_path: str = ""):
        self.argv = list(argv)
        self.log_path = log_path
        self.proc = None
        self.broken = False
        self._to_chrome = None
        self._from_chrome = None
        self._buf = bytearray()
        self._last_id = 0

    def start(self) -> None:
        cmd_r, cmd_w = os.pipe()   # we write commands; Chrome reads them as fd 3
        res_r, res_w = os.pipe()   # Chrome writes replies as fd 4; we read them
        child_in, child_out = _high_fd(cmd_r), _high_fd(res_w)

        def give_chrome_its_pipe():  # in the child, between fork and exec
            os.dup2(child_in, 3)
            os.dup2(child_out, 4)

        try:
            log = open(self.log_path, "ab") if self.log_path else subprocess.DEVNULL
        except OSError:
            log = subprocess.DEVNULL
        try:
            # Every other descriptor here is close-on-exec, so Chrome gets only 0-2 and the dup2'd 3 and 4. The pipes'
            # first ends stay open until Chrome has started, so 3 and 4 are taken and subprocess's own pipes land higher.
            self.proc = subprocess.Popen(self.argv, stdin=subprocess.DEVNULL, stdout=log, stderr=log, close_fds=False,
                                         preexec_fn=give_chrome_its_pipe)
        except (OSError, subprocess.SubprocessError) as exc:
            os.close(cmd_w)
            os.close(res_r)
            self.broken = True
            raise ChromeGone("could not start Chrome (%s): %s" % (self.argv[0], exc)) from None
        finally:
            for fd in (cmd_r, res_w, child_in, child_out):
                os.close(fd)
            if log is not subprocess.DEVNULL:
                log.close()
        os.set_blocking(cmd_w, False)
        self._to_chrome, self._from_chrome = cmd_w, res_r

    def alive(self) -> bool:
        return self.proc is not None and self.proc.poll() is None and not self.broken

    def call(self, method: str, params: dict | None = None, session: str = "", deadline: float = 0.0) -> dict:
        """Sends one command and returns its result; events and late replies on the way are skipped."""
        if self.broken or self._to_chrome is None:
            raise ChromeGone("Chrome is not running")
        if not deadline:
            deadline = time.monotonic() + 30.0
        self._last_id += 1
        message = {"id": self._last_id, "method": method, "params": params or {}}
        if session:
            message["sessionId"] = session
        self._write(json.dumps(message).encode("utf-8") + b"\0", deadline, method)
        while True:
            reply = self._read_message(deadline, method)
            if reply.get("id") != self._last_id:
                continue
            if "error" in reply:
                error = reply["error"]
                raise CDPError("%s: %s" % (method, error.get("message", error) if isinstance(error, dict) else error))
            return reply.get("result") or {}

    def _write(self, data: bytes, deadline: float, method: str) -> None:
        view = memoryview(data)
        while view:
            try:
                written = os.write(self._to_chrome, view)
            except BlockingIOError:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    self.broken = True
                    raise ChromeGone("Chrome did not answer %s in time (it stopped reading)" % method) from None
                select.select([], [self._to_chrome], [], min(remaining, 1.0))
                continue
            except OSError:
                self.broken = True
                raise ChromeGone("Chrome exited (its DevTools pipe closed%s)" % self._exit_note()) from None
            view = view[written:]

    def _read_message(self, deadline: float, method: str) -> dict:
        while True:
            end = self._buf.find(b"\0")
            if end >= 0:
                raw = bytes(self._buf[:end])
                del self._buf[:end + 1]
                try:
                    message = json.loads(raw.decode("utf-8"))
                except ValueError:
                    continue
                if isinstance(message, dict):
                    return message
                continue
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                self.broken = True
                raise ChromeGone("Chrome did not answer %s in time" % method)
            ready, _, _ = select.select([self._from_chrome], [], [], remaining)
            if not ready:
                continue
            chunk = os.read(self._from_chrome, 1 << 16)
            if not chunk:
                self.broken = True
                raise ChromeGone("Chrome exited (its DevTools pipe closed%s)" % self._exit_note())
            self._buf += chunk

    def _exit_note(self) -> str:
        try:
            code = self.proc.wait(timeout=1) if self.proc is not None else None
        except subprocess.TimeoutExpired:
            return ""
        return "" if code is None else "; exit status %d" % code

    def close(self) -> None:
        """Closes Chrome: politely when it still answers, otherwise by ending the pipe and then killing it."""
        if self.proc is not None and self.proc.poll() is None and not self.broken:
            try:
                self.call("Browser.close", deadline=time.monotonic() + 5)
            except CDPError:
                pass
        for fd in (self._to_chrome, self._from_chrome):
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    pass
        self._to_chrome = self._from_chrome = None
        if self.proc is not None and self.proc.poll() is None:
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                try:
                    self.proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    pass


# --- one site ---------------------------------------------------------------------------------------------------------
STATE_JS = ("/*check-b:state*/(() => ({title: document.title || '', href: location.href, "
            "text: document.body ? document.body.innerText : ''}))()")
# The least the site may do with cookies, as a person would click it. Nothing else on a page is ever clicked.
CONSENT_JS = r"""/*check-b:consent*/(() => {
  const want = /^(reject all|reject|decline all|decline|necessary cookies only|only necessary cookies|use necessary cookies only|essential cookies only)$/i;
  for (const el of document.querySelectorAll('button, [role="button"], input[type="submit"], input[type="button"]')) {
    const label = String(el.innerText || el.value || el.getAttribute('aria-label') || '').replace(/\s+/g, ' ').trim();
    if (want.test(label)) { el.click(); return label; }
  }
  return '';
})()"""


def read_state(cdp: PipeCDP, session: str, deadline: float):
    """The page's title, address and visible text, or None while it is between documents."""
    result = cdp.call("Runtime.evaluate", {"expression": STATE_JS, "returnByValue": True}, session=session,
                      deadline=deadline)
    value = (result.get("result") or {}).get("value")
    if result.get("exceptionDetails") or not isinstance(value, dict):
        return None
    return {"title": str(value.get("title") or ""), "href": str(value.get("href") or ""),
            "text": str(value.get("text") or "")[:TEXT_LIMIT]}


def click_consent(cdp: PipeCDP, session: str, deadline: float) -> str:
    result = cdp.call("Runtime.evaluate", {"expression": CONSENT_JS, "returnByValue": True}, session=session,
                      deadline=deadline)
    value = (result.get("result") or {}).get("value")
    return value if isinstance(value, str) else ""


def wait_for_page(cdp: PipeCDP, session: str, record: dict, timing: Timing, deadline: float):
    """Looks at the page every poll until its prices hold steady, a challenge page stays put or time runs out,
    declining a cookie page once on the way. Returns the last state read, or None."""
    start = time.monotonic()
    state, counts, walls = None, [], 0
    while True:
        time.sleep(timing.poll)
        now = time.monotonic()
        if now >= deadline:
            return state
        try:
            fresh = read_state(cdp, session, min(deadline, now + 15))
        except ChromeGone:
            raise
        except CDPError:
            fresh = None  # between two documents (a redirect or the cookie click): look again
        if fresh is not None:
            state = fresh
            if looks_like_consent(state["title"], state["href"], state["text"]):
                record["consent_seen"] = True
                if not record["consent_clicked"]:
                    try:
                        label = click_consent(cdp, session, min(deadline, time.monotonic() + 15))
                    except ChromeGone:
                        raise
                    except CDPError:
                        label = ""
                    if label:
                        record["consent_clicked"] = label
                        counts, walls = [], 0
                        continue
            fares = len(find_prices(state["text"]))
            counts.append(fares)
            walls = walls + 1 if challenge_markers(state["title"], state["href"], state["text"]) else 0
            if time.monotonic() - start >= timing.min_wait:
                if fares >= MIN_FARES and counts[-STABLE_POLLS:] == [fares] * STABLE_POLLS:
                    return state
                if walls >= 2:
                    return state
        if time.monotonic() - start >= timing.max_wait:
            return state


def _need(result: dict, key: str, method: str) -> str:
    value = result.get(key)
    if not isinstance(value, str) or not value:
        raise CDPError("%s: Chrome's reply has no %s" % (method, key))
    return value


def utc_now(fmt: str = "%Y-%m-%dT%H:%M:%SZ") -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime(fmt)


def probe_site(site: str, url: str, mode: str, out_dir: str, chrome: str, timing: Timing = DEFAULT_TIMING,
               extra_flags=()) -> dict:
    """Loads one site's search in a fresh Chrome and records what it showed. A page problem never raises."""
    started = time.monotonic()
    deadline = started + timing.site_timeout
    base = "%s-%s" % (site, mode)
    record = {"site": site, "site_name": SITE_NAMES.get(site, site), "mode": mode, "url": url, "final_url": "",
              "title": "", "fare_count": 0, "distinct_fares": 0, "fares_sample": [], "lowest_fare": "",
              "challenge_markers": [], "consent_seen": False, "consent_clicked": "", "verdict": "error", "error": "",
              "seconds": 0.0, "screenshot": "", "text_file": "", "browser": "", "user_agent": "",
              "started_at": utc_now()}
    profile = tempfile.mkdtemp(prefix="check-b-profile-")
    cdp = PipeCDP(chrome_args(chrome, profile, mode, extra_flags), os.path.join(out_dir, base + ".chrome.log"))
    state, session = None, ""
    try:
        try:
            cdp.start()
            version = cdp.call("Browser.getVersion", deadline=deadline)
            record["browser"] = str(version.get("product", ""))
            record["user_agent"] = str(version.get("userAgent", ""))
            target = _need(cdp.call("Target.createTarget", {"url": "about:blank"}, deadline=deadline), "targetId",
                           "Target.createTarget")
            session = _need(cdp.call("Target.attachToTarget", {"targetId": target, "flatten": True}, deadline=deadline),
                            "sessionId", "Target.attachToTarget")
            navigation = cdp.call("Page.navigate", {"url": url}, session=session, deadline=deadline)
            if navigation.get("errorText"):
                record["error"] = "the page did not load: %s" % navigation["errorText"]
            else:
                state = wait_for_page(cdp, session, record, timing, deadline)
        except CDPError as exc:
            record["error"] = record["error"] or str(exc)
        if session and cdp.alive():
            grace = time.monotonic() + min(20.0, max(1.0, timing.site_timeout / 5))
            try:
                state = read_state(cdp, session, grace) or state
            except CDPError:
                pass
            try:
                shot = cdp.call("Page.captureScreenshot", {"format": "png"}, session=session, deadline=grace)
                png = base64.b64decode(_need(shot, "data", "Page.captureScreenshot"))
                with open(os.path.join(out_dir, base + ".png"), "wb") as f:
                    f.write(png)
                record["screenshot"] = base + ".png"
            except (CDPError, ValueError) as exc:
                record["error"] = record["error"] or "no screenshot: %s" % exc
    finally:
        cdp.close()
        shutil.rmtree(profile, ignore_errors=True)
    _finish(record, state, out_dir, base)
    record["seconds"] = round(time.monotonic() - started, 1)
    with open(os.path.join(out_dir, base + ".json"), "w", encoding="utf-8") as f:
        json.dump(record, f, indent=2, ensure_ascii=False)
        f.write("\n")
    return record


def _finish(record: dict, state, out_dir: str, base: str) -> None:
    title, href, text = (state["title"], state["href"], state["text"]) if state else ("", "", "")
    prices = find_prices(text)
    markers = challenge_markers(title, href, text)
    record.update({
        "final_url": href, "title": title, "fare_count": len(prices), "distinct_fares": len(set(prices)),
        "fares_sample": prices[:12], "lowest_fare": min(prices, key=price_value) if prices else "",
        "challenge_markers": markers,
        "verdict": classify(len(prices), markers, looks_like_consent(title, href, text), record["error"]),
    })
    if state is not None:
        with open(os.path.join(out_dir, base + ".txt"), "w", encoding="utf-8") as f:
            f.write("%s\n%s\n\n%s\n" % (title, href, text))
        record["text_file"] = base + ".txt"


# --- the summary ------------------------------------------------------------------------------------------------------
VERDICT_WORDS = {"results": "results", "challenge": "challenge page", "consent": "stuck on a cookie page",
                 "no-fares": "no fares", "error": "error"}
LEGEND = ("results = fares on the page; challenge page = a bot wall; stuck on a cookie page = it never got past the "
          "cookie question; no fares = none of these (look at the screenshot); error = the page did not load.")


def human_date(day: datetime.date) -> str:
    return "%s %d %s %d" % (day.strftime("%a"), day.day, day.strftime("%b"), day.year)


def _one_line(text: str) -> str:
    return re.sub(r"\s+", " ", text or "").strip()


def site_line(r: dict) -> str:
    """One page's result in a sentence or three."""
    verdict = r.get("verdict", "error")
    head = "%s, %s: %s" % (SITE_NAMES.get(r.get("site"), r.get("site", "?")), r.get("mode", "?"),
                           VERDICT_WORDS.get(verdict, verdict))
    if verdict == "challenge" and r.get("challenge_markers"):
        head += " (%s)" % ", ".join(r["challenge_markers"][:3])
    elif verdict == "error" and r.get("error"):
        head += " (%s)" % _one_line(r["error"])[:160]
    parts = [head]
    count = int(r.get("fare_count") or 0)
    if count == 0:
        parts.append("No prices on the page")
    elif count == 1:
        parts.append("1 price on the page (%s)" % r.get("lowest_fare", ""))
    else:
        parts.append("%d prices on the page (%d different, lowest %s)"
                     % (count, int(r.get("distinct_fares") or count), r.get("lowest_fare", "")))
    if r.get("consent_clicked"):
        parts.append('Clicked "%s" on a cookie page' % r["consent_clicked"])
    if r.get("title"):
        parts.append('Title: "%s"' % _one_line(r["title"])[:90])
    return ". ".join(parts) + "."


def summarize(out_dir: str, day: datetime.date, modes) -> tuple:
    """(summary, text) from the per-page files in out_dir; a page with no file is named as not checked."""
    records, not_checked = [], []
    for mode in modes:
        for site, _ in SITES:
            try:
                with open(os.path.join(out_dir, "%s-%s.json" % (site, mode)), encoding="utf-8") as f:
                    records.append(json.load(f))
            except (OSError, ValueError):
                not_checked.append({"site": site, "mode": mode})
    install_error = ""
    try:
        with open(os.path.join(out_dir, "install-error.txt"), encoding="utf-8") as f:
            install_error = _one_line(f.read())
    except OSError:
        pass
    summary = {"check": "B", "decision": "PLAN D1", "date": day.isoformat(),
               "search": "London (LON) to Barcelona (BCN), one way, 1 adult, economy",
               "generated_at": utc_now("%Y-%m-%d %H:%M UTC"), "host": socket.gethostname(), "modes": list(modes),
               "sites": records, "not_checked": not_checked, "install_error": install_error}
    return summary, render_summary(summary)


def render_summary(summary: dict) -> str:
    day = datetime.date.fromisoformat(summary["date"])
    lines = ["Check B (PLAN D1): London (LON) to Barcelona (BCN), one way, %s, 1 adult, economy" % human_date(day)]
    browsers = sorted({r.get("browser") for r in summary["sites"] if r.get("browser")})
    lines.append("Checked %s on %s%s, with a fresh Chrome profile per page and no accounts."
                 % (summary["generated_at"], summary["host"], (" with " + ", ".join(browsers)) if browsers else ""))
    lines.append("")
    if summary.get("install_error"):
        lines.append("Chrome did not install: %s" % summary["install_error"])
    lines += [site_line(r) for r in summary["sites"]]
    lines += ["%s, %s: not checked (the probe stopped before it; see vm-run.log)." % (SITE_NAMES[i["site"]], i["mode"])
              for i in summary["not_checked"]]
    lines += ["", LEGEND, "Each page: <site>-<mode>.png (screenshot), .txt (visible text), .json (details)."]
    return "\n".join(lines) + "\n"


# --- the command line -------------------------------------------------------------------------------------------------
def find_chrome() -> str:
    """Google Chrome on PATH (the Linux names only, so a test never reaches a desktop Chrome by accident)."""
    for name in ("google-chrome", "google-chrome-stable"):
        path = shutil.which(name)
        if path:
            return path
    return "google-chrome"  # not installed: starting it fails, and each page is recorded as an error


def _date(text: str) -> datetime.date:
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", text or ""):
        raise argparse.ArgumentTypeError("%r is not a day like 2026-11-08" % text)
    try:
        return datetime.date.fromisoformat(text)
    except ValueError:
        raise argparse.ArgumentTypeError("%r is not a real day" % text) from None


def _choices(allowed):
    def parse(text: str) -> list:
        items = [part.strip() for part in (text or "").split(",") if part.strip()]
        if not items or any(item not in allowed for item in items):
            raise argparse.ArgumentTypeError("pick from %s, comma-separated" % ", ".join(allowed))
        return items
    return parse


def _seconds(text: str) -> float:
    try:
        value = float(text)
    except ValueError:
        raise argparse.ArgumentTypeError("%r is not a number of seconds" % text) from None
    if not value >= 0:
        raise argparse.ArgumentTypeError("seconds cannot be negative")
    return value


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="check_b_probe.py", description="check B's browser probe (PLAN D1).")
    sub = parser.add_subparsers(dest="command", required=True)
    run = sub.add_parser("run", help="load the search on each site in a fresh Chrome and record what it showed")
    run.add_argument("--date", type=_date, required=True, help="the flight date, YYYY-MM-DD")
    run.add_argument("--out", required=True, help="the folder for the results")
    run.add_argument("--mode", choices=MODES, default="headless", help="headless (default) or headed (needs a display)")
    run.add_argument("--sites", type=_choices([s for s, _ in SITES]), default=[s for s, _ in SITES])
    run.add_argument("--chrome", default="", help="the Chrome to run (default: google-chrome on PATH)")
    run.add_argument("--min-wait", type=_seconds, default=DEFAULT_TIMING.min_wait)
    run.add_argument("--poll", type=_seconds, default=DEFAULT_TIMING.poll)
    run.add_argument("--max-wait", type=_seconds, default=DEFAULT_TIMING.max_wait)
    run.add_argument("--site-timeout", type=_seconds, default=DEFAULT_TIMING.site_timeout)
    summ = sub.add_parser("summarize", help="write summary.txt and summary.json from the per-page files")
    summ.add_argument("--date", type=_date, required=True)
    summ.add_argument("--out", required=True)
    summ.add_argument("--modes", type=_choices(MODES), default=["headless"])
    urls = sub.add_parser("urls", help="print the two search URLs")
    urls.add_argument("--date", type=_date, required=True)
    return parser


def main(argv=None) -> int:
    args = build_parser().parse_args(argv)
    if args.command == "urls":
        for site, url in search_urls(args.date).items():
            print("%s %s" % (site, url))
        return 0
    os.makedirs(args.out, exist_ok=True)
    if args.command == "summarize":
        summary, text = summarize(args.out, args.date, args.modes)
        with open(os.path.join(args.out, "summary.json"), "w", encoding="utf-8") as f:
            json.dump(summary, f, indent=2, ensure_ascii=False)
            f.write("\n")
        with open(os.path.join(args.out, "summary.txt"), "w", encoding="utf-8") as f:
            f.write(text)
        sys.stdout.write(text)
        return 0
    urls_by_site = search_urls(args.date)
    chrome = args.chrome or find_chrome()
    timing = Timing(args.min_wait, args.poll, args.max_wait, args.site_timeout)
    for site in args.sites:
        print(site_line(probe_site(site, urls_by_site[site], args.mode, args.out, chrome, timing)), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
