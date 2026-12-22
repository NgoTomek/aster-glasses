#!/usr/bin/env python3
"""Hermetic checks for check B (docs/cloud-jarvis/PLAN.md decision D1): check-b.sh, check-b-vm.sh, check_b_probe.py.

check-b.sh makes a real (paid) VM, so nothing here may reach Google Cloud, a website or the internet, or change this
Mac outside a temp folder:

- the scripts run under macOS /bin/bash 3.2 with an environment of only PATH=<stub dir>:/usr/bin:/bin, a temporary
  HOME, an empty CLOUDSDK_CONFIG, TMPDIR and LC_ALL. Stubs named gcloud, curl, ssh, sudo, python3, open and more sit
  first on that PATH; each logs its arguments and exits 97. The scripts call every tool by bare name, so the real
  ones (this Mac's signed-in gcloud among them) are never reached;
- a test that needs a working tool swaps its stub for a fake that only touches the temp folder: a stateful gcloud
  (VMs, IAP SSH and scp into a fake VM folder), sleep, sudo, curl, timeout and xvfb-run, and a google-chrome that
  answers the DevTools protocol on fds 3 and 4 the way Chrome does with --remote-debugging-pipe;
- the probe's pure parts (the URLs, prices, challenge and cookie pages, the verdict and the summary) are tested
  directly, and its two in-page scripts run under node (no network) against small fixed pages in a DOM stand-in.

Nothing skips: a missing shellcheck or node fails its tests. One opt-in class (ASTER_CHECK_B_REAL_CHROME=1) drives this
Mac's own Chrome, against local file:// pages only; without that setting it is not collected at all.

Run from aster-ios:  python3 -m unittest machine/tests/test_check_b.py
"""

from __future__ import annotations

import ast
import base64
import datetime
import importlib.util
import json
import os
import re
import shlex
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import zlib
from html.parser import HTMLParser
from pathlib import Path

HERE = Path(__file__).resolve().parent
MACHINE = HERE.parent
SETUP = MACHINE / "setup"
MAC_SCRIPT = SETUP / "check-b.sh"
VM_SCRIPT = SETUP / "check-b-vm.sh"
PROBE = SETUP / "check_b_probe.py"
README = SETUP / "README.md"
BASH = "/bin/bash"  # macOS ships bash 3.2 there: the founder's Mac runs check-b.sh with it

ASTER_PROJECT = "your-aster-project"
TEST_PROJECT = "aster-machine-20261024-ab12"
REGION, ZONE = "europe-west2", "europe-west2-b"
REMOTE_DIR = "/tmp/aster-check-b"
TODAY = datetime.date.today()
FUTURE = (TODAY + datetime.timedelta(days=20)).isoformat()  # a --date that is valid whenever the suite runs
VM_NAME_RE = r"^aster-check-b-\d{8}-\d{6}-[0-9a-f]{4}$"  # UTC stamp plus a random suffix: one run, one name
# Short waits for the probe against the fake Chrome (the real defaults wait seconds for a page to settle).
FAST = ("--min-wait", "0.05", "--poll", "0.02", "--max-wait", "3", "--site-timeout", "15")

# Tools a dry run, a refusal or the Mac half must never reach. Each stub logs its arguments and exits 97.
FORBIDDEN_TOOLS = (
    "gcloud", "gsutil", "bq", "curl", "wget", "ssh", "scp", "sftp", "nc", "sudo", "su", "apt-get", "apt", "dpkg",
    "gpg", "install", "python", "python3", "pip", "pip3", "sleep", "timeout", "open", "osascript", "google-chrome",
    "google-chrome-stable", "chromium", "xvfb-run", "Xvfb",
)

# The handoff's secret scan (docs/next/MAC_MINI_HANDOFF.md, "The secret scan"), the same alternatives.
SECRET_SCAN = re.compile(r"sk-[A-Za-z0-9_-]{20,}|sk-ant-[A-Za-z0-9_-]{10,}|AIza[0-9A-Za-z_-]{30,}"
                         r"|-----BEGIN [A-Z ]*PRIVATE KEY|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{20,}"
                         r"|AKIA[0-9A-Z]{16}|xai-[A-Za-z0-9]{20,}|gsk_[A-Za-z0-9]{20,}")

FORBIDDEN_STUB = """#!/bin/bash
{{ printf 'FORBIDDEN %s' {name}; for a in "$@"; do printf ' %s' "$a"; done; printf '\\n'; }} >> {log}
exit 97
"""


def tiny_png() -> bytes:
    """A real 1x1 PNG, for the fake Chrome's screenshots."""
    def chunk(kind: bytes, data: bytes) -> bytes:
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)
    header = struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(b"\x00\xff\xff\xff"))
            + chunk(b"IEND", b""))


PNG = tiny_png()

# A Google Cloud stand-in for check-b.sh: VMs live in gcloud-state.json, IAP SSH and scp work on a fake VM folder
# (vmfs/<vm>/...), and every call is logged as a JSON list. gcloud-fake.json says what fails. Nothing leaves the folder.
# The two long SSH steps (the wait for SSH, `ready_sleep`; the VM half, `run_sleep`) write their PID to ready-pid or
# run-pid, and a SIGTERM to them is logged (["stopped", "ready"|"run"]) before they end with status 143.
FAKE_GCLOUD = r'''
import json, os, re, shutil, signal, sys, time
HERE = os.path.dirname(os.path.abspath(__file__))
CFG = json.load(open(os.path.join(HERE, "gcloud-fake.json")))
STATE_PATH = os.path.join(HERE, "gcloud-state.json")
VMFS = os.path.join(HERE, "vmfs")
DEFAULT_SUMMARY = (
    "Check B (PLAN D1): London (LON) to Barcelona (BCN), one way\n"
    "Google Flights, headless: results. 4 prices on the page (4 different, lowest \u00a338).\n"
    "Skyscanner, headless: challenge page (press & hold). No prices on the page.\n")
args = sys.argv[1:]
with open(os.path.join(HERE, "calls.log"), "a") as log:
    log.write(json.dumps(["gcloud"] + args) + "\n")
with open(os.path.join(HERE, "gcloud-env.log"), "a") as log:
    log.write(json.dumps({"prompts_off": os.environ.get("CLOUDSDK_CORE_DISABLE_PROMPTS")}) + "\n")
if os.path.exists(STATE_PATH):
    state = json.load(open(STATE_PATH))
else:
    state = {"instances": CFG.get("instances", {}), "counts": {}}
def save():
    with open(STATE_PATH, "w") as f:
        json.dump(state, f)
def count(key):
    state["counts"][key] = state["counts"].get(key, 0) + 1
    save()
    return state["counts"][key]
pos = [a for a in args if not a.startswith("--")]
flags = {}
for a in args:
    if a.startswith("--"):
        k, _, v = a[2:].partition("=")
        flags[k] = v
project = flags.get("project", "")
def err(text, rc=1):
    sys.stderr.write("ERROR: (gcloud.%s) %s\n" % (".".join(pos[:3]), text))
    sys.exit(rc)
def missing(kind, name):
    err("Could not fetch resource:\n - The resource 'projects/%s/%s/%s' was not found" % (project, kind, name))
def vm_dir(name):
    return os.path.join(VMFS, name)

def describe_error(piece):
    if piece in CFG.get("describe_errors", {}):
        err(CFG["describe_errors"][piece])

def stoppable(step):
    """A long step: a SIGTERM is logged, then it ends (143). Its PID goes to <step>-pid once the handler is in place."""
    def stop(signum, frame):
        with open(os.path.join(HERE, "calls.log"), "a") as log:
            log.write(json.dumps(["stopped", step]) + "\n")
        os._exit(143)
    signal.signal(signal.SIGTERM, stop)
    with open(os.path.join(HERE, step + "-pid"), "w") as f:
        f.write(str(os.getpid()))

if pos[:2] == ["config", "get-value"]:
    if CFG.get("account"):
        print(CFG["account"])
    else:
        sys.stderr.write("(unset)\n")
elif pos[:4] == ["compute", "networks", "subnets", "describe"]:
    describe_error("subnet")
    if "subnet" in CFG.get("missing", []):
        missing("regions/europe-west2/subnetworks", pos[4])
    print(pos[4])
elif pos[:4] == ["compute", "routers", "nats", "describe"]:
    describe_error("nat")
    if "nat" in CFG.get("missing", []):
        missing("regions/europe-west2/routers/aster-nat-router", pos[4])
    print(pos[4])
elif pos[:3] == ["compute", "firewall-rules", "describe"]:
    describe_error("firewall")
    if "firewall" in CFG.get("missing", []):
        missing("global/firewalls", pos[3])
    print(pos[3])
elif pos[:3] == ["compute", "instances", "list"]:
    if CFG.get("list_fails") or count("list") >= CFG.get("list_fail_from", 10 ** 6):
        err("Internal error. Please try again.")
    filt, fmt = flags.get("filter", ""), flags.get("format", "")
    for name, vm in sorted(state["instances"].items()):
        if not CFG.get("ignore_filter"):
            if filt.startswith("labels.role="):
                if vm.get("labels", {}).get("role") != filt.split("=", 1)[1]:
                    continue
            elif filt.startswith("name="):
                if name != filt.split("=", 1)[1]:
                    continue
            else:
                err("fake gcloud: unexpected filter %r" % filt, 97)
        print("%s\t%s" % (name, vm["zone"]) if "zone.basename()" in fmt else name)
elif pos[:3] == ["compute", "instances", "create"]:
    name, model = pos[3], flags.get("provisioning-model", "STANDARD")
    if model == "SPOT" and CFG.get("spot_fails"):
        err("The zone 'projects/%s/zones/%s' does not have enough resources available to fulfill the request.  "
            "'(resource type:compute)'." % (project, flags.get("zone")))
    if model == "STANDARD" and CFG.get("standard_fails"):
        err("Quota 'CPUS' exceeded.  Limit: 0.0 in region europe-west2.")
    labels = dict(p.split("=", 1) for p in flags.get("labels", "").split(",") if "=" in p)
    state["instances"][name] = {"zone": flags.get("zone", ""), "labels": labels, "model": model}
    save()
    if CFG.get("create_errors_after_creating"):
        err("Operation timed out (the VM may still be created).")
    print("Created [https://www.googleapis.com/compute/v1/projects/%s/zones/%s/instances/%s]."
          % (project, flags.get("zone"), name))
elif pos[:3] == ["compute", "instances", "delete"]:
    name = pos[3]
    if name not in state["instances"]:
        missing("zones/%s/instances" % flags.get("zone"), name)
    if count("delete:" + name) <= CFG.get("delete_failures", 0):
        err("Internal error. Please try again.")
    if CFG.get("delete_sleep"):
        with open(os.path.join(HERE, "delete-started"), "w") as f:
            f.write(name)
        time.sleep(CFG["delete_sleep"])
    state = json.load(open(STATE_PATH)) if os.path.exists(STATE_PATH) else state
    del state["instances"][name]
    save()
    print("Deleted [%s]." % name)
elif pos[:2] == ["compute", "ssh"]:
    name, command = pos[2], flags.get("command", "")
    if name not in state["instances"]:
        err("Could not fetch resource: instance %s was not found" % name)
    if "echo ready" in command:
        if CFG.get("ready_sleep"):  # an IAP connection that takes its time
            stoppable("ready")
            time.sleep(CFG["ready_sleep"])
        if count("ready") <= CFG.get("ssh_failures", 0):
            err("Error while connecting [4003: 'failed to connect to backend'].", 255)
        os.makedirs(os.path.join(vm_dir(name), "tmp", "aster-check-b"), exist_ok=True)
        print("ready")
    elif "check-b-vm.sh" in command:
        remote = os.path.join(vm_dir(name), "tmp", "aster-check-b")
        for need in ("check-b-vm.sh", "check_b_probe.py"):
            if not os.path.exists(os.path.join(remote, need)):
                err("bash: /tmp/aster-check-b/%s: No such file or directory" % need, 127)
        out = re.search(r"--out (\S+)", command).group(1)
        stoppable("run")
        with open(os.path.join(HERE, "run-started"), "w") as f:
            f.write(command)
        print("== check B on %s" % name)
        sys.stdout.flush()
        time.sleep(CFG.get("run_sleep", 0))
        if CFG.get("run_writes_results", True):
            results = vm_dir(name) + out
            os.makedirs(results, exist_ok=True)
            if CFG.get("run_writes_summary", True):
                with open(os.path.join(results, "summary.txt"), "w", encoding="utf-8") as f:
                    f.write(CFG.get("summary", DEFAULT_SUMMARY))
            with open(os.path.join(results, "google-flights-headless.png"), "wb") as f:
                f.write(b"\x89PNG\r\n\x1a\nsynthetic")
            with open(os.path.join(results, "google-flights-headless.json"), "w") as f:
                f.write("{}")
        print("== done")
        sys.exit(CFG.get("run_rc", 0))
    else:
        err("fake gcloud: unexpected ssh command %r" % command, 97)
elif pos[:2] == ["compute", "scp"]:
    srcs, dest = pos[2:-1], pos[-1]
    if ":" in dest:
        if CFG.get("scp_up_fails"):
            err("scp: /tmp/aster-check-b/: Permission denied")
        name, _, path = dest.partition(":")
        if name not in state["instances"]:
            err("Could not fetch resource: instance %s was not found" % name)
        os.makedirs(vm_dir(name) + path, exist_ok=True)
        for src in srcs:
            shutil.copy(src, vm_dir(name) + path)
    else:
        if CFG.get("scp_down_fails"):
            err("scp: /tmp/aster-check-b/results: No such file or directory")
        for src in srcs:
            name, _, path = src.partition(":")
            if not os.path.isdir(vm_dir(name) + path):
                err("scp: %s: No such file or directory" % path)
            target = os.path.join(dest, os.path.basename(path.rstrip("/")))
            if CFG.get("scp_down_partial"):  # the connection drops after the first file
                os.makedirs(target, exist_ok=True)
                first = sorted(os.listdir(vm_dir(name) + path))[0]
                shutil.copy(os.path.join(vm_dir(name) + path, first), target)
                err("Connection to tunnel.cloudproxy.app closed: websocket closed unexpectedly", 255)
            shutil.copytree(vm_dir(name) + path, target)
else:
    err("fake gcloud: unexpected call", 97)
'''

# sleep: logs, and returns at once, except that a wait under a second (check-b.sh's looks for a stopped step to end)
# really sleeps, so a stopped step gets the time to end it would get on the Mac.
FAKE_SLEEP = r'''
import json, os, sys, time
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "calls.log"), "a") as f:
    f.write(json.dumps(["sleep"] + sys.argv[1:]) + "\n")
if len(sys.argv) == 2 and float(sys.argv[1]) < 1:
    time.sleep(float(sys.argv[1]))
'''

# sudo for the VM half: logs, runs nothing, and "installs" the fake Chrome when apt-get installs google-chrome-stable.
FAKE_SUDO = r'''
import json, os, shutil, sys
HERE = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
entry = ["sudo"] + args
if "tee" in args:
    entry.append("<<stdin:" + sys.stdin.read() + ">>")
with open(os.path.join(HERE, "calls.log"), "a") as f:
    f.write(json.dumps(entry) + "\n")
cfg_path = os.path.join(HERE, "sudo-fake.json")
cfg = json.load(open(cfg_path)) if os.path.exists(cfg_path) else {}
if args[:1] != ["-n"]:
    sys.exit(97)  # sudo must never wait for a password
if "apt-get" in args:
    count_path = os.path.join(HERE, "apt-count")
    n = int(open(count_path).read()) + 1 if os.path.exists(count_path) else 1
    open(count_path, "w").write(str(n))
    if n <= cfg.get("apt_failures", 0):
        sys.stderr.write("E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 612 (unattended-upgr)\n")
        sys.exit(100)
if "apt-get" in args and "install" in args and "google-chrome-stable" in args:
    if cfg.get("chrome_install_fails"):
        sys.stderr.write("E: Unable to locate package google-chrome-stable\n")
        sys.exit(100)
    shutil.copy(os.path.join(HERE, "chrome-template"), os.path.join(HERE, "google-chrome"))
    os.chmod(os.path.join(HERE, "google-chrome"), 0o755)
    print("Setting up google-chrome-stable (141.0.7390.54-1) ...")
'''

FAKE_CURL = r'''
import json, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
with open(os.path.join(HERE, "calls.log"), "a") as f:
    f.write(json.dumps(["curl"] + args) + "\n")
if "-o" not in args:
    sys.exit(97)
with open(args[args.index("-o") + 1], "w") as f:
    f.write("synthetic signing key\n")
'''

FAKE_TIMEOUT = r'''
import json, os, sys
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "calls.log"), "a") as f:
    f.write(json.dumps(["timeout"] + sys.argv[1:]) + "\n")
os.execvp(sys.argv[2], sys.argv[2:])
'''

FAKE_XVFB_RUN = r'''
import json, os, sys
args = sys.argv[1:]
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "calls.log"), "a") as f:
    f.write(json.dumps(["xvfb-run"] + args) + "\n")
while args and args[0].startswith("-"):
    args = args[2:] if args[0] in ("-s", "--server-args", "-n", "--server-num") else args[1:]
os.execvp(args[0], args)
'''

FAKE_ID_ROOT = """#!/bin/bash
if [ "${1:-}" = "-u" ]; then echo 0; else /usr/bin/id "$@"; fi
"""

# google-chrome for the probe: it answers the DevTools protocol on fd 3 (commands in) and fd 4 (replies out), each
# message a JSON text ending in a NUL byte, as Chrome does with --remote-debugging-pipe. FAKE_CHROME_CONFIG names its
# script: the pages it "loads" (a timeline per site), the screenshot, and how it misbehaves (crash, hang, fragment).
FAKE_CHROME = r'''
import json, os, sys, time
cfg = json.load(open(os.environ["FAKE_CHROME_CONFIG"]))
args = sys.argv[1:]
def note(entry):
    with open(cfg["log"], "a") as f:
        f.write(json.dumps(entry) + "\n")
if args == ["--version"]:
    print("Google Chrome 141.0.7390.54")
    sys.exit(0)
note({"argv": args})
profile = next((a.split("=", 1)[1] for a in args if a.startswith("--user-data-dir=")), "")
if profile:
    with open(os.path.join(profile, "Local State"), "w") as f:
        f.write("{}")
behaviour = cfg.get("behaviour", "normal")
if behaviour == "crash":
    sys.exit(3)
headless = "--headless=new" in args
pages = cfg.get("pages", {})
site, nav_at, clicked_at, evals = None, None, None, 0

def current():
    page = pages.get(site, {})
    if clicked_at is not None and page.get("after_click"):
        timeline, since = page["after_click"], clicked_at
    else:
        timeline, since = page.get("timeline", [{"at": 0, "title": "", "href": "about:blank", "text": ""}]), nav_at
    elapsed = time.monotonic() - (since if since is not None else time.monotonic())
    chosen = timeline[0]
    for entry in timeline:
        if entry.get("at", 0) <= elapsed:
            chosen = entry
    return {"title": chosen.get("title", ""), "href": chosen.get("href", ""), "text": chosen.get("text", "")}

def send(obj):
    data = json.dumps(obj).encode("utf-8") + b"\0"
    step = 7 if behaviour == "fragment" else len(data)
    for i in range(0, len(data), step):
        os.write(4, data[i:i + step])

buf = b""
while True:
    try:
        chunk = os.read(3, 65536)
    except OSError:
        break
    if not chunk:
        break
    buf += chunk
    while b"\0" in buf:
        raw, buf = buf.split(b"\0", 1)
        msg = json.loads(raw.decode("utf-8"))
        method = msg.get("method")
        note({"method": method, "session": msg.get("sessionId"), "params": msg.get("params", {})})
        if behaviour == "hang":
            continue
        if behaviour == "fragment":
            send({"method": "Inspector.targetReloadedAfterCrash", "params": {}})  # an event the probe must skip
        reply = {"id": msg["id"], "result": {}}
        if "sessionId" in msg:
            reply["sessionId"] = msg["sessionId"]
        if method == "Browser.getVersion":
            product = ("HeadlessChrome" if headless else "Chrome") + "/141.0.7390.54"
            reply["result"] = {"protocolVersion": "1.3", "product": product,
                               "userAgent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) "
                                            "%s Safari/537.36" % product}
        elif method == "Target.createTarget":
            reply["result"] = {"targetId": "TARGET-1"}
        elif method == "Target.attachToTarget":
            send({"method": "Target.attachedToTarget",
                  "params": {"sessionId": "SESSION-1", "targetInfo": {"targetId": "TARGET-1", "type": "page"},
                             "waitingForDebugger": False}})
            reply["result"] = {"sessionId": "SESSION-1"}
        elif method == "Page.navigate":
            url = msg["params"]["url"]
            site = "google-flights" if "google." in url else ("skyscanner" if "skyscanner" in url else "other")
            nav_at = time.monotonic()
            reply["result"] = {"frameId": "FRAME-1", "loaderId": "LOADER-1"}
            if cfg.get("nav_error"):
                reply["result"]["errorText"] = cfg["nav_error"]
        elif method == "Runtime.evaluate":
            expr = msg["params"].get("expression", "")
            if expr.startswith("/*check-b:state*/"):
                evals += 1
                if evals <= cfg.get("eval_errors", 0):
                    reply = {"id": msg["id"], "sessionId": msg.get("sessionId"),
                             "error": {"code": -32000, "message": "Execution context was destroyed."}}
                else:
                    reply["result"] = {"result": {"type": "object", "value": current()}}
            elif expr.startswith("/*check-b:consent*/"):
                label = pages.get(site, {}).get("consent_button", "")
                first = bool(label) and clicked_at is None
                if first:
                    clicked_at = time.monotonic()
                reply["result"] = {"result": {"type": "string", "value": label if first else ""}}
            else:
                reply = {"id": msg["id"], "error": {"code": -32000, "message": "unexpected expression"}}
        elif method == "Page.captureScreenshot":
            reply["result"] = {"data": cfg["png_b64"]}
        elif method == "Browser.close":
            send(reply)
            sys.exit(0)
        else:
            reply = {"id": msg["id"], "error": {"code": -32601, "message": "'%s' wasn't found" % method}}
        send(reply)
'''

GF_RESULTS = ("London to Barcelona\nOne way \u00b7 1 adult \u00b7 Economy\nBest departing flights\n"
              "07:10 \u2013 10:20 Ryanair STN\u2013BCN Nonstop \u00a338\n"
              "08:05 \u2013 11:15 Vueling LGW\u2013BCN Nonstop \u00a352\n"
              "09:40 \u2013 12:55 British Airways LHR\u2013BCN Nonstop \u00a396\n"
              "11:30 \u2013 14:45 easyJet LTN\u2013BCN Nonstop \u00a345\n")
SKY_RESULTS = ("London to Barcelona \u00b7 1 adult \u00b7 Economy\nCheapest \u00a341\nBest \u00a352\nFastest \u00a396\n"
               "Ryanair \u00a341\nVueling \u00a352\nBritish Airways \u00a396\n")
GF_TITLE, GF_URL = "London to Barcelona | Google Flights", "https://www.google.com/travel/flights/search?tfs=synthetic"
SKY_TITLE = "Cheap flights from London to Barcelona | Skyscanner"
SKY_URL = "https://www.skyscanner.net/transport/flights/lond/bcn/261108/"
RESULT_PAGES = {
    "google-flights": {"timeline": [
        {"at": 0, "title": "Google Flights", "href": "https://www.google.com/travel/flights", "text": "Loading results"},
        {"at": 0.05, "title": GF_TITLE, "href": GF_URL, "text": GF_RESULTS}]},
    "skyscanner": {"timeline": [
        {"at": 0, "title": "Skyscanner", "href": "https://www.skyscanner.net/transport/flights/lond/bcn/",
         "text": "Searching"},
        {"at": 0.05, "title": SKY_TITLE, "href": SKY_URL, "text": SKY_RESULTS}]},
}
SKY_WALL = {"timeline": [{"at": 0, "title": "Skyscanner",
                          "href": "https://www.skyscanner.net/sttc/px/captcha-v2/index.html?url=Lw==",
                          "text": "Are you a person or a robot?\nPress & Hold to confirm you are a human (and not a bot)."}]}
GOOGLE_SORRY = {"timeline": [{"at": 0, "title": "https://www.google.com/travel/flights",
                              "href": "https://www.google.com/sorry/index?continue=https://www.google.com/travel/flights",
                              "text": "Our systems have detected unusual traffic from your computer network. This page "
                                      "checks to see if it's really you sending the requests, and not a robot."}]}
GOOGLE_CONSENT = {"timeline": [{"at": 0, "title": "Before you continue to Google",
                                "href": "https://consent.google.com/m?continue=https://www.google.com/travel/flights",
                                "text": "Before you continue to Google\nWe use cookies and data to\nReject all\nAccept all"}],
                  "consent_button": "Reject all", "after_click": RESULT_PAGES["google-flights"]["timeline"]}


def default_signals() -> None:
    """For a script a test signals: SIGINT, SIGTERM and SIGHUP as a terminal leaves them. A suite started as a
    background job of a non-interactive shell inherits SIGINT ignored, and bash cannot trap a signal ignored at its
    start, so a Ctrl-C test would otherwise pass or fail by how the suite was launched."""
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, signal.SIG_DFL)


def load_probe():
    """check_b_probe.py as a module, imported by its path (machine/setup is not a package)."""
    spec = importlib.util.spec_from_file_location("check_b_probe_under_test", PROBE)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Sandbox:
    """A temp folder with the stub tools, a HOME, an empty gcloud config and a TMPDIR."""

    def __init__(self, test: unittest.TestCase):
        self.dir = Path(tempfile.mkdtemp(prefix="aster-checkb-test-"))
        test.addCleanup(shutil.rmtree, self.dir, True)
        self.stubs = self.dir / "stubs"
        self.home = self.dir / "home"
        self.gcloud_config = self.dir / "gcloud-config"
        self.tmp = self.dir / "tmp"
        for d in (self.stubs, self.home, self.gcloud_config, self.tmp):
            d.mkdir()
        self.log = self.stubs / "calls.log"
        for name in FORBIDDEN_TOOLS:
            self.tool(name, FORBIDDEN_STUB.format(name=shlex.quote(name), log=shlex.quote(str(self.log))))

    def tool(self, name: str, text: str) -> None:
        path = self.stubs / name
        if path.exists() or path.is_symlink():
            path.unlink()
        path.write_text(text)
        path.chmod(0o755)

    def fake(self, name: str, python_source: str) -> None:
        self.tool(name, "#!%s\n%s" % (sys.executable, python_source))

    def real_python(self) -> None:
        path = self.stubs / "python3"
        path.unlink()
        path.symlink_to(sys.executable)

    def env(self, extra: dict | None = None) -> dict:
        env = {"PATH": "%s:/usr/bin:/bin" % self.stubs, "HOME": str(self.home), "CLOUDSDK_CONFIG": str(self.gcloud_config),
               "TMPDIR": str(self.tmp), "LC_ALL": "C"}
        env.update(extra or {})
        return env

    def _checked_env(self, script: Path, extra: dict | None) -> dict:
        env = self.env(extra)
        # The real gcloud (Homebrew, signed in) must be out of reach: the first gcloud on this PATH is a stand-in.
        assert "/opt/homebrew" not in env["PATH"] and "google-cloud-sdk" not in env["PATH"]
        assert shutil.which("gcloud", path=env["PATH"]) == str(self.stubs / "gcloud")
        assert Path(script).is_file(), "missing script %s" % script  # a refusal test must never pass on a missing file
        return env

    def run(self, script: Path, *args: str, extra_env: dict | None = None, timeout: int = 90,
            stdin: str | None = None) -> subprocess.CompletedProcess:
        env = self._checked_env(script, extra_env)
        return subprocess.run([BASH, str(script), *args], env=env, cwd=str(self.dir), timeout=timeout, text=True,
                              input=stdin, stdin=None if stdin is not None else subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def start(self, script: Path, *args: str, extra_env: dict | None = None) -> subprocess.Popen:
        env = self._checked_env(script, extra_env)
        return subprocess.Popen([BASH, str(script), *args], env=env, cwd=str(self.dir), text=True,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                start_new_session=True, preexec_fn=default_signals)

    def calls(self) -> list[str]:
        return self.log.read_text().splitlines() if self.log.exists() else []

    def forbidden(self) -> list[str]:
        return [c for c in self.calls() if c.startswith("FORBIDDEN ")]

    def tool_calls(self, name: str) -> list[list[str]]:
        found = []
        for line in self.calls():
            if line.startswith("["):
                entry = json.loads(line)
                if entry[0] == name:
                    found.append(entry[1:])
        return found

    def results_root(self) -> Path:
        return self.home / "Library" / "Caches" / "aster-work" / "check-b"


BASE_CLOUD = {
    "account": "founder@example.com",
    "missing": [],
    "instances": {"aster-machine": {"zone": ZONE, "labels": {"app": "aster", "role": "machine"}, "model": "STANDARD"}},
}


def give_ssh_key(sb: Sandbox, names=("google_compute_engine", "google_compute_engine.pub")) -> None:
    """Stand-ins for gcloud's SSH key files in the sandbox's HOME (synthetic text, not keys: the script only checks
    that they are there)."""
    ssh = sb.home / ".ssh"
    ssh.mkdir(mode=0o700, exist_ok=True)
    for name in names:
        (ssh / name).write_text("synthetic stand-in, not a key\n")


def fake_cloud(sb: Sandbox, ssh_key: bool = True, **cfg) -> Sandbox:
    conf = json.loads(json.dumps(BASE_CLOUD))
    conf.update(cfg)
    (sb.stubs / "gcloud-fake.json").write_text(json.dumps(conf))
    sb.fake("gcloud", FAKE_GCLOUD)
    sb.fake("sleep", FAKE_SLEEP)
    if ssh_key:
        give_ssh_key(sb)
    return sb


def gcloud_settings(sb: Sandbox) -> list[dict]:
    path = sb.stubs / "gcloud-env.log"
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []


def stop_group(proc: subprocess.Popen) -> None:
    """Cleanup for a test that started check-b.sh: whatever it left running (its children too) is killed."""
    if proc.poll() is None:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.communicate()


def final_lines(out: str, n: int = 6) -> str:
    """The last n lines with text: what the person sees last."""
    return "\n".join([line for line in out.splitlines() if line.strip()][-n:])


def printed_delete_commands(out: str) -> list[list[str]]:
    """The delete commands a warning printed for the person to run, split like a shell would."""
    return [shlex.split(m.group(1)) for m in re.finditer(r"(?m)(gcloud compute instances delete \S.*)$", out)]


def find_node() -> str | None:
    """node: on PATH, else Homebrew's, else the newest nvm one."""
    found = shutil.which("node")
    if found:
        return found
    for path in ("/opt/homebrew/bin/node", "/usr/local/bin/node"):
        if os.access(path, os.X_OK):
            return path
    nvm = sorted(Path.home().glob(".nvm/versions/node/v*/bin/node"),
                 key=lambda p: [int(x) for x in re.findall(r"\d+", p.parent.parent.name)])
    return str(nvm[-1]) if nvm else None


def cloud_instances(sb: Sandbox) -> dict:
    path = sb.stubs / "gcloud-state.json"
    if path.exists():
        return json.loads(path.read_text())["instances"]
    return json.loads((sb.stubs / "gcloud-fake.json").read_text())["instances"]


def flags_of(call: list[str]) -> dict:
    return dict(a[2:].partition("=")[::2] for a in call if a.startswith("--"))


def kind(call: list[str]) -> str:
    """What a gcloud call is for, in check-b.sh's own words."""
    pos = [a for a in call if not a.startswith("--")]
    flags = flags_of(call)
    if pos[:2] == ["config", "get-value"]:
        return "account"
    if pos[:4] == ["compute", "networks", "subnets", "describe"]:
        return "subnet"
    if pos[:4] == ["compute", "routers", "nats", "describe"]:
        return "nat"
    if pos[:3] == ["compute", "firewall-rules", "describe"]:
        return "firewall"
    if pos[:3] == ["compute", "instances", "list"]:
        return "verify" if flags.get("filter", "").startswith("name=") else "list"
    if pos[:3] == ["compute", "instances", "create"]:
        return "create"
    if pos[:3] == ["compute", "instances", "delete"]:
        return "delete"
    if pos[:2] == ["compute", "ssh"]:
        command = flags.get("command", "")
        return "ready" if "echo ready" in command else ("run" if "check-b-vm.sh" in command else "ssh?")
    if pos[:2] == ["compute", "scp"]:
        return "upload" if ":" in pos[-1] else "download"
    return "other"


def dry_run_commands(output: str, tool: str = "gcloud") -> list[list[str]]:
    """The commands a dry run printed ('[dry-run] <tool> ...' lines), split like a shell would, without the tool."""
    cmds = []
    for line in output.splitlines():
        if line.startswith("[dry-run] %s " % tool):
            cmds.append(shlex.split(line[len("[dry-run] "):])[1:])
    return cmds


DESIGNED_CREATE_FLAGS = (
    "--machine-type=e2-standard-2", "--subnet=aster-subnet", "--no-address", "--image-family=debian-12",
    "--image-project=debian-cloud", "--boot-disk-size=20GB", "--boot-disk-type=pd-balanced", "--tags=aster-machine",
    "--no-service-account", "--no-scopes", "--shielded-secure-boot", "--shielded-vtpm",
    "--shielded-integrity-monitoring", "--metadata=enable-oslogin=TRUE,block-project-ssh-keys=TRUE",
    "--labels=app=aster,role=check-b", "--instance-termination-action=DELETE", "--max-run-duration=45m",
    "--maintenance-policy=TERMINATE", "--project=%s" % TEST_PROJECT,
)


def assert_designed_create(test: unittest.TestCase, call: list[str], model: str = "SPOT", zone: str = ZONE) -> None:
    test.assertEqual(call[:3], ["compute", "instances", "create"])
    test.assertRegex(call[3], VM_NAME_RE)
    for flag in DESIGNED_CREATE_FLAGS + ("--zone=%s" % zone, "--provisioning-model=%s" % model):
        test.assertIn(flag, call)
    joined = " ".join(call)
    for absent in ("--address=", "--service-account=", "--scopes=", "--network-interface"):
        test.assertNotIn(absent, joined)  # no external IP and no Google API access from the throwaway VM


# ---------------------------------------------------------------------------------------------------------------------
class StaticChecks(unittest.TestCase):
    def test_files_exist_with_the_right_first_line_and_mode(self):
        for path in (MAC_SCRIPT, VM_SCRIPT):
            self.assertTrue(path.is_file(), path)
            self.assertEqual(path.read_text().splitlines()[0], "#!/bin/bash", path.name)
            self.assertTrue(os.access(path, os.X_OK), "%s is not executable" % path.name)
        self.assertTrue(PROBE.read_text().startswith("#!/usr/bin/env python3\n"))
        self.assertTrue(README.is_file())

    def test_scripts_parse_with_bash_3_2(self):
        version = subprocess.run([BASH, "--version"], capture_output=True, text=True).stdout
        self.assertIn("version 3.2", version, "this check is meant to run under macOS /bin/bash 3.2")
        for path in (MAC_SCRIPT, VM_SCRIPT):
            r = subprocess.run([BASH, "-n", str(path)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, "%s: %s" % (path.name, r.stderr))

    def test_scripts_avoid_bash4_only_syntax(self):
        # bash -n under 3.2 misses expansions and builtins that only fail when they run.
        patterns = {
            "|& pipe": r"\|&", "coproc": r"\bcoproc\b", "case fall-through": r";;&|(?<![;&]);&",
            "case modification": r"\$\{[A-Za-z_][A-Za-z0-9_]*(,,?|\^\^?)\}", "associative array": r"declare\s+-\w*A",
            "mapfile/readarray": r"\b(mapfile|readarray)\b", "nameref": r"(local|declare)\s+-n\b",
            "transformations": r"\$\{[^}]*@[QEPAaKk]\}", "wait -n": r"\bwait\s+-n\b", "&>> redirect": r"&>>",
            "EPOCH variables": r"\$\{?EPOCH(SECONDS|REALTIME)",
        }
        for path in (MAC_SCRIPT, VM_SCRIPT):
            text = path.read_text()
            for what, pattern in patterns.items():
                self.assertIsNone(re.search(pattern, text), "%s uses %s" % (path.name, what))

    def test_shellcheck(self):
        # It fails, rather than skips, without shellcheck: the machine gate counts a skip as a failure.
        shellcheck = shutil.which("shellcheck") or next(
            (p for p in ("/opt/homebrew/bin/shellcheck", "/usr/local/bin/shellcheck") if os.access(p, os.X_OK)), None)
        self.assertTrue(shellcheck, "shellcheck is not installed: brew install shellcheck")
        for path in (MAC_SCRIPT, VM_SCRIPT):
            r = subprocess.run([shellcheck, "-s", "bash", "-S", "warning", str(path)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, "%s:\n%s" % (path.name, r.stdout))

    def test_tools_are_called_by_bare_name(self):
        # The hermetic stubs only work when no script reaches for a tool by its absolute path.
        absolute = re.compile(r"(?<![\w.-])/(?:usr/)?(?:local/)?s?bin/(gcloud|curl|wget|sudo|apt-get|apt|dpkg|gpg|"
                              r"python3?|pip3?|install|sleep|ssh|scp|timeout|google-chrome(?:-stable)?|xvfb-run)\b")
        for path in (MAC_SCRIPT, VM_SCRIPT):
            text = path.read_text()
            self.assertIsNone(absolute.search(text), "%s calls %s" % (path.name, (absolute.search(text) or [""])[0]))
            self.assertFalse("/opt/homebrew" in text or "google-cloud-sdk" in text, "%s names the SDK path" % path.name)

    def test_no_secret_and_no_tracing(self):
        for path in (MAC_SCRIPT, VM_SCRIPT, PROBE, README):
            self.assertIsNone(SECRET_SCAN.search(path.read_text()), path.name)
        for path in (MAC_SCRIPT, VM_SCRIPT):
            self.assertIsNone(re.search(r"(?m)^\s*set\s+-[a-wyz]*x|set -o xtrace", path.read_text()), path.name)

    def test_the_vm_half_never_touches_google_cloud_or_the_metadata_server(self):
        for path in (VM_SCRIPT, PROBE):
            text = path.read_text()
            for word in ("gcloud", "metadata.google.internal", "169.254.169.254", "googleapis.com"):
                self.assertNotIn(word, text, path.name)

    def test_probe_is_python_3_11_and_standard_library_only(self):
        tree = ast.parse(PROBE.read_text(), feature_version=(3, 11))  # Debian 12 on the VM has Python 3.11
        imported = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                imported.update(alias.name for alias in node.names)
            elif isinstance(node, ast.ImportFrom):
                imported.add(node.module)
        allowed = {"__future__", "argparse", "base64", "datetime", "fcntl", "json", "os", "re", "select", "shutil",
                   "socket", "subprocess", "sys", "tempfile", "time", "urllib.parse", "collections"}
        self.assertTrue(imported <= allowed, "imports outside the standard set: %s" % sorted(imported - allowed))

    def test_chrome_is_never_told_to_hide_that_it_is_automated(self):
        # PLAN §3: no CAPTCHA solving and no "stealth" tricks. A challenge page is a result, not a thing to get past.
        text = PROBE.read_text()
        for trick in ("--no-sandbox", "--disable-blink-features", "AutomationControlled", "--user-agent",
                      "excludeSwitches", "navigator.webdriver", "Network.setUserAgentOverride", "captcha solv"):
            self.assertNotIn(trick, text)

    def test_readme_lines(self):
        text = README.read_text()
        for needle in ("check-b.sh", "--project", "--dry-run", "--cleanup", "~/Library/Caches/aster-work/check-b/",
                       ASTER_PROJECT, "$0.10", "gcp-create-machine.sh", "--max-run-duration", "--allow-new-ssh-key",
                       "~/.ssh/google_compute_engine", "nothing from this check is left running"):
            self.assertIn(needle, text)

    def test_readme_real_run_notes(self):
        # What a real run leaves behind or can take, for the operator: the SSH key in their OS Login profile, what
        # enabling Compute Engine makes (and how to remove it, by hand), the SSH wait's worst case, carrying on after a
        # stop, and what the quota-project setting guards against.
        text = " ".join(README.read_text().split())  # line breaks do not matter
        for needle in (
                "OS Login profile", "no expiry",
                "gcloud compute os-login ssh-keys list --project=<machine project>",
                "gcloud compute os-login ssh-keys remove --key-file=$HOME/.ssh/google_compute_engine.pub "
                "--project=<machine project>",
                "default compute service account", "roles/editor", "default-allow-ssh",
                "gcloud compute firewall-rules delete default-allow-internal default-allow-ssh default-allow-rdp "
                "default-allow-icmp --project=<machine project>",
                "gcloud compute networks delete default --project=<machine project>",
                "gcloud projects remove-iam-policy-binding <machine project>", "no script runs them",
                "4-9 minutes", "--project <id> --yes", "CLOUDSDK_BILLING_QUOTA_PROJECT=LEGACY", "a guard",
                "Ctrl-C, SIGTERM or SIGHUP"):
            self.assertIn(needle, text)


# ---------------------------------------------------------------------------------------------------------------------
class ProbePureParts(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.p = load_probe()

    def test_search_urls_are_the_fixed_search(self):
        urls = self.p.search_urls(datetime.date(2026, 11, 8))
        self.assertEqual(urls["google-flights"], "https://www.google.com/travel/flights?q=Flights%20to%20BCN%20from%20"
                                                 "LON%20on%202026-11-08%20oneway&curr=GBP&hl=en-GB&gl=GB")
        self.assertEqual(urls["skyscanner"], "https://www.skyscanner.net/transport/flights/lond/bcn/261108/"
                                             "?adultsv2=1&cabinclass=economy&rtn=0&preferdirects=false")
        self.assertEqual(list(urls), ["google-flights", "skyscanner"])

    def test_find_prices(self):
        text = "From \u00a338 \u00b7 \u00a31,204 return \u00b7 \u00a3 52 \u00b7 \u00a399.50 \u00b7 45 GBP \u00b7 \u20ac30 \u00b7 \u00a3\u00a061 \u00b7 \u00a32345"
        self.assertEqual(self.p.find_prices(text),
                         ["\u00a338", "\u00a31,204", "\u00a352", "\u00a399.50", "\u00a361", "\u00a32345"])
        self.assertEqual(self.p.price_value("\u00a31,204"), 1204.0)
        self.assertEqual(self.p.find_prices(""), [])
        self.assertEqual(len(self.p.find_prices(GF_RESULTS)), 4)

    def test_challenge_markers_for_known_walls_and_none_for_results(self):
        sorry = GOOGLE_SORRY["timeline"][0]
        markers = self.p.challenge_markers(sorry["title"], sorry["href"], sorry["text"])
        for marker in ("unusual traffic from your computer network", "not a robot", "address: google.com/sorry"):
            self.assertIn(marker, markers)
        wall = SKY_WALL["timeline"][0]
        self.assertIn("press & hold", self.p.challenge_markers(wall["title"], wall["href"], wall["text"]))
        self.assertTrue(self.p.challenge_markers("Just a moment...", "https://example.test/",
                                                 "Checking if the site connection is secure"))
        self.assertTrue(self.p.challenge_markers("Access Denied", "https://www.skyscanner.net/",
                                                 "You don't have permission to access this page."))
        self.assertTrue(self.p.challenge_markers("Skyscanner", "https://geo.captcha-delivery.com/captcha/?x=1", ""))
        self.assertEqual(self.p.challenge_markers(GF_TITLE, GF_URL, GF_RESULTS), [])
        self.assertEqual(self.p.challenge_markers(SKY_TITLE, SKY_URL, SKY_RESULTS), [])

    def test_cookie_page_detection(self):
        consent = GOOGLE_CONSENT["timeline"][0]
        self.assertTrue(self.p.looks_like_consent(consent["title"], consent["href"], consent["text"]))
        self.assertTrue(self.p.looks_like_consent("Google", "https://www.google.com/travel/flights",
                                                  "Before you continue to Google\nReject all"))
        self.assertFalse(self.p.looks_like_consent(GF_TITLE, GF_URL, GF_RESULTS))

    def test_classify(self):
        c = self.p.classify
        self.assertEqual(c(4, [], False, ""), "results")
        self.assertEqual(c(0, ["press & hold"], False, ""), "challenge")
        self.assertEqual(c(9, ["access denied"], False, ""), "challenge")
        self.assertEqual(c(0, [], True, ""), "consent")
        self.assertEqual(c(0, [], False, "Chrome exited"), "error")
        self.assertEqual(c(0, [], True, "Chrome exited"), "error")
        self.assertEqual(c(0, [], False, ""), "no-fares")
        self.assertEqual(c(2, [], False, ""), "no-fares")
        self.assertEqual(c(5, [], False, "Chrome did not answer"), "results")  # the fares were read before it stopped

    def test_chrome_args(self):
        args = self.p.chrome_args("/usr/bin/google-chrome", "/tmp/profile-x", "headless")
        self.assertEqual(args[0], "/usr/bin/google-chrome")
        self.assertEqual(args[-1], "about:blank")
        for flag in ("--headless=new", "--user-data-dir=/tmp/profile-x", "--no-first-run", "--no-default-browser-check",
                     "--window-size=1366,1600", "--lang=en-GB", "--remote-debugging-pipe"):
            self.assertIn(flag, args)
        headed = self.p.chrome_args("/usr/bin/google-chrome", "/tmp/profile-x", "headed")
        self.assertEqual([a for a in headed if a.startswith("--headless")], [])
        self.assertIn("--remote-debugging-pipe", headed)
        extra = self.p.chrome_args("/c", "/p", "headless", extra=("--disable-sync",))
        self.assertIn("--disable-sync", extra)
        self.assertEqual(extra[-1], "about:blank")

    def _write_records(self, folder: Path, records: list[dict]) -> None:
        for r in records:
            (folder / ("%s-%s.json" % (r["site"], r["mode"]))).write_text(json.dumps(r))

    def _record(self, site, mode="headless", verdict="results", fares=("\u00a338", "\u00a345", "\u00a352"),
                title=GF_TITLE, markers=(), error="", clicked=""):
        return {"site": site, "mode": mode, "verdict": verdict, "fare_count": len(fares),
                "distinct_fares": len(set(fares)), "fares_sample": list(fares),
                "lowest_fare": min(fares, key=lambda t: float(t[1:].replace(",", ""))) if fares else "",
                "title": title, "challenge_markers": list(markers), "error": error, "consent_clicked": clicked,
                "browser": "HeadlessChrome/141.0.7390.54", "final_url": "https://example.test/"}

    def test_summary_reads_plainly(self):
        folder = Path(tempfile.mkdtemp(prefix="aster-checkb-summary-"))
        self.addCleanup(shutil.rmtree, folder, True)
        self._write_records(folder, [
            self._record("google-flights", clicked="Reject all"),
            self._record("skyscanner", verdict="challenge", fares=(), title="Skyscanner", markers=("press & hold",)),
        ])
        day = datetime.date(2026, 11, 8)
        summary, text = self.p.summarize(str(folder), day, ["headless"])
        words = "%s %d %s %d" % (day.strftime("%a"), day.day, day.strftime("%b"), day.year)
        first = text.splitlines()[0]
        self.assertIn("London (LON) to Barcelona (BCN), one way, %s" % words, first)
        self.assertIn('Google Flights, headless: results. 3 prices on the page (3 different, lowest \u00a338). '
                      'Clicked "Reject all" on a cookie page. Title: "%s".' % GF_TITLE, text)
        self.assertIn('Skyscanner, headless: challenge page (press & hold). No prices on the page. Title: "Skyscanner".',
                      text)
        self.assertIn("challenge page = a bot wall", text)
        self.assertIn("HeadlessChrome/141.0.7390.54", text)
        self.assertIn("no accounts", text)
        self.assertEqual([s["site"] for s in summary["sites"]], ["google-flights", "skyscanner"])
        self.assertEqual(summary["date"], "2026-11-08")

    def test_summary_names_what_never_ran_and_a_failed_install(self):
        folder = Path(tempfile.mkdtemp(prefix="aster-checkb-summary-"))
        self.addCleanup(shutil.rmtree, folder, True)
        self._write_records(folder, [self._record("google-flights"), self._record("skyscanner", title=SKY_TITLE)])
        _, text = self.p.summarize(str(folder), datetime.date(2026, 11, 8), ["headless", "headed"])
        self.assertIn("Google Flights, headed: not checked", text)
        self.assertIn("Skyscanner, headed: not checked", text)
        empty = Path(tempfile.mkdtemp(prefix="aster-checkb-summary-"))
        self.addCleanup(shutil.rmtree, empty, True)
        (empty / "install-error.txt").write_text("apt-get could not install google-chrome-stable (see apt.log)\n")
        summary, text = self.p.summarize(str(empty), datetime.date(2026, 11, 8), ["headless"])
        self.assertIn("Chrome did not install: apt-get could not install google-chrome-stable (see apt.log)", text)
        self.assertIn("Google Flights, headless: not checked", text)
        self.assertEqual(summary["sites"], [])


# ---------------------------------------------------------------------------------------------------------------------
class _PageTree(HTMLParser):
    """A small HTML page as a tree of {"tag", "attrs", "children"} (text children are strings), for the DOM stand-in."""

    VOID = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr"}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.root = {"tag": "#document", "attrs": {}, "children": []}
        self.stack = [self.root]

    def _node(self, tag, attrs):
        node = {"tag": tag, "attrs": {k: ("" if v is None else v) for k, v in attrs}, "children": []}
        self.stack[-1]["children"].append(node)
        return node

    def handle_starttag(self, tag, attrs):
        node = self._node(tag, attrs)
        if tag not in self.VOID:
            self.stack.append(node)

    def handle_startendtag(self, tag, attrs):
        self._node(tag, attrs)

    def handle_endtag(self, tag):
        for i in range(len(self.stack) - 1, 0, -1):
            if self.stack[i]["tag"] == tag:
                del self.stack[i:]
                break

    def handle_data(self, data):
        self.stack[-1]["children"].append(data)


def page_tree(html: str) -> dict:
    tree = _PageTree()
    tree.feed(html)
    tree.close()
    return tree.root


# The DOM a page script sees, as far as the probe's two scripts use it: document.title, document.body (innerText, which
# leaves out script, style and noscript text, unlike textContent), location.href, querySelectorAll with tag, [attr] and
# [attr="value"] selectors (an unknown selector throws, so a changed script fails loudly), and element innerText,
# value, getAttribute and click (which records the element's id). The page is the tree page_tree() makes.
DOM_STANDIN = r'''
const vm = require("vm");
const input = JSON.parse(require("fs").readFileSync(0, "utf8"));
const clicks = [];
const HIDDEN = new Set(["head", "title", "script", "style", "noscript", "template"]);
const BLOCK = new Set(["address", "article", "aside", "blockquote", "body", "dd", "div", "dl", "dt", "fieldset",
  "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "html", "li", "main", "nav", "ol",
  "p", "pre", "section", "table", "tbody", "td", "th", "thead", "tr", "ul"]);
const SELECTOR = /^([a-z][a-z0-9]*)?(?:\[([a-z-]+)(?:="([^"]*)")?\])?$/;
class Element {
  constructor(node, parent) {
    this.localName = node.tag;
    this.tagName = node.tag.toUpperCase();
    this.attrs = node.attrs;
    this.parentNode = parent;
    this.childNodes = node.children.map((c) => (typeof c === "string" ? c : new Element(c, this)));
  }
  getAttribute(name) { return Object.prototype.hasOwnProperty.call(this.attrs, name) ? this.attrs[name] : null; }
  get value() {
    return this.localName === "input" || this.localName === "button" ? (this.getAttribute("value") || "") : undefined;
  }
  get textContent() { return this.childNodes.map((c) => (typeof c === "string" ? c : c.textContent)).join(""); }
  get innerText() {
    const parts = [];
    const render = (el) => {
      for (const c of el.childNodes) {
        if (typeof c === "string") { parts.push(c.replace(/\s+/g, " ")); continue; }
        if (HIDDEN.has(c.localName)) continue;
        if (c.localName === "br") { parts.push("\n"); continue; }
        const block = BLOCK.has(c.localName);
        if (block) parts.push("\n");
        render(c);
        if (block) parts.push("\n");
      }
    };
    render(this);
    return parts.join("").split("\n").map((l) => l.trim()).filter((l) => l).join("\n");
  }
  click() { clicks.push(this.getAttribute("id") || this.localName); }
  *walk() { for (const c of this.childNodes) if (typeof c !== "string") { yield c; yield* c.walk(); } }
  querySelectorAll(selectors) {
    const tests = selectors.split(",").map((text) => {
      const m = SELECTOR.exec(text.trim());
      if (!m || (!m[1] && !m[2])) throw new Error("the DOM stand-in does not know the selector " + JSON.stringify(text));
      return (el) => (!m[1] || el.localName === m[1])
        && (!m[2] || (m[3] === undefined ? el.getAttribute(m[2]) !== null : el.getAttribute(m[2]) === m[3]));
    });
    return [...this.walk()].filter((el) => tests.some((test) => test(el)));
  }
}
const root = new Element(input.tree, null);
const find = (name) => [...root.walk()].find((el) => el.localName === name) || null;
const title = find("title");
const document = {
  get title() { return title ? title.textContent.replace(/\s+/g, " ").trim() : ""; },
  body: find("body"),
  documentElement: find("html"),
  querySelectorAll: (selectors) => root.querySelectorAll(selectors),
};
const value = vm.runInNewContext(input.expression, { document, location: { href: input.url } }, { timeout: 5000 });
process.stdout.write(JSON.stringify({ value, clicks }));
'''


class ProbeJavaScript(unittest.TestCase):
    """The probe's two in-page scripts (STATE_JS and CONSENT_JS) as Chrome would run them, here by node against small
    fixed pages in a DOM stand-in: clicking "Accept all" instead of "Reject all", or reading no page text, fails."""

    @classmethod
    def setUpClass(cls):
        cls.p = load_probe()
        cls.node = find_node()

    def setUp(self):
        # It fails, rather than skips, without node (the backend's tests need node on this Mac too).
        self.assertTrue(self.node, "node is not installed: brew install node")
        self.tmp = tempfile.mkdtemp(prefix="aster-checkb-js-")
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def in_page(self, expression: str, html: str, url: str = "https://example.test/") -> dict:
        payload = json.dumps({"tree": page_tree(html), "url": url, "expression": expression})
        r = subprocess.run([self.node, "-e", DOM_STANDIN], input=payload, capture_output=True, text=True, timeout=30,
                           env={"PATH": "/usr/bin:/bin", "HOME": self.tmp, "TMPDIR": self.tmp}, cwd=self.tmp)
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)

    def page(self, body: str, title: str = "Before you continue to Google") -> str:
        return "<html><head><title>%s</title></head><body>%s</body></html>" % (title, body)

    def test_the_cookie_page_gets_reject_all_never_accept_all(self):
        html = self.page("<h1>Before you continue to Google</h1><p>We use cookies and data to deliver our services.</p>"
                         "<button id='accept'>Accept all</button><button id='reject'>Reject all</button>"
                         "<button id='more'>More options</button>")
        self.assertEqual(self.in_page(self.p.CONSENT_JS, html), {"value": "Reject all", "clicks": ["reject"]})

    def test_reject_is_found_on_every_kind_of_button(self):
        for body, label in (
                ("<div role='button' id='accept'>Accept all</div>"
                 "<div role='button' id='reject'><span>Reject</span> <span>all</span></div>", "Reject all"),
                ("<form><input type='submit' id='accept' value='Accept all'>"
                 "<input type='submit' id='reject' value='Reject all'></form>", "Reject all"),
                ("<input type='button' id='accept' value='Accept all'>"
                 "<input type='button' id='reject' value='Reject All'>", "Reject All"),
                ("<button id='accept' aria-label='Accept all'></button>"
                 "<button id='reject' aria-label='Reject all'></button>", "Reject all"),
                ("<button id='accept'>Accept all</button><button id='reject'>\n    Reject\n    all  </button>",
                 "Reject all"),
                ("<button id='accept'>Accept all cookies</button><button id='reject'>Necessary cookies only</button>",
                 "Necessary cookies only")):
            self.assertEqual(self.in_page(self.p.CONSENT_JS, self.page(body)), {"value": label, "clicks": ["reject"]},
                             body)

    def test_nothing_is_clicked_without_a_reject_button(self):
        for body in ("<button id='accept'>Accept all</button><button id='more'>More options</button>",
                     "<a href='#' id='reject'>Reject all</a>",  # a plain link is not one of the buttons it looks at
                     "<p id='reject'>Reject all</p>"):
            self.assertEqual(self.in_page(self.p.CONSENT_JS, self.page(body)), {"value": "", "clicks": []}, body)

    def test_the_page_state_is_the_title_the_address_and_the_visible_text(self):
        html = ("<html><head><title>London to Barcelona | Google Flights</title><style>.fare{color:red}</style>"
                "<script>window.cached = '£999';</script></head><body><h1>Best departing flights</h1><ul>"
                "<li>Ryanair 07:10 <b>£38</b></li><li>Vueling 08:05 <b>£52</b></li>"
                "<li>British Airways 09:40 <b>£96</b></li></ul><script>var hidden = '£777';</script>"
                "<noscript>£555</noscript></body></html>")
        url = "https://www.google.com/travel/flights/search?tfs=synthetic"
        out = self.in_page(self.p.STATE_JS, html, url)
        state = out["value"]
        self.assertEqual(state["title"], "London to Barcelona | Google Flights")
        self.assertEqual(state["href"], url)
        self.assertIn("Ryanair 07:10", state["text"])
        prices = self.p.find_prices(state["text"])
        self.assertEqual(prices, ["£38", "£52", "£96"])  # script and noscript text is not page text
        self.assertEqual(out["clicks"], [])
        markers = self.p.challenge_markers(state["title"], state["href"], state["text"])
        self.assertEqual(self.p.classify(len(prices), markers, False, ""), "results")

    def test_a_wall_reads_as_a_wall(self):
        html = self.page("<p>Are you a person or a robot?</p><p>Press &amp; Hold to confirm you are a human (and not a "
                         "bot).</p>", title="Skyscanner")
        state = self.in_page(self.p.STATE_JS, html, "https://www.skyscanner.net/sttc/px/captcha-v2/index.html")["value"]
        self.assertIn("press & hold", self.p.challenge_markers(state["title"], state["href"], state["text"]))

    def test_a_page_without_a_body_has_no_text(self):
        state = self.in_page(self.p.STATE_JS, "<html><head><title>Loading</title></head></html>")["value"]
        self.assertEqual(state, {"title": "Loading", "href": "https://example.test/", "text": ""})


# ---------------------------------------------------------------------------------------------------------------------
class ProbeWithFakeChrome(unittest.TestCase):
    """The probe as the VM runs it (python3 check_b_probe.py run ...), against a fake Chrome on the DevTools pipe."""

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="aster-checkb-chrome-"))
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.out = self.dir / "out"
        self.tmp = self.dir / "tmp"
        self.tmp.mkdir()
        self.chrome = self.dir / "google-chrome"
        self.chrome.write_text("#!%s\n%s" % (sys.executable, FAKE_CHROME))
        self.chrome.chmod(0o755)
        self.chrome_log = self.dir / "chrome.log"
        self.configure()

    def configure(self, **cfg):
        conf = {"log": str(self.chrome_log), "png_b64": base64.b64encode(PNG).decode(), "pages": RESULT_PAGES}
        conf.update(cfg)
        (self.dir / "chrome.json").write_text(json.dumps(conf))

    def probe(self, *args: str) -> subprocess.CompletedProcess:
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.dir), "TMPDIR": str(self.tmp), "LC_ALL": "C",
               "FAKE_CHROME_CONFIG": str(self.dir / "chrome.json")}
        return subprocess.run([sys.executable, str(PROBE), *args], env=env, capture_output=True, text=True, timeout=90)

    def run_sites(self, mode="headless", timing=FAST, sites=None, chrome=None) -> subprocess.CompletedProcess:
        args = ["run", "--date", FUTURE, "--out", str(self.out), "--mode", mode, "--chrome", str(chrome or self.chrome),
                *timing]
        if sites:
            args += ["--sites", sites]
        r = self.probe(*args)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return r

    def record(self, site: str, mode: str = "headless") -> dict:
        return json.loads((self.out / ("%s-%s.json" % (site, mode))).read_text())

    def chrome_runs(self) -> list[list[dict]]:
        """The fake Chrome's log, split into one list of entries per Chrome process."""
        runs: list[list[dict]] = []
        if self.chrome_log.exists():
            for line in self.chrome_log.read_text().splitlines():
                entry = json.loads(line)
                if "argv" in entry:
                    runs.append([])
                runs[-1].append(entry)
        return runs

    def test_results_on_both_sites_with_screenshot_text_and_details(self):
        self.run_sites()
        urls = load_probe().search_urls(datetime.date.fromisoformat(FUTURE))
        for site, title, final, lowest in (("google-flights", GF_TITLE, GF_URL, "\u00a338"),
                                           ("skyscanner", SKY_TITLE, SKY_URL, "\u00a341")):
            rec = self.record(site)
            self.assertEqual(rec["verdict"], "results", rec)
            self.assertGreaterEqual(rec["fare_count"], 4)
            self.assertEqual(rec["lowest_fare"], lowest)
            self.assertEqual(rec["title"], title)
            self.assertEqual(rec["final_url"], final)
            self.assertEqual(rec["url"], urls[site])
            self.assertEqual(rec["mode"], "headless")
            self.assertTrue(rec["browser"].startswith("HeadlessChrome/"), rec["browser"])
            self.assertIn("HeadlessChrome", rec["user_agent"])
            self.assertEqual(rec["challenge_markers"], [])
            self.assertEqual(rec["error"], "")
            self.assertTrue((self.out / rec["screenshot"]).read_bytes().startswith(b"\x89PNG\r\n\x1a\n"))
            self.assertIn("Nonstop" if site == "google-flights" else "Cheapest",
                          (self.out / rec["text_file"]).read_text(encoding="utf-8"))
        runs = self.chrome_runs()
        self.assertEqual(len(runs), 2, "one fresh Chrome per site")
        profiles = []
        for run, site in zip(runs, ("google-flights", "skyscanner")):
            argv = run[0]["argv"]
            for flag in ("--headless=new", "--remote-debugging-pipe", "--window-size=1366,1600", "--lang=en-GB",
                         "--no-first-run"):
                self.assertIn(flag, argv)
            self.assertEqual(argv[-1], "about:blank")
            profiles.append(next(a.split("=", 1)[1] for a in argv if a.startswith("--user-data-dir=")))
            methods = [e["method"] for e in run[1:]]
            for earlier, later in (("Browser.getVersion", "Target.createTarget"),
                                   ("Target.createTarget", "Target.attachToTarget"),
                                   ("Target.attachToTarget", "Page.navigate"), ("Page.navigate", "Runtime.evaluate"),
                                   ("Runtime.evaluate", "Page.captureScreenshot"),
                                   ("Page.captureScreenshot", "Browser.close")):
                self.assertLess(methods.index(earlier), methods.index(later), (site, methods))
            for e in run[1:]:
                expected = "SESSION-1" if e["method"].split(".")[0] in ("Page", "Runtime") else None
                self.assertEqual(e["session"], expected, e)
            navigate = next(e for e in run if e.get("method") == "Page.navigate")
            self.assertEqual(navigate["params"]["url"], urls[site])
        self.assertNotEqual(profiles[0], profiles[1])
        for profile in profiles:
            self.assertFalse(os.path.exists(profile), "the temporary profile %s was left behind" % profile)

    def test_it_stops_early_once_the_fares_hold_steady(self):
        start = time.monotonic()
        self.run_sites(timing=("--min-wait", "0.05", "--poll", "0.02", "--max-wait", "30", "--site-timeout", "40"))
        self.assertLess(time.monotonic() - start, 15, "the probe waited out max-wait although the fares were steady")
        self.assertEqual(self.record("google-flights")["verdict"], "results")

    def test_a_cookie_page_is_declined_then_read(self):
        self.configure(pages={"google-flights": GOOGLE_CONSENT, "skyscanner": RESULT_PAGES["skyscanner"]})
        self.run_sites(sites="google-flights")
        rec = self.record("google-flights")
        self.assertEqual(rec["verdict"], "results", rec)
        self.assertTrue(rec["consent_seen"])
        self.assertEqual(rec["consent_clicked"], "Reject all")
        clicks = [e for e in self.chrome_runs()[0] if e.get("method") == "Runtime.evaluate"
                  and e["params"]["expression"].startswith("/*check-b:consent*/")]
        self.assertEqual(len(clicks), 1)
        self.assertFalse((self.out / "skyscanner-headless.json").exists(), "--sites picks the sites")

    def test_challenge_pages_are_called_challenges(self):
        self.configure(pages={"google-flights": GOOGLE_SORRY, "skyscanner": SKY_WALL})
        start = time.monotonic()
        self.run_sites(timing=("--min-wait", "0.05", "--poll", "0.02", "--max-wait", "30", "--site-timeout", "40"))
        self.assertLess(time.monotonic() - start, 15, "a steady challenge page should end the wait")
        for site in ("google-flights", "skyscanner"):
            rec = self.record(site)
            self.assertEqual(rec["verdict"], "challenge", rec)
            self.assertTrue(rec["challenge_markers"])
            self.assertTrue((self.out / rec["screenshot"]).exists())
        self.assertIn("press & hold", self.record("skyscanner")["challenge_markers"])

    def test_split_replies_and_events_are_handled(self):
        self.configure(behaviour="fragment")
        self.run_sites()
        self.assertEqual(self.record("google-flights")["verdict"], "results")
        self.assertEqual(self.record("skyscanner")["verdict"], "results")

    def test_a_page_between_documents_is_read_again(self):
        self.configure(eval_errors=3)
        self.run_sites(sites="google-flights")
        self.assertEqual(self.record("google-flights")["verdict"], "results")

    def test_a_page_that_did_not_load_is_an_error_with_a_screenshot(self):
        error_page = {"timeline": [{"at": 0, "title": "www.google.com", "href": "chrome-error://chromewebdata/",
                                    "text": "This site can\u2019t be reached\nDNS_PROBE_FINISHED_NXDOMAIN"}]}
        self.configure(nav_error="net::ERR_NAME_NOT_RESOLVED", pages={"google-flights": error_page})
        self.run_sites(sites="google-flights")
        rec = self.record("google-flights")
        self.assertEqual(rec["verdict"], "error")
        self.assertIn("ERR_NAME_NOT_RESOLVED", rec["error"])
        self.assertTrue((self.out / rec["screenshot"]).exists())

    def test_chrome_that_exits_is_reported_quickly(self):
        self.configure(behaviour="crash")
        start = time.monotonic()
        self.run_sites()
        self.assertLess(time.monotonic() - start, 15)
        for site in ("google-flights", "skyscanner"):
            rec = self.record(site)
            self.assertEqual(rec["verdict"], "error")
            self.assertIn("exited", rec["error"])
            self.assertEqual(rec["screenshot"], "")
        self.assertEqual(list(self.out.glob("*.png")), [])

    def test_chrome_that_stops_answering_is_given_up_on_in_time(self):
        self.configure(behaviour="hang")
        start = time.monotonic()
        self.run_sites(timing=("--min-wait", "0.05", "--poll", "0.02", "--max-wait", "1", "--site-timeout", "1.5"))
        self.assertLess(time.monotonic() - start, 20)
        for site in ("google-flights", "skyscanner"):
            rec = self.record(site)
            self.assertEqual(rec["verdict"], "error")
            self.assertIn("did not answer", rec["error"])

    def test_missing_chrome_is_an_error_not_a_crash(self):
        self.run_sites(chrome=self.dir / "no-such-chrome")
        rec = self.record("google-flights")
        self.assertEqual(rec["verdict"], "error")
        self.assertIn("could not start Chrome", rec["error"])

    def test_headed_mode_has_no_headless_flag(self):
        self.run_sites(mode="headed", sites="skyscanner")
        rec = self.record("skyscanner", "headed")
        self.assertEqual(rec["mode"], "headed")
        self.assertEqual(rec["verdict"], "results")
        self.assertTrue(rec["browser"].startswith("Chrome/"))
        self.assertTrue(rec["screenshot"].endswith("-headed.png"))
        argv = self.chrome_runs()[0][0]["argv"]
        self.assertEqual([a for a in argv if a.startswith("--headless")], [])

    def test_summarize_writes_the_summary_files(self):
        self.configure(pages={"google-flights": RESULT_PAGES["google-flights"], "skyscanner": SKY_WALL})
        self.run_sites()
        r = self.probe("summarize", "--date", FUTURE, "--out", str(self.out), "--modes", "headless")
        self.assertEqual(r.returncode, 0, r.stderr)
        text = (self.out / "summary.txt").read_text(encoding="utf-8")
        self.assertEqual(r.stdout, text)
        self.assertIn("Google Flights, headless: results.", text)
        self.assertIn("Skyscanner, headless: challenge page", text)
        summary = json.loads((self.out / "summary.json").read_text())
        self.assertEqual([s["verdict"] for s in summary["sites"]], ["results", "challenge"])

    def test_urls_and_a_bad_date(self):
        r = self.probe("urls", "--date", "2026-11-08")
        self.assertEqual(r.returncode, 0)
        self.assertEqual(r.stdout.splitlines()[1],
                         "skyscanner https://www.skyscanner.net/transport/flights/lond/bcn/261108/"
                         "?adultsv2=1&cabinclass=economy&rtn=0&preferdirects=false")
        r = self.probe("run", "--date", "2026-13-40", "--out", str(self.out), "--chrome", str(self.chrome))
        self.assertEqual(r.returncode, 2)
        self.assertFalse(self.chrome_log.exists(), "Chrome was started for a bad date")


# ---------------------------------------------------------------------------------------------------------------------
class VmHalf(unittest.TestCase):
    """check-b-vm.sh with stand-ins for sudo, curl, timeout and xvfb-run, the real Python and the fake Chrome."""

    def vm_sandbox(self, chrome_installed: bool = False, **sudo_cfg) -> Sandbox:
        sb = Sandbox(self)
        sb.fake("sudo", FAKE_SUDO)
        sb.fake("curl", FAKE_CURL)
        sb.fake("timeout", FAKE_TIMEOUT)
        sb.fake("xvfb-run", FAKE_XVFB_RUN)
        sb.fake("sleep", FAKE_SLEEP)
        sb.real_python()
        (sb.stubs / "chrome-template").write_text("#!%s\n%s" % (sys.executable, FAKE_CHROME))
        if chrome_installed:
            sb.fake("google-chrome", FAKE_CHROME)
        else:
            (sb.stubs / "google-chrome").unlink()  # apt-get "installs" it
        (sb.stubs / "sudo-fake.json").write_text(json.dumps(sudo_cfg))
        conf = {"log": str(sb.dir / "chrome.log"), "png_b64": base64.b64encode(PNG).decode(), "pages": RESULT_PAGES}
        (sb.dir / "chrome.json").write_text(json.dumps(conf))
        return sb

    def run_vm(self, sb: Sandbox, mode: str = "headless") -> tuple[subprocess.CompletedProcess, Path]:
        out = sb.dir / "results"
        r = sb.run(VM_SCRIPT, "--date", FUTURE, "--mode", mode, "--out", str(out), "--", *FAST,
                   extra_env={"FAKE_CHROME_CONFIG": str(sb.dir / "chrome.json")})
        return r, out

    def sudo_lines(self, sb: Sandbox) -> list[str]:
        return [" ".join(c) for c in sb.tool_calls("sudo")]

    def assert_in_order(self, lines: list[str], needles: list[str]) -> None:
        at = -1
        for needle in needles:
            found = [i for i, line in enumerate(lines) if needle in line and i > at]
            self.assertTrue(found, "%r not found after line %d in:\n%s" % (needle, at, "\n".join(lines)))
            at = found[0]

    def test_dry_run_invokes_nothing_and_lists_every_step(self):
        sb = Sandbox(self)
        r = sb.run(VM_SCRIPT, "--dry-run", "--date", FUTURE)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(sb.calls(), [])
        out = r.stdout
        for text in ("sudo -n env DEBIAN_FRONTEND=noninteractive apt-get update",
                     "ca-certificates curl gnupg python3 fonts-liberation", "/etc/apt/keyrings/google-chrome.gpg",
                     "https://dl.google.com/linux/linux_signing_key.pub",
                     "deb [arch=amd64 signed-by=/etc/apt/keyrings/google-chrome.gpg] "
                     "https://dl.google.com/linux/chrome/deb/ stable main", "google-chrome-stable",
                     "check_b_probe.py run --date %s --mode headless --out %s/results" % (FUTURE, REMOTE_DIR),
                     "check_b_probe.py summarize --date %s --out %s/results --modes headless" % (FUTURE, REMOTE_DIR)):
            self.assertIn(text, out)
        self.assertNotIn("xvfb", out)
        self.assertIn("nothing", out.lower())
        headed = sb.run(VM_SCRIPT, "--dry-run", "--date", FUTURE, "--mode", "headed").stdout
        self.assertIn("xvfb xauth", headed)
        self.assertIn("xvfb-run -a -s '-screen 0 1366x1600x24' python3", headed)
        self.assertIn("--mode headed", headed)
        both = sb.run(VM_SCRIPT, "--dry-run", "--date", FUTURE, "--mode", "both").stdout
        self.assertLess(both.index("--mode headless --out"), both.index("--mode headed --out"))
        self.assertIn("--modes headless,headed", both)
        self.assertEqual(sb.calls(), [])

    def test_a_run_installs_chrome_then_checks_both_sites(self):
        sb = self.vm_sandbox()
        r, out = self.run_vm(sb)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(sb.forbidden(), [])
        for site in ("google-flights", "skyscanner"):
            for ext in ("png", "json", "txt"):
                self.assertTrue((out / ("%s-headless.%s" % (site, ext))).exists(), (site, ext))
            self.assertEqual(json.loads((out / ("%s-headless.json" % site)).read_text())["verdict"], "results")
        self.assertIn("Google Chrome 141", (out / "chrome-version.txt").read_text())
        summary = (out / "summary.txt").read_text(encoding="utf-8")
        self.assertIn("Google Flights, headless: results.", summary)
        self.assertIn("Skyscanner, headless: results.", summary)
        self.assertIn("Google Flights, headless: results.", r.stdout)
        lines = self.sudo_lines(sb)
        self.assertTrue(all(c[0] == "-n" for c in sb.tool_calls("sudo")), lines)
        self.assert_in_order(lines, [
            "apt-get update", "apt-get install -y -q ca-certificates curl gnupg python3 fonts-liberation",
            "install -d -m 0755 /etc/apt/keyrings", "gpg --dearmor --yes -o /etc/apt/keyrings/google-chrome.gpg",
            "chmod 0644 /etc/apt/keyrings/google-chrome.gpg",
            "tee /etc/apt/sources.list.d/google-chrome.list <<stdin:deb [arch=amd64 "
            "signed-by=/etc/apt/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main",
            "apt-get update", "apt-get install -y -q google-chrome-stable"])
        self.assertEqual([c[-1] for c in sb.tool_calls("curl")], ["https://dl.google.com/linux/linux_signing_key.pub"])
        probes = [c for c in sb.tool_calls("timeout") if "run" in c]
        self.assertEqual(len(probes), 1)
        self.assertIn("--mode headless", " ".join(probes[0]))
        self.assertTrue((out / "apt.log").exists())

    def test_headed_runs_under_a_virtual_display(self):
        sb = self.vm_sandbox()
        r, out = self.run_vm(sb, mode="headed")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("xvfb xauth", " ".join(self.sudo_lines(sb)))
        xvfb = sb.tool_calls("xvfb-run")
        self.assertEqual(len(xvfb), 1)
        self.assertEqual(xvfb[0][:3], ["-a", "-s", "-screen 0 1366x1600x24"])
        rec = json.loads((out / "skyscanner-headed.json").read_text())
        self.assertEqual(rec["mode"], "headed")
        argv = json.loads((sb.dir / "chrome.log").read_text().splitlines()[0])["argv"]
        self.assertEqual([a for a in argv if a.startswith("--headless")], [])

    def test_both_modes_check_each_site_twice(self):
        sb = self.vm_sandbox()
        r, out = self.run_vm(sb, mode="both")
        self.assertEqual(r.returncode, 0, r.stdout)
        for mode in ("headless", "headed"):
            for site in ("google-flights", "skyscanner"):
                self.assertTrue((out / ("%s-%s.json" % (site, mode))).exists(), (site, mode))
        summary = (out / "summary.txt").read_text(encoding="utf-8")
        self.assertIn("Skyscanner, headed: results.", summary)

    def test_apt_waits_for_the_lock_and_tries_again(self):
        # A fresh VM often runs its own first-boot apt jobs, so the first apt-get may find the lock held.
        sb = self.vm_sandbox(apt_failures=2)
        r, out = self.run_vm(sb)
        self.assertEqual(r.returncode, 0, r.stdout)
        apt = [c for c in sb.tool_calls("sudo") if "apt-get" in c]
        self.assertTrue(all(c[-2:] == ["-o", "DPkg::Lock::Timeout=300"] for c in apt), apt)
        self.assertEqual([" ".join(c[4:6]) for c in apt[:3]], ["update -q"] * 3)
        self.assertEqual(sb.tool_calls("sleep"), [["15"], ["15"]])
        self.assertEqual(json.loads((out / "skyscanner-headless.json").read_text())["verdict"], "results")

    def test_apt_that_keeps_failing_gives_up_after_three_tries(self):
        sb = self.vm_sandbox(apt_failures=99)
        r, out = self.run_vm(sb)
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(len([c for c in sb.tool_calls("sudo") if "apt-get" in c]), 3)
        self.assertIn("packages", (out / "install-error.txt").read_text())

    def test_chrome_already_there_is_not_installed_again(self):
        sb = self.vm_sandbox(chrome_installed=True)
        r, out = self.run_vm(sb)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertFalse([line for line in self.sudo_lines(sb) if "google-chrome-stable" in line])
        self.assertEqual(sb.tool_calls("curl"), [])
        self.assertTrue((out / "summary.txt").exists())

    def test_a_failed_chrome_install_still_leaves_a_summary(self):
        sb = self.vm_sandbox(chrome_install_fails=True)
        r, out = self.run_vm(sb)
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual([c for c in sb.tool_calls("timeout") if "run" in c], [], "the probe ran without Chrome")
        self.assertTrue((out / "install-error.txt").exists())
        summary = (out / "summary.txt").read_text(encoding="utf-8")
        self.assertIn("Chrome did not install", summary)
        self.assertIn("Unable to locate package", (out / "apt.log").read_text())
        self.assertEqual(len([c for c in sb.tool_calls("sudo") if "google-chrome-stable" in c]), 3)

    def test_it_refuses_to_run_as_root(self):
        sb = self.vm_sandbox()
        sb.tool("id", FAKE_ID_ROOT)
        r, _ = self.run_vm(sb)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("not root", r.stdout)
        self.assertEqual(sb.tool_calls("sudo"), [])

    def test_bad_arguments_stop_before_anything(self):
        sb = Sandbox(self)
        for args in ((), ("--date", "26-11-08"), ("--date", FUTURE, "--mode", "fast"), ("--date", FUTURE, "--what")):
            r = sb.run(VM_SCRIPT, *args)
            self.assertEqual(r.returncode, 2, (args, r.stdout))
        self.assertEqual(sb.calls(), [])


# ---------------------------------------------------------------------------------------------------------------------
class MacDryRun(unittest.TestCase):
    """--dry-run prints every command and invokes nothing: not gcloud, not even a describe."""

    def dry(self, *args: str) -> str:
        sb = Sandbox(self)
        r = sb.run(MAC_SCRIPT, "--dry-run", "--project", TEST_PROJECT, *args)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(sb.calls(), [], "check-b.sh --dry-run invoked a tool")
        self.assertIn("nothing", r.stdout.lower())
        self.assertIsNone(SECRET_SCAN.search(r.stdout))
        self.assertFalse(sb.results_root().exists(), "a dry run made the results folder")
        return r.stdout

    def test_help(self):
        sb = Sandbox(self)
        r = sb.run(MAC_SCRIPT, "--help")
        self.assertEqual(r.returncode, 0, r.stdout)
        for option in ("--project", "--dry-run", "--cleanup", "--date", "--mode", "--standard", "--zone"):
            self.assertIn(option, r.stdout)
        self.assertEqual(sb.calls(), [])

    def test_the_cost_comes_before_any_command(self):
        out = self.dry()
        self.assertLess(out.index("$0.10"), out.index("[dry-run] "))
        self.assertLess(out.lower().index("cost"), out.index("[dry-run] "))

    def test_it_plans_the_designed_vm(self):
        cmds = dry_run_commands(self.dry("--date", FUTURE))
        creates = [c for c in cmds if kind(c) == "create"]
        self.assertEqual(len(creates), 1)
        assert_designed_create(self, creates[0])

    def test_every_step_in_order_over_iap_and_the_delete_at_the_end(self):
        out = self.dry("--date", FUTURE)
        cmds = dry_run_commands(out)
        self.assertEqual([kind(c) for c in cmds],
                         ["subnet", "nat", "firewall", "list", "create", "ready", "upload", "run", "download", "delete",
                          "verify"])
        name = [c for c in cmds if kind(c) == "create"][0][3]
        for c in cmds:
            if kind(c) in ("ready", "upload", "run", "download"):
                self.assertIn("--tunnel-through-iap", c)
                self.assertIn("--zone=%s" % ZONE, c)
        upload = next(c for c in cmds if kind(c) == "upload")
        self.assertEqual([a for a in upload if not a.startswith("--")][2:],
                         [str(VM_SCRIPT), str(PROBE), "%s:%s/" % (name, REMOTE_DIR)])
        run = flags_of(next(c for c in cmds if kind(c) == "run"))["command"]
        self.assertEqual(run, "timeout 1200 bash %s/check-b-vm.sh --date %s --mode headless --out %s/results"
                         % (REMOTE_DIR, FUTURE, REMOTE_DIR))
        download = next(c for c in cmds if kind(c) == "download")
        self.assertIn("--recurse", download)
        positional = [a for a in download if not a.startswith("--")]
        self.assertEqual(positional[2], "%s:%s/results" % (name, REMOTE_DIR))
        stamp = name[len("aster-check-b-"):]
        self.assertTrue(positional[3].endswith("/Library/Caches/aster-work/check-b/%s/" % stamp), positional[3])
        delete = next(c for c in cmds if kind(c) == "delete")
        self.assertEqual(delete[3], name)
        for flag in ("--delete-disks=all", "--quiet", "--zone=%s" % ZONE):
            self.assertIn(flag, delete)
        self.assertEqual(flags_of(next(c for c in cmds if kind(c) == "verify"))["filter"], "name=%s" % name)
        self.assertEqual(flags_of(next(c for c in cmds if kind(c) == "list"))["filter"], "labels.role=check-b")

    def test_every_command_names_the_machine_project_and_never_the_aster_project(self):
        out = self.dry("--date", FUTURE)
        cmds = dry_run_commands(out)
        self.assertTrue(cmds)
        for c in cmds:
            self.assertIn("--project=%s" % TEST_PROJECT, c, c)
        self.assertNotIn(ASTER_PROJECT, out)

    def test_it_shows_the_vm_steps_and_the_two_searches(self):
        out = self.dry("--date", FUTURE)
        self.assertIn("sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y -q google-chrome-stable", out)
        self.assertIn("check_b_probe.py run --date %s --mode headless" % FUTURE, out)
        urls = load_probe().search_urls(datetime.date.fromisoformat(FUTURE))
        shown_gf = re.search(r"Google Flights:\s+(https://\S+)", out).group(1)
        shown_sky = re.search(r"Skyscanner:\s+(https://\S+)", out).group(1)
        self.assertEqual(shown_gf, urls["google-flights"], "check-b.sh and check_b_probe.py drifted apart")
        self.assertEqual(shown_sky, urls["skyscanner"], "check-b.sh and check_b_probe.py drifted apart")

    def test_options_reach_the_commands(self):
        cmds = dry_run_commands(self.dry("--date", FUTURE, "--standard"))
        create = [c for c in cmds if kind(c) == "create"]
        self.assertEqual(len(create), 1)
        assert_designed_create(self, create[0], model="STANDARD")
        out = self.dry("--date", FUTURE, "--mode", "both")
        run = flags_of(next(c for c in dry_run_commands(out) if kind(c) == "run"))["command"]
        self.assertIn("--mode both", run)
        self.assertIn("xvfb-run", out)
        cmds = dry_run_commands(self.dry("--date", FUTURE, "--zone", "europe-west2-a"))
        zoned = [c for c in cmds if kind(c) in ("create", "ready", "upload", "run", "download", "delete")]
        self.assertTrue(zoned)
        for c in zoned:
            self.assertIn("--zone=europe-west2-a", c)
        self.assertEqual(flags_of(next(c for c in cmds if kind(c) == "subnet"))["region"], REGION)

    def test_the_default_date_is_two_weeks_out(self):
        run = flags_of(next(c for c in dry_run_commands(self.dry()) if kind(c) == "run"))["command"]
        date = re.search(r"--date (\S+)", run).group(1)
        self.assertIn(date, ((TODAY + datetime.timedelta(days=14)).isoformat(),
                             (TODAY + datetime.timedelta(days=15)).isoformat()))  # in case midnight passed

    def test_cleanup_dry_run(self):
        out = self.dry("--cleanup")
        cmds = dry_run_commands(out)
        self.assertEqual([kind(c) for c in cmds], ["list"])
        self.assertEqual(flags_of(cmds[0])["filter"], "labels.role=check-b")
        self.assertIn("delete", out)

    def test_the_dry_run_says_whether_a_real_run_would_stop_for_an_ssh_key(self):
        out = self.dry("--date", FUTURE)  # this sandbox's HOME has no gcloud key
        self.assertIn("google_compute_engine", out)
        self.assertIn("--allow-new-ssh-key", out)
        for present in ("google_compute_engine", "google_compute_engine.pub"):  # half a key stops it whatever the flags
            sb = Sandbox(self)
            give_ssh_key(sb, (present,))
            r = sb.run(MAC_SCRIPT, "--dry-run", "--project", TEST_PROJECT, "--date", FUTURE, "--allow-new-ssh-key")
            self.assertEqual(r.returncode, 0, r.stdout)
            self.assertEqual(sb.calls(), [])
            self.assertIn("even with --allow-new-ssh-key", r.stdout)


# ---------------------------------------------------------------------------------------------------------------------
class MacRefusals(unittest.TestCase):
    def test_it_refuses_the_aster_project(self):
        for args in (("--project", ASTER_PROJECT), ("--dry-run", "--project", ASTER_PROJECT),
                     ("--project=%s" % ASTER_PROJECT,), ("--cleanup", "--project", ASTER_PROJECT)):
            sb = fake_cloud(Sandbox(self))
            r = sb.run(MAC_SCRIPT, *args)
            self.assertEqual(r.returncode, 3, (args, r.stdout))
            self.assertIn("Refusing", r.stdout)
            self.assertIn(ASTER_PROJECT, r.stdout)
            self.assertEqual(sb.calls(), [], args)

    def test_it_needs_a_valid_project(self):
        for args in ((), ("--project",), ("--project", "Bad_Project"), ("--project", "ab"), ("--dry-run",)):
            sb = fake_cloud(Sandbox(self))
            r = sb.run(MAC_SCRIPT, *args)
            self.assertEqual(r.returncode, 2, (args, r.stdout))
            self.assertEqual(sb.calls(), [], args)

    def test_bad_options_stop_before_any_call(self):
        cases = (("--date", "%d-02-30" % (TODAY.year + 1)), ("--date", "tomorrow"), ("--date", TODAY.isoformat()),
                 ("--date", (TODAY - datetime.timedelta(days=3)).isoformat()),
                 ("--date", (TODAY + datetime.timedelta(days=400)).isoformat()), ("--mode", "fast"),
                 ("--zone", "us-central1-a"), ("--zone", "europe-west2"), ("--frobnicate",), ("--date",))
        for args in cases:
            sb = fake_cloud(Sandbox(self))
            r = sb.run(MAC_SCRIPT, "--project", TEST_PROJECT, *args)
            self.assertEqual(r.returncode, 2, (args, r.stdout))
            self.assertEqual(sb.calls(), [], args)

    def test_the_gcloud_wrapper_refuses_the_aster_project_in_any_call(self):
        # The second layer: every gcloud call passes this wrapper, which refuses the Aster project even when a bug
        # feeds it past the early project check.
        driver = """ASTER_PROJECT=your-aster-project; DRY_RUN="${DRY:-0}"; exec 3>&1
eval "$(sed -n -e '/^refuse_aster() {/,/^}/p' -e '/^quote_args() {/,/^}/p' -e '/^gcloud() {/,/^}/p' "$SCRIPT")"
gcloud "$@"
"""
        refused = (["compute", "instances", "create", "aster-check-b-x", "--project=%s" % ASTER_PROJECT],
                   ["compute", "instances", "delete", "aster-machine", "--project=%s" % ASTER_PROJECT],
                   ["compute", "ssh", "aster-check-b-x", "--project", ASTER_PROJECT],
                   ["projects", "describe", ASTER_PROJECT])
        for args in refused:
            for dry in ("0", "1"):
                sb = Sandbox(self)
                r = subprocess.run([BASH, "-c", driver, "driver", *args],
                                   env=sb.env({"SCRIPT": str(MAC_SCRIPT), "DRY": dry}), capture_output=True, text=True,
                                   timeout=30)
                self.assertEqual(r.returncode, 3, (args, r.stdout, r.stderr))
                self.assertIn("Refusing", r.stderr)
                self.assertEqual(sb.calls(), [], args)
        sb = Sandbox(self)  # a call on the machine project goes through (here, to the logging stub)
        ok = ["compute", "instances", "list", "--project=%s" % TEST_PROJECT]
        subprocess.run([BASH, "-c", driver, "driver", *ok], env=sb.env({"SCRIPT": str(MAC_SCRIPT)}),
                       capture_output=True, text=True, timeout=30)
        self.assertEqual(sb.calls(), ["FORBIDDEN gcloud " + " ".join(ok)])


# ---------------------------------------------------------------------------------------------------------------------
class MacRunWithFakeGcloud(unittest.TestCase):
    """Real runs (not dry runs) against the stand-in gcloud: the VM is always deleted, whatever happens."""

    def run_check(self, *args: str, timeout: int = 90, **cfg) -> tuple[Sandbox, subprocess.CompletedProcess]:
        sb = fake_cloud(Sandbox(self), **cfg)
        r = sb.run(MAC_SCRIPT, "--project", TEST_PROJECT, "--date", FUTURE, *args, timeout=timeout)
        return sb, r

    def kinds(self, sb: Sandbox) -> list[str]:
        return [kind(c) for c in sb.tool_calls("gcloud")]

    def of_kind(self, sb: Sandbox, what: str) -> list[list[str]]:
        return [c for c in sb.tool_calls("gcloud") if kind(c) == what]

    def vm_name(self, sb: Sandbox) -> str:
        return self.of_kind(sb, "create")[0][3]

    def out_dir(self, sb: Sandbox) -> Path:
        return sb.results_root() / self.vm_name(sb)[len("aster-check-b-"):]

    def assert_gone(self, sb: Sandbox) -> None:
        names = list(cloud_instances(sb))
        self.assertEqual([n for n in names if n.startswith("aster-check-b-") and n != "aster-check-b-20261001-101010"],
                         [], names)
        self.assertIn("aster-machine", names)  # Aster's machine itself is never touched

    def assert_delete_after(self, sb: Sandbox, what: str) -> None:
        kinds = self.kinds(sb)
        self.assertIn("delete", kinds)
        self.assertGreater(len(kinds) - 1 - kinds[::-1].index("delete"), kinds.index(what), kinds)

    def test_a_full_run_makes_checks_copies_back_and_deletes(self):
        sb, r = self.run_check()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(self.kinds(sb), ["account", "subnet", "nat", "firewall", "list", "create", "ready", "upload",
                                          "run", "download", "delete", "verify"])
        assert_designed_create(self, self.of_kind(sb, "create")[0])
        for c in sb.tool_calls("gcloud"):
            if kind(c) != "account":
                self.assertIn("--project=%s" % TEST_PROJECT, c, c)
            if kind(c) in ("ready", "upload", "run", "download"):
                self.assertIn("--tunnel-through-iap", c)
            self.assertNotIn(ASTER_PROJECT, " ".join(c))
        name, out = self.vm_name(sb), self.out_dir(sb)
        self.assertRegex(name, VM_NAME_RE)
        summary = (out / "results" / "summary.txt").read_text(encoding="utf-8")
        self.assertIn("Skyscanner, headless: challenge page", summary)
        self.assertIn("Skyscanner, headless: challenge page", r.stdout)
        self.assertIn("== check B on %s" % name, (out / "vm-run.log").read_text())
        info = (out / "run-info.txt").read_text()
        for needle in (TEST_PROJECT, name, FUTURE, "headless", "SPOT", ZONE):
            self.assertIn(needle, info)
        self.assertIn(str(out), r.stdout)
        self.assertEqual(sorted(p.name for p in out.iterdir()), ["results", "run-info.txt", "vm-run.log"])
        self.assert_gone(sb)
        self.assertEqual(sb.forbidden(), [])
        self.assertEqual(sb.tool_calls("sleep"), [])
        # The last word is that nothing is left running: said only after a list showed the VM gone.
        self.assertIn("nothing from this check is left running", final_lines(r.stdout, 1))

    def test_every_gcloud_call_runs_with_prompts_off(self):
        # A gcloud question would hang the run; with prompts off gcloud also makes an SSH key without asking for a
        # passphrase, which is why a missing key stops the run first (below).
        sb, r = self.run_check()
        self.assertEqual(r.returncode, 0, r.stdout)
        settings = gcloud_settings(sb)
        self.assertEqual(len(settings), len(sb.tool_calls("gcloud")))
        self.assertTrue(all(s["prompts_off"] == "1" for s in settings), settings)

    def test_without_gclouds_ssh_key_it_stops_before_making_anything(self):
        # gcloud's first IAP SSH would make ~/.ssh/google_compute_engine itself, without a passphrase (prompts are
        # off), so the run stops first and says so: making that key is the operator's call (--allow-new-ssh-key).
        for names in ((), ("google_compute_engine.pub",), ("google_compute_engine",)):
            sb = fake_cloud(Sandbox(self), ssh_key=False)
            if names:
                give_ssh_key(sb, names)
            r = sb.run(MAC_SCRIPT, "--project", TEST_PROJECT, "--date", FUTURE)
            self.assertEqual(r.returncode, 1, (names, r.stdout))
            self.assertEqual(self.kinds(sb), ["account"], names)  # no VM, not even the network checks
            for needle in ("google_compute_engine", "passphrase", "--allow-new-ssh-key"):
                self.assertIn(needle, r.stdout, names)
            self.assertFalse(sb.results_root().exists())
            self.assertEqual(sorted(p.name for p in (sb.home / ".ssh").glob("*")) if names else [], sorted(names))

    def test_allow_new_ssh_key_lets_gcloud_make_one(self):
        sb = fake_cloud(Sandbox(self), ssh_key=False)
        r = sb.run(MAC_SCRIPT, "--project", TEST_PROJECT, "--date", FUTURE, "--allow-new-ssh-key")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("ready", self.kinds(sb))
        self.assertIn("passphrase", r.stdout)  # it says what gcloud is about to make
        self.assert_gone(sb)

    def test_half_a_key_stops_even_with_allow_new_ssh_key(self):
        # gcloud calls half a key broken: with its questions off it refuses every SSH, so the run would make a VM it can
        # never reach (and with --force-key-file-overwrite gcloud deletes the half that is there). So half a key stops
        # the run before anything is made, flag or not, and says to restore or remove the other half.
        for present, absent in (("google_compute_engine", "google_compute_engine.pub"),
                                ("google_compute_engine.pub", "google_compute_engine")):
            sb = fake_cloud(Sandbox(self), ssh_key=False)
            give_ssh_key(sb, (present,))
            r = sb.run(MAC_SCRIPT, "--project", TEST_PROJECT, "--date", FUTURE, "--allow-new-ssh-key")
            self.assertEqual(r.returncode, 1, (present, r.stdout))
            self.assertEqual(self.kinds(sb), ["account"], present)  # no VM, not even the network checks
            self.assertIn("~/.ssh/%s without ~/.ssh/%s" % (present, absent), r.stdout)
            for needle in ("restore", "remove"):
                self.assertIn(needle, r.stdout, present)
            self.assertEqual(sorted(p.name for p in (sb.home / ".ssh").iterdir()), [present])
            self.assertFalse(sb.results_root().exists())

    def test_the_uploaded_files_are_the_vm_half(self):
        sb, r = self.run_check()
        self.assertEqual(r.returncode, 0, r.stdout)
        remote = sb.stubs / "vmfs" / self.vm_name(sb) / "tmp" / "aster-check-b"
        self.assertEqual((remote / "check-b-vm.sh").read_bytes(), VM_SCRIPT.read_bytes())
        self.assertEqual((remote / "check_b_probe.py").read_bytes(), PROBE.read_bytes())

    def test_it_waits_for_ssh_while_the_vm_boots(self):
        sb, r = self.run_check(ssh_failures=3)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(len(self.of_kind(sb, "ready")), 4)
        self.assertEqual(sb.tool_calls("sleep"), [["10"]] * 3)

    def test_ssh_that_never_comes_up_still_deletes_the_vm(self):
        sb, r = self.run_check(ssh_failures=99)
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertEqual(len(self.of_kind(sb, "ready")), 18)
        for what in ("upload", "run", "download"):
            self.assertNotIn(what, self.kinds(sb))
        self.assert_delete_after(sb, "ready")
        self.assertIn("IAP", r.stdout)
        self.assert_gone(sb)

    def test_no_spot_vm_falls_back_to_a_standard_one(self):
        sb, r = self.run_check(spot_fails=True)
        self.assertEqual(r.returncode, 0, r.stdout)
        creates = self.of_kind(sb, "create")
        self.assertEqual(len(creates), 2)
        assert_designed_create(self, creates[0], model="SPOT")
        assert_designed_create(self, creates[1], model="STANDARD")
        self.assertEqual(creates[0][3], creates[1][3])
        self.assertIn("standard", r.stdout.lower())
        self.assertIn("STANDARD", (self.out_dir(sb) / "run-info.txt").read_text())
        self.assert_gone(sb)

    def test_a_create_that_errors_but_made_the_vm_carries_on(self):
        sb, r = self.run_check(create_errors_after_creating=True)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(len(self.of_kind(sb, "create")), 1)
        self.assertIn("run", self.kinds(sb))
        self.assert_gone(sb)

    def test_a_vm_from_a_create_that_errored_is_deleted_when_a_later_step_fails(self):
        # The exit trap owns the VM from the moment the create starts, not from a clean create.
        sb, r = self.run_check(create_errors_after_creating=True, ssh_failures=99)
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assert_delete_after(sb, "ready")
        self.assert_gone(sb)

    def test_no_vm_at_all_stops_cleanly(self):
        sb, r = self.run_check(spot_fails=True, standard_fails=True)
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertEqual(len(self.of_kind(sb, "create")), 2)
        for what in ("ready", "upload", "run"):
            self.assertNotIn(what, self.kinds(sb))
        self.assertIn("could not make the VM", r.stdout)
        self.assertEqual(self.kinds(sb)[-1], "verify")  # it still made sure nothing was left
        self.assert_gone(sb)

    def test_a_failed_vm_run_still_copies_back_and_deletes(self):
        sb, r = self.run_check(run_rc=1, run_writes_results=False)
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("download", self.kinds(sb))
        self.assert_delete_after(sb, "download")
        self.assertIn("No results came back", r.stdout)
        self.assert_gone(sb)

    def test_results_that_came_back_in_part_are_called_partial(self):
        # Pages without the summary (the VM half stopped before it), or a copy that broke off half-way, are kept and
        # named: never "No results came back".
        for cfg in ({"run_writes_summary": False}, {"scp_down_partial": True}):
            sb, r = self.run_check(**cfg)
            self.assertEqual(r.returncode, 1, (cfg, r.stdout))
            self.assertNotIn("No results came back", r.stdout, cfg)
            self.assertIn("Only part of the results came back", r.stdout, cfg)
            self.assertIn("google-flights-headless.json", r.stdout, cfg)
            self.assertIn(str(self.out_dir(sb) / "results"), r.stdout, cfg)
            self.assert_gone(sb)

    def test_a_vm_half_that_runs_out_of_time_still_comes_back_and_is_deleted(self):
        sb, r = self.run_check(run_rc=124)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("status 124", r.stdout)
        self.assertIn("ran out of time", r.stdout)
        self.assertIn("Skyscanner, headless: challenge page", r.stdout)
        self.assert_delete_after(sb, "download")
        self.assert_gone(sb)

    def test_results_after_a_vm_side_problem_still_count(self):
        sb, r = self.run_check(run_rc=1)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("the VM side ended with status 1", r.stdout)
        self.assertIn("Skyscanner, headless: challenge page", r.stdout)
        self.assert_gone(sb)

    def test_a_failed_upload_still_deletes(self):
        sb, r = self.run_check(scp_up_fails=True)
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertNotIn("run", self.kinds(sb))
        self.assert_delete_after(sb, "upload")
        self.assert_gone(sb)

    def test_two_runs_in_the_same_second_never_share_a_vm(self):
        names = set()
        for _ in range(3):
            sb, r = self.run_check()
            self.assertEqual(r.returncode, 0, r.stdout)
            names.add(self.vm_name(sb))
        self.assertEqual(len(names), 3, names)

    def test_a_failed_copy_back_still_deletes(self):
        sb, r = self.run_check(scp_down_fails=True)
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assert_delete_after(sb, "download")
        self.assert_gone(sb)

    def test_a_stubborn_delete_is_tried_again(self):
        sb, r = self.run_check(delete_failures=1)
        self.assertEqual(r.returncode, 0, r.stdout)
        deletes = self.of_kind(sb, "delete")
        self.assertEqual(len(deletes), 2)
        for call in deletes:  # the second try is the same delete, disks included
            self.assertEqual(call, deletes[0])
            for flag in ("--delete-disks=all", "--quiet", "--zone=%s" % ZONE, "--project=%s" % TEST_PROJECT):
                self.assertIn(flag, call)
        self.assertIn(["15"], sb.tool_calls("sleep"))
        self.assert_gone(sb)

    def assert_left_with_a_warning(self, sb: Sandbox, out: str) -> None:
        """The VM may still exist: never "nothing is left running", and the last lines say to run --cleanup and give
        the exact delete command (the one the script itself ran)."""
        self.assertNotIn("nothing from this check is left running", out)
        tail = final_lines(out)
        self.assertIn("--cleanup", tail)
        self.assertIn(self.vm_name(sb), tail)
        self.assertIn(["gcloud"] + self.of_kind(sb, "delete")[0], printed_delete_commands(tail))

    def test_a_vm_that_will_not_go_is_shouted_about(self):
        sb, r = self.run_check(delete_failures=99)
        self.assertEqual(r.returncode, 4, r.stdout)
        name = self.vm_name(sb)
        self.assertEqual(len(self.of_kind(sb, "delete")), 2)
        self.assertIn(name, r.stdout)
        self.assertIn("may still exist", r.stdout)
        self.assert_left_with_a_warning(sb, r.stdout)
        self.assertIn(name, cloud_instances(sb))

    def test_a_list_that_fails_is_never_an_all_clear(self):
        # The delete may well have worked, but without a list that shows the VM gone the run cannot say so.
        for cfg in ({"list_fails": True}, {"list_fail_from": 2}):  # every list, or only those after the delete
            sb, r = self.run_check(**cfg)
            self.assertEqual(r.returncode, 4, (cfg, r.stdout))
            self.assertEqual(self.kinds(sb)[-4:], ["delete", "verify", "delete", "verify"], cfg)
            self.assertIn("could not check", r.stdout, cfg)
            self.assert_left_with_a_warning(sb, r.stdout)
            # gcloud's own reason for the failed check shows, not only "could not check".
            self.assertIn("Internal error. Please try again.", r.stdout[r.stdout.index("7. Delete the VM"):], cfg)

    def wait_for(self, sb: Sandbox, proc: subprocess.Popen, marker: Path) -> None:
        deadline = time.monotonic() + 60
        while not marker.exists():
            if proc.poll() is not None or time.monotonic() > deadline:
                out = proc.communicate()[0]
                self.fail("%s never appeared:\n%s" % (marker.name, out))
            time.sleep(0.05)

    def _interrupt(self, how: str, **cfg) -> tuple[Sandbox, int, str]:
        conf = {"run_sleep": 2.0}
        conf.update(cfg)
        sb = fake_cloud(Sandbox(self), **conf)
        proc = sb.start(MAC_SCRIPT, "--project", TEST_PROJECT, "--date", FUTURE)
        self.wait_for(sb, proc, sb.stubs / "run-started")
        if how == "term":
            proc.send_signal(signal.SIGTERM)  # to the script alone, as a supervisor or `timeout` stopping it would
        elif how == "hup":
            proc.send_signal(signal.SIGHUP)  # the terminal went away
        else:
            os.killpg(proc.pid, signal.SIGINT)  # to the whole process group, as Ctrl-C in a terminal does
        out = proc.communicate(timeout=60)[0]
        return sb, proc.returncode, out

    def test_sigterm_mid_run_deletes_the_vm(self):
        sb, rc, out = self._interrupt("term")
        self.assertEqual(rc, 143, out)
        self.assert_delete_after(sb, "run")
        self.assertNotIn("download", self.kinds(sb))
        self.assert_gone(sb)
        self.assertIn("nothing from this check is left running", final_lines(out, 2))

    def test_ctrl_c_mid_run_deletes_the_vm(self):
        sb, rc, out = self._interrupt("int")
        self.assertEqual(rc, 130, out)
        self.assert_delete_after(sb, "run")
        self.assert_gone(sb)

    def test_a_closed_terminal_mid_run_deletes_the_vm(self):
        sb, rc, out = self._interrupt("hup")
        self.assertEqual(rc, 129, out)
        self.assert_delete_after(sb, "run")
        self.assert_gone(sb)

    def test_an_interrupted_run_whose_vm_will_not_go_exits_4(self):
        sb, rc, out = self._interrupt("term", delete_failures=99)
        self.assertEqual(rc, 4, out)
        self.assertIn(self.vm_name(sb), cloud_instances(sb))
        self.assert_left_with_a_warning(sb, out)

    def test_more_signals_during_the_delete_do_not_cut_it_short(self):
        # Ctrl-C pressed again (to the whole group), another SIGTERM and a closed terminal while the trap deletes the
        # VM: the delete and the check that follows it still finish.
        sb = fake_cloud(Sandbox(self), run_sleep=2.0, delete_sleep=1.5)
        proc = sb.start(MAC_SCRIPT, "--project", TEST_PROJECT, "--date", FUTURE)
        self.wait_for(sb, proc, sb.stubs / "run-started")
        proc.send_signal(signal.SIGTERM)
        self.wait_for(sb, proc, sb.stubs / "delete-started")
        for sig in (signal.SIGINT, signal.SIGTERM):
            os.killpg(proc.pid, sig)
        proc.send_signal(signal.SIGHUP)
        out = proc.communicate(timeout=60)[0]
        self.assertEqual(proc.returncode, 143, out)
        self.assertEqual(self.kinds(sb)[-2:], ["delete", "verify"], self.kinds(sb))
        self.assert_gone(sb)
        self.assertIn("nothing from this check is left running", out)

    def test_a_lone_sigterm_during_a_long_step_starts_the_delete_at_once(self):
        # bash runs a trap only once a foreground command ends, and the VM half can run 20 minutes (the SSH wait,
        # several). Those steps run as a child the script waits for, so a SIGTERM to the script alone (a supervisor,
        # `kill <pid>`) stops the step (SIGTERM to the child, then a wait for it) and starts the delete at once.
        for step, cfg in (("run", {"run_sleep": 300}), ("ready", {"ready_sleep": 300})):
            sb = fake_cloud(Sandbox(self), **cfg)
            proc = sb.start(MAC_SCRIPT, "--project", TEST_PROJECT, "--date", FUTURE)
            self.addCleanup(stop_group, proc)
            marker = sb.stubs / ("%s-pid" % step)
            self.wait_for(sb, proc, marker)
            child = int(marker.read_text())
            sent = time.monotonic()
            proc.send_signal(signal.SIGTERM)  # the script's PID alone
            out = proc.communicate(timeout=60)[0]
            self.assertLess(time.monotonic() - sent, 20, (step, out))  # not the step's 300 s
            self.assertEqual(proc.returncode, 143, (step, out))
            events = [json.loads(line) for line in sb.calls() if line.startswith("[")]
            stopped = events.index(["stopped", step])
            delete = next(i for i, e in enumerate(events) if e[0] == "gcloud" and kind(e[1:]) == "delete")
            self.assertLess(stopped, delete, events)  # the step had ended before the delete began
            with self.assertRaises(ProcessLookupError):
                os.kill(child, 0)
            self.assertNotIn("download", self.kinds(sb), step)
            self.assert_gone(sb)
            self.assertIn("nothing from this check is left running", final_lines(out, 2), step)
            self.assertEqual([p for p in self.out_dir(sb).iterdir() if p.is_fifo()], [], step)

    def test_not_signed_in_stops_before_making_anything(self):
        sb, r = self.run_check(account="")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertEqual(self.kinds(sb), ["account"])
        self.assertIn("gcloud auth login", r.stdout)
        self.assertFalse(sb.results_root().exists())

    def test_a_project_without_the_machine_network_is_turned_away(self):
        for piece, name in (("subnet", "aster-subnet"), ("nat", "aster-nat"), ("firewall", "aster-allow-iap-ssh")):
            sb, r = self.run_check(missing=[piece])
            self.assertEqual(r.returncode, 1, (piece, r.stdout))
            self.assertNotIn("create", self.kinds(sb), piece)
            self.assertIn("gcp-create-machine.sh", r.stdout)
            self.assertIn(name, r.stdout)
            self.assertIn("was not found", r.stdout)  # gcloud's own reason

    def test_the_network_check_shows_gclouds_reason(self):
        # Not every failed describe means a missing piece: the reason gcloud gave is shown, not hidden.
        reason = ("PERMISSION_DENIED: Required 'compute.subnetworks.get' permission for "
                  "'projects/%s/regions/europe-west2/subnetworks/aster-subnet'" % TEST_PROJECT)
        sb, r = self.run_check(describe_errors={"subnet": reason})
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("compute.subnetworks.get", r.stdout)
        self.assertNotIn("create", self.kinds(sb))

    def test_leftovers_are_pointed_out_and_left_alone(self):
        instances = dict(BASE_CLOUD["instances"])
        instances["aster-check-b-20261001-101010"] = {"zone": ZONE, "labels": {"app": "aster", "role": "check-b"}}
        sb, r = self.run_check(instances=instances)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("aster-check-b-20261001-101010", r.stdout)
        self.assertIn("--cleanup", r.stdout)
        self.assertIn("aster-check-b-20261001-101010", cloud_instances(sb))
        self.assertEqual([c[3] for c in self.of_kind(sb, "delete")], [self.vm_name(sb)])
        self.assert_gone(sb)

    def test_the_default_date_in_a_real_run(self):
        sb = fake_cloud(Sandbox(self))
        r = sb.run(MAC_SCRIPT, "--project", TEST_PROJECT)
        self.assertEqual(r.returncode, 0, r.stdout)
        run = flags_of(self.of_kind(sb, "run")[0])["command"]
        self.assertIn(re.search(r"--date (\S+)", run).group(1),
                      ((TODAY + datetime.timedelta(days=14)).isoformat(),
                       (TODAY + datetime.timedelta(days=15)).isoformat()))


# ---------------------------------------------------------------------------------------------------------------------
class MacCleanup(unittest.TestCase):
    LEFTOVERS = {
        "aster-check-b-20261001-101010": {"zone": "europe-west2-b", "labels": {"app": "aster", "role": "check-b"}},
        "aster-check-b-20261002-111111": {"zone": "europe-west2-c", "labels": {"app": "aster", "role": "check-b"}},
    }

    def cleanup(self, **cfg) -> tuple[Sandbox, subprocess.CompletedProcess]:
        sb = fake_cloud(Sandbox(self), **cfg)
        return sb, sb.run(MAC_SCRIPT, "--cleanup", "--project", TEST_PROJECT)

    def with_leftovers(self, **extra) -> dict:
        instances = dict(BASE_CLOUD["instances"])
        instances.update(self.LEFTOVERS)
        instances.update(extra)
        return instances

    def test_cleanup_deletes_every_leftover_in_its_own_zone(self):
        sb, r = self.cleanup(instances=self.with_leftovers())
        self.assertEqual(r.returncode, 0, r.stdout)
        deletes = [c for c in sb.tool_calls("gcloud") if kind(c) == "delete"]
        self.assertEqual(sorted((c[3], flags_of(c)["zone"]) for c in deletes),
                         [("aster-check-b-20261001-101010", "europe-west2-b"),
                          ("aster-check-b-20261002-111111", "europe-west2-c")])
        for c in sb.tool_calls("gcloud"):
            self.assertNotIn(kind(c), ("create", "ready", "upload", "run", "download"))
            if kind(c) != "account":
                self.assertIn("--project=%s" % TEST_PROJECT, c)
        self.assertEqual(list(cloud_instances(sb)), ["aster-machine"])
        for name in self.LEFTOVERS:
            self.assertIn(name, r.stdout)

    def test_cleanup_never_deletes_anything_but_a_check_b_vm(self):
        # Even if the label filter let other VMs through, only aster-check-b-* names are deleted.
        extra = {"web-server": {"zone": ZONE, "labels": {"role": "check-b"}}}
        sb, r = self.cleanup(instances=self.with_leftovers(**extra), ignore_filter=True)
        self.assertEqual(r.returncode, 0, r.stdout)
        deleted = sorted(c[3] for c in sb.tool_calls("gcloud") if kind(c) == "delete")
        self.assertEqual(deleted, sorted(self.LEFTOVERS))
        self.assertEqual(sorted(cloud_instances(sb)), ["aster-machine", "web-server"])
        self.assertIn("skipping web-server", r.stdout)

    def test_cleanup_with_nothing_left(self):
        sb, r = self.cleanup()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("No check-b VM is left in %s" % TEST_PROJECT, r.stdout)
        self.assertEqual([c for c in sb.tool_calls("gcloud") if kind(c) == "delete"], [])

    def assert_delete_commands_for(self, sb: Sandbox, out: str, names) -> None:
        """Each VM it tried but could not see go has the exact delete command the cleanup itself ran, in the last
        lines, and nothing claims the project is clear."""
        self.assertNotIn("no check-b VM is left", out)
        printed = printed_delete_commands(final_lines(out, 8))
        for name in names:
            ran = [c for c in sb.tool_calls("gcloud") if kind(c) == "delete" and c[3] == name][0]
            self.assertIn(["gcloud"] + ran, printed, name)

    def test_cleanup_that_cannot_delete_says_so(self):
        sb, r = self.cleanup(instances=self.with_leftovers(), delete_failures=99)
        self.assertEqual(r.returncode, 4, r.stdout)
        self.assertIn("may still exist", r.stdout)
        self.assert_delete_commands_for(sb, r.stdout, self.LEFTOVERS)

    def test_cleanup_that_cannot_check_again_gives_each_delete_command(self):
        sb, r = self.cleanup(instances=self.with_leftovers(), list_fail_from=2)
        self.assertEqual(r.returncode, 4, r.stdout)
        self.assertEqual(sorted(c[3] for c in sb.tool_calls("gcloud") if kind(c) == "delete"), sorted(self.LEFTOVERS))
        self.assertIn("could not check", r.stdout)
        self.assert_delete_commands_for(sb, r.stdout, self.LEFTOVERS)

    def test_cleanup_leaves_a_check_b_vm_outside_london_alone_and_says_how(self):
        # check-b.sh only ever makes VMs in London: one outside is not deleted (whatever its name and label), and
        # running --cleanup again would not help, so it gets its exact delete command instead.
        far = "aster-check-b-20261003-121212"
        sb, r = self.cleanup(instances=self.with_leftovers(**{far: {"zone": "us-central1-a",
                                                                     "labels": {"app": "aster", "role": "check-b"}}}))
        self.assertEqual(r.returncode, 4, r.stdout)
        self.assertEqual(sorted(cloud_instances(sb)), sorted(["aster-machine", far]))
        self.assertIn("skipping %s: not in a London zone" % far, r.stdout)
        self.assertIn(["gcloud", "compute", "instances", "delete", far, "--zone=us-central1-a",
                       "--project=%s" % TEST_PROJECT, "--delete-disks=all", "--quiet"],
                      printed_delete_commands(final_lines(r.stdout, 8)))
        self.assertNotIn("again", final_lines(r.stdout, 8))
        self.assertNotIn("no check-b VM is left", r.stdout)

    def test_cleanup_needs_no_ssh_key(self):
        sb = fake_cloud(Sandbox(self), ssh_key=False, instances=self.with_leftovers())
        r = sb.run(MAC_SCRIPT, "--cleanup", "--project", TEST_PROJECT)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(list(cloud_instances(sb)), ["aster-machine"])

    def test_cleanup_needs_gcloud_signed_in(self):
        sb, r = self.cleanup(account="", instances=self.with_leftovers())
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertEqual([kind(c) for c in sb.tool_calls("gcloud")], ["account"])


# ---------------------------------------------------------------------------------------------------------------------
# Opt-in only (it starts this Mac's own Chrome): without ASTER_CHECK_B_REAL_CHROME=1 the class is not a TestCase, so a
# normal run (and the machine gate, where a skip counts as a failure) has neither these tests nor a skip. Opted in, a
# missing Chrome fails. ProbeJavaScript covers the in-page scripts on every run.
_REAL_CHROME = os.environ.get("ASTER_CHECK_B_REAL_CHROME") == "1"


class RealChromeSmoke(unittest.TestCase if _REAL_CHROME else object):
    """The DevTools pipe against a real Chrome, on local pages only (no site is loaded)."""

    CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    OFFLINE = ("--disable-background-networking", "--disable-component-update", "--disable-sync",
               "--disable-default-apps", "--no-pings", "--metrics-recording-only", "--disable-domain-reliability",
               "--disable-client-side-phishing-detection",
               "--disable-features=OptimizationHints,MediaRouter,Translate,AutofillServerCommunication")

    def setUp(self):
        self.assertTrue(os.path.exists(self.CHROME), "ASTER_CHECK_B_REAL_CHROME=1 but Google Chrome is not installed")
        self.p = load_probe()
        self.dir = Path(tempfile.mkdtemp(prefix="aster-checkb-real-"))
        self.addCleanup(shutil.rmtree, self.dir, True)

    def page(self, name: str, html: str) -> str:
        path = self.dir / name
        path.write_text(html, encoding="utf-8")
        return path.as_uri()

    def probe(self, url: str) -> dict:
        timing = self.p.Timing(min_wait=0.5, poll=0.25, max_wait=10, site_timeout=40)
        return self.p.probe_site("google-flights", url, "headless", str(self.dir), self.CHROME, timing,
                                 extra_flags=self.OFFLINE)

    def test_a_results_page(self):
        url = self.page("fares.html", "<html><head><meta charset='utf-8'><title>London to Barcelona</title></head>"
                                      "<body><p>Ryanair \u00a338</p><p>Vueling \u00a352</p><p>BA \u00a396</p></body></html>")
        rec = self.probe(url)
        self.assertEqual(rec["verdict"], "results", rec)
        self.assertEqual(rec["fare_count"], 3)
        self.assertTrue((self.dir / rec["screenshot"]).read_bytes().startswith(b"\x89PNG"))

    def test_a_cookie_page_is_declined(self):
        url = self.page("consent.html", "<html><head><meta charset='utf-8'><title>Before you continue to Google</title>"
                                        "</head><body><p>Before you continue to Google</p><button onclick=\""
                                        "document.title='Flights';document.body.innerHTML="
                                        "'<p>\u00a338</p><p>\u00a345</p><p>\u00a352</p>'\">Reject all</button>"
                                        "<button>Accept all</button></body></html>")
        rec = self.probe(url)
        self.assertEqual(rec["consent_clicked"], "Reject all", rec)
        self.assertEqual(rec["verdict"], "results", rec)

    def test_a_wall_page(self):
        url = self.page("wall.html", "<html><head><title>Skyscanner</title></head><body><p>Are you a person or a "
                                     "robot?</p><p>Press &amp; Hold</p></body></html>")
        self.assertEqual(self.probe(url)["verdict"], "challenge")


if __name__ == "__main__":
    unittest.main()
