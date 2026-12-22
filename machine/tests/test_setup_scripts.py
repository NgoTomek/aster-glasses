#!/usr/bin/env python3
"""Hermetic checks for Aster's VM setup scripts (cloud-bridge build plan, step P19).

The scripts make a Google Cloud project and set up the VM, so nothing here may reach Google Cloud, the metadata
server, apt or the internet, or change this Mac:

- every script runs under macOS /bin/bash 3.2 with an environment of only PATH=<stub dir>:/usr/bin:/bin, a temporary
  HOME, an empty CLOUDSDK_CONFIG, TMPDIR and LC_ALL (plus a test's own settings);
- stubs named gcloud, curl, sudo, apt-get, systemctl, loginctl, openclaw, ss, jq and more sit first on that PATH. Each
  logs its arguments and exits 97. The scripts call every tool by bare name, so the real tools are never reached;
- a test that needs a working tool swaps its stub for a small fake that only touches the temp folder: a stateful
  gcloud for the idempotency checks (it applies the project lookup's filter, refuses IAM and Compute Engine calls
  until those APIs are enabled and role grants until a new service account is usable, and can lag its project list
  behind a new project), jq for the gateway token, sudo acting as claw, apt-get for the apt wrapper, and openclaw,
  sudo (as the sudoers rule allows) and sleep for the nightly updater;
- parts of machine-setup.sh that need root and a VM (the standing orders, apt) run on their own in a small driver.
Nothing skips: a missing shellcheck fails its test.

Run from aster-ios:  python3 -m unittest machine/tests/test_setup_scripts.py
"""

from __future__ import annotations

import hashlib
import json
import os
import pty
import re
import select
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import termios
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
MACHINE = HERE.parent
SETUP = MACHINE / "setup"
WIRE = MACHINE.parent / "docs" / "cloud-bridge" / "WIRE.md"
BASH = "/bin/bash"  # macOS ships bash 3.2 there: the founder's Mac runs the gcp scripts with it

ASTER_PROJECT = "your-aster-project"
TEST_PROJECT = "aster-machine-20261024-ab12"
REGION, ZONE, VM = "europe-west2", "europe-west2-b", "aster-machine"
SYNTHETIC_BILLING = "012345-6789AB-CDEF01"
SYNTHETIC_TOKEN = "synthetic-gateway-token-0123456789abcdef0123456789"

# The standing orders in OpenClaw's AGENTS.md: a block from its first line (the marker, with its version) to its end
# line. v1 had no end line; these are its texts byte for byte: kit bcb4046 appended the first to AGENTS.md on the
# VM on 25 Oct, and dda5ae9 changed its rule 2 under the same marker.
FIXTURES = HERE / "fixtures"
V1_ORDERS = ("standing-orders-v1-bcb4046.md", "standing-orders-v1-dda5ae9.md")
ORDERS_END = b"<!-- end of aster-standing-orders -->\n"
# The sha256 of the standing orders for each version. machine-setup.sh replaces only an older version's block, so a
# change under the same marker never reaches the machine (dda5ae9's did not): change the text, bump the version, pin it.
ORDERS_SHA256 = {2: "58666cda15398b4119e3b73bfe093a058f87d039b0847856009ecadbf147107a"}

MAC_SCRIPTS = ("gcp-create-machine.sh", "gcp-copy-files.sh")
VM_SCRIPTS = ("machine-setup.sh", "connect-bridge.sh", "openclaw-update.sh")
SCRIPTS = MAC_SCRIPTS + VM_SCRIPTS
UNITS = ("aster-bridge.service", "aster-openclaw-update.service", "aster-openclaw-update.timer")

# Tools a dry run, a preflight or a refusal must never reach. Each stub logs its arguments and exits 97.
FORBIDDEN_TOOLS = (
    "gcloud", "curl", "wget", "sudo", "su", "runuser", "apt-get", "apt", "dpkg", "systemctl", "loginctl",
    "timedatectl", "useradd", "usermod", "groupadd", "visudo", "openclaw", "ss", "jq", "gpg", "ssh", "scp",
    "python3", "pip", "install", "chown", "sleep", "shutdown", "reboot",
)

# The handoff's secret scan (docs/next/MAC_MINI_HANDOFF.md, "The secret scan"), the same alternatives.
SECRET_SCAN = re.compile(r"sk-[A-Za-z0-9_-]{20,}|sk-ant-[A-Za-z0-9_-]{10,}|AIza[0-9A-Za-z_-]{30,}"
                         r"|-----BEGIN [A-Z ]*PRIVATE KEY|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{20,}"
                         r"|AKIA[0-9A-Z]{16}|xai-[A-Za-z0-9]{20,}|gsk_[A-Za-z0-9]{20,}")

FORBIDDEN_STUB = """#!/bin/bash
{{ printf '%s' {name}; for a in "$@"; do printf ' %s' "$a"; done; printf '\\n'; }} >> {log}
exit 97
"""

# A Google Cloud stand-in: it keeps the resources it "made" in a JSON file next to itself and logs every call as READ
# or WRITE (and, in gcloud-env.log, the gcloud settings each call ran with). Nothing leaves the temp folder.
# It is as strict as Google Cloud where a real run depends on it:
# - projects carry labels and a lifecycle state, and `projects list` applies the --filter (labels.<key>=<value> and
#   lifecycleState=<state>, joined by AND; anything else is an unexpected call), so a re-run must really find the project
#   by its labels;
# - IAM and Compute Engine calls into a project fail until that API is enabled there, and for the next
#   `apis_settle_calls` such calls after an enable (gcloud-fake.json): an API answers a moment after it is enabled;
# - Compute Engine can only be enabled once the project's billing is linked;
# - a role grant to a service account fails ("does not exist") until the account is made, and for the first
#   `sa_settle_calls` grants after that: a new service account takes a minute or more to become usable;
# - `projects list` is eventually consistent: a project made here stays out of the next `projects_list_lag` lists
#   (`projects describe` finds it at once);
# - `slow` makes a call take that long ({"services enable": 2} sleeps 2 s in each enable), for a signal mid-run.
FAKE_GCLOUD = r'''
import json, os, sys, time
HERE = os.path.dirname(os.path.abspath(__file__))
STATE, LOG = os.path.join(HERE, "gcloud-state.json"), os.path.join(HERE, "calls.log")
CFG_PATH = os.path.join(HERE, "gcloud-fake.json")
CFG = json.load(open(CFG_PATH)) if os.path.exists(CFG_PATH) else {}
ASTER = "your-aster-project"
args = sys.argv[1:]
pos = [a for a in args if not a.startswith("--")]
flags = dict((a[2:].partition("=")[0], a[2:].partition("=")[2]) for a in args if a.startswith("--"))
WRITES = {"create", "link", "enable", "add-iam-policy-binding", "add-resource-policies", "delete", "update",
          "set-iam-policy", "remove-iam-policy-binding", "ssh", "scp", "set", "unset"}
kind = "WRITE" if any(p in WRITES for p in pos) else "READ"
with open(LOG, "a") as f:
    f.write("gcloud %s %s\n" % (kind, " ".join(args)))
with open(os.path.join(HERE, "gcloud-env.log"), "a") as f:
    f.write(json.dumps({"call": " ".join(pos[:3]), "quota_project": os.environ.get("CLOUDSDK_BILLING_QUOTA_PROJECT"),
                        "prompts_off": os.environ.get("CLOUDSDK_CORE_DISABLE_PROMPTS")}) + "\n")
if kind == "WRITE":
    sys.stderr.write("FAKE-GCLOUD WRITE %s\n" % " ".join(args))
time.sleep(CFG.get("slow", {}).get(" ".join(pos[:2]), 0))
state = json.load(open(STATE)) if os.path.exists(STATE) else {"projects": {}, "billing": [], "services": {},
                                                               "keys": [], "bindings": [], "diskpolicies": []}
def save():
    json.dump(state, open(STATE, "w"))
def fail(text, rc=1):
    sys.stderr.write("ERROR: (gcloud.%s) %s\n" % (".".join(pos[:3]), text))
    sys.exit(rc)
def missing():
    fail("NOT_FOUND: %s" % " ".join(pos))
project = flags.get("project", "")
def api_needed(api):
    if api not in state["services"].get(project, []):
        fail("PERMISSION_DENIED: %s has not been used in project %s before or it is disabled." % (api, project))
    settling = state.setdefault("settling", {})
    if settling.get(project, 0) > 0:
        settling[project] -= 1
        save()
        fail("PERMISSION_DENIED: %s has not been used in project %s before or it is disabled. If you enabled this "
             "API recently, wait a few minutes for the action to propagate to our systems and retry." % (api, project))
def filter_matches(info, filt):
    for term in filt.split(" AND "):
        key, sep, value = term.partition("=")
        if not sep or not value:
            fail("fake gcloud: unexpected filter %r" % filt, 97)
        if key.startswith("labels."):
            if info.get("labels", {}).get(key[len("labels."):]) != value:
                return False
        elif key == "lifecycleState":
            if info.get("lifecycleState", "ACTIVE") != value:
                return False
        else:
            fail("fake gcloud: unexpected filter %r" % filt, 97)
    return True
if pos[:2] == ["config", "get-value"]:
    print("founder@example.com")
elif pos[:2] == ["projects", "list"]:
    if not flags.get("filter"):
        fail("fake gcloud: projects list without a filter", 97)
    for pid, info in sorted(state["projects"].items()):
        if info.get("unlisted", 0) > 0:  # made a moment ago: the list does not show it yet
            info["unlisted"] -= 1
            continue
        if filter_matches(info, flags["filter"]):
            print(pid)
    save()
elif pos[:2] == ["projects", "describe"]:
    if pos[2] not in state["projects"]:
        missing()
    print(pos[2])
elif pos[:2] == ["projects", "create"]:
    labels = dict(part.split("=", 1) for part in flags.get("labels", "").split(",") if "=" in part)
    state["projects"][pos[2]] = {"labels": labels, "lifecycleState": "ACTIVE"}
    if CFG.get("projects_list_lag"):
        state["projects"][pos[2]]["unlisted"] = CFG["projects_list_lag"]
    save()
elif pos[:3] == ["billing", "projects", "describe"]:
    if pos[3] == ASTER:
        print("billingAccounts/012345-6789AB-CDEF01")
    else:
        print("True" if pos[3] in state["billing"] else "False")
elif pos[:3] == ["billing", "projects", "link"]:
    state["billing"].append(pos[3]); save()
elif pos[:2] == ["services", "list"]:
    for s in state["services"].get(project, []):
        print(s)
elif pos[:2] == ["services", "enable"]:
    if "compute.googleapis.com" in pos[2:] and project not in state["billing"]:
        fail("FAILED_PRECONDITION: Billing must be enabled for activation of service(s) 'compute.googleapis.com' to "
             "proceed.")
    have = state["services"].setdefault(project, [])
    have.extend(api for api in pos[2:] if api not in have)
    state.setdefault("settling", {})[project] = CFG.get("apis_settle_calls", 0)
    save()
elif pos[:2] == ["iam", "service-accounts"]:
    api_needed("iam.googleapis.com")
    if pos[2] == "describe":
        if "sa " + pos[3] not in state["keys"]:
            missing()
        print(pos[3])
    elif pos[2] == "create":
        email = "%s@%s.iam.gserviceaccount.com" % (pos[3], project)
        state["keys"].append("sa " + email)
        state.setdefault("sa_settling", {})[email] = CFG.get("sa_settle_calls", 0)
        save()
    elif pos[2] == "list":
        for key in state["keys"]:
            if key.startswith("sa ") and key.endswith("@%s.iam.gserviceaccount.com" % project):
                print(key[3:])
    else:
        fail("fake gcloud: unexpected call", 97)
elif pos[:2] == ["projects", "get-iam-policy"]:
    for p, role, member in state["bindings"]:
        if p == pos[2]:
            print("%s\t%s" % (role, member))
elif pos[:2] == ["projects", "add-iam-policy-binding"]:
    member = flags["member"]
    if member.startswith("serviceAccount:"):
        email = member[len("serviceAccount:"):]
        settling = state.setdefault("sa_settling", {})
        if "sa " + email not in state["keys"] or settling.get(email, 0) > 0:
            if settling.get(email, 0) > 0:
                settling[email] -= 1
                save()
            sys.stderr.write("ERROR: Policy modification failed. For a binding with condition, run \"gcloud alpha iam "
                             "policies lint-condition\" to identify issues in condition.\n")
            fail("INVALID_ARGUMENT: Service account %s does not exist." % email)
    state["bindings"].append([pos[2], flags["role"], member]); save()
elif pos and pos[0] == "compute":
    if project != "debian-cloud":
        api_needed("compute.googleapis.com")
    if pos[1:3] == ["images", "describe-from-family"]:
        print("debian-13-trixie-v20261020")
    elif pos[1:3] == ["regions", "describe"]:
        print(pos[3])
    elif pos[1:3] == ["disks", "describe"]:
        if "%s|compute instances %s" % (project, pos[3]) not in state["keys"]:
            missing()
        print(";".join("https://www.googleapis.com/compute/v1/projects/%s/regions/europe-west2/resourcePolicies/%s"
                       % (project, name) for p, d, name in state["diskpolicies"] if p == project and d == pos[3]))
    elif pos[1:3] == ["disks", "add-resource-policies"]:
        state["diskpolicies"].append([project, pos[3], flags["resource-policies"]]); save()
    elif pos[1] in ("ssh", "scp"):
        with open(LOG, "a") as f:
            for src in pos[2:]:
                if os.path.isdir(src):
                    f.write("SCP-SOURCE %s\n" % src)
                    for root, dirs, files in os.walk(src):
                        for name in files:
                            path = os.path.join(root, name)
                            f.write("SCP-FILE %s/%s %o\n" % (os.path.basename(src), os.path.relpath(path, src),
                                                             os.stat(path).st_mode & 0o777))
    else:
        verb = next(i for i, p in enumerate(pos) if p in ("describe", "create"))
        names = pos[verb + 1:]
        if names and names[0] == "snapshot-schedule":
            names = names[1:]
        key = "%s|compute %s %s" % (project, " ".join(pos[1:verb]), names[0])
        if pos[verb] == "describe":
            if key not in state["keys"]:
                missing()
            print(names[0])
        else:
            state["keys"].append(key); save()
else:
    fail("fake gcloud: unexpected call", 97)
'''

# jq, as the token step uses it: only `jq -er '.gateway.auth.token | strings' <file>`.
FAKE_JQ = r'''
import json, os, sys
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "calls.log"), "a") as f:
    f.write("jq %s\n" % " ".join(sys.argv[1:]))
if len(sys.argv) != 4 or sys.argv[1:3] != ["-er", ".gateway.auth.token | strings"]:
    sys.exit(97)
try:
    value = json.load(open(sys.argv[3]))["gateway"]["auth"]["token"]
except Exception:
    sys.exit(4)
if not isinstance(value, str):
    sys.exit(4)
print(value)
'''

# openclaw for the nightly updater. openclaw-fake.json says what each command does; the version lives in
# openclaw-state.json, so an update or a rollback changes what `openclaw --version` prints.
FAKE_OPENCLAW = r'''
import json, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
cfg = json.load(open(os.path.join(HERE, "openclaw-fake.json")))
state_path = os.path.join(HERE, "openclaw-state.json")
state = json.load(open(state_path)) if os.path.exists(state_path) else {"version": cfg["version"]}
args = sys.argv[1:]
with open(os.path.join(HERE, "calls.log"), "a") as f:
    f.write("openclaw %s\n" % " ".join(args))
def save():
    json.dump(state, open(state_path, "w"))
version = state["version"]
if args == ["--version"]:
    print("openclaw " + version)
elif args[:2] == ["backup", "create"]:
    out = args[args.index("--output") + 1]
    n = len(os.listdir(out))
    open(os.path.join(out, "openclaw-backup-%03d.tar.gz" % n), "w").write("synthetic\n")
    sys.exit(cfg.get("backup_rc", 0))
elif args[:2] == ["update", "status"]:
    print("last update: synthetic status")
elif args[:1] == ["update"] and "--tag" in args:
    state["version"] = args[args.index("--tag") + 1]; save()
elif args[:1] == ["update"]:
    if cfg.get("update_to"):
        state["version"] = cfg["update_to"]; save()
    sys.exit(cfg.get("update_rc", 0))
elif args[:1] == ["health"]:
    sys.exit(1 if version in cfg.get("health_fails_on", []) else 0)
elif args[:2] == ["gateway", "status"] or args[:1] == ["doctor"]:
    pass
else:
    sys.exit(97)
'''

# sudo for the nightly updater, acting as sudoers does for claw: sudoers-rule.json holds the one rule machine-setup.sh
# writes (/etc/sudoers.d/91-aster-selftest, read from its dry run), and only that exact command, as that user, runs
# without a password. Here it is the bridge's quick self-test, which fails on the versions selftest.json lists and
# otherwise prints selftest.json's lines and passes (a warn line passes, as in aster-bridge selftest --quick).
FAKE_SUDO = r'''
import json, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
with open(os.path.join(HERE, "calls.log"), "a") as f:
    f.write("sudo %s\n" % " ".join(args))
rule = json.load(open(os.path.join(HERE, "sudoers-rule.json")))
if args[:1] != ["-n"] or args[1:2] != ["-u"] or args[2:3] != [rule["runas"]] or args[3:] != rule["command"]:
    sys.stderr.write("sudo: a password is required\n")
    sys.exit(1)
cfg = json.load(open(os.path.join(HERE, "selftest.json")))
state_path = os.path.join(HERE, "openclaw-state.json")
version = json.load(open(state_path))["version"] if os.path.exists(state_path) else cfg["version"]
if version in cfg.get("fails_on", []):
    print("methods      FAIL question.list is missing")
    sys.exit(1)
for line in cfg.get("lines", ["gateway      ok"]):
    print(line)
'''

SUCCEED_STUB = """#!/bin/bash
{{ printf '%s' {name}; for a in "$@"; do printf ' %s' "$a"; done; printf '\\n'; }} >> {log}
exit 0
"""

# sudo as root uses it to act as claw: `sudo -u claw [-H] <command...>` logs and runs the command as the test's own user
# (a test cannot switch users), so the command does here what it would do as claw. Anything else is refused.
FAKE_SUDO_AS_CLAW = r'''
import json, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
with open(os.path.join(HERE, "calls.log"), "a") as f:
    f.write("sudo %s\n" % " ".join(args).replace("\n", "\\n"))
if args[:2] != ["-u", "claw"]:
    sys.exit(97)
command = args[3:] if args[2:3] == ["-H"] else args[2:]
os.execvp(command[0], command)
'''

# apt-get for the apt wrapper: it records its arguments and the settings it ran with, and fails while apt-fake.json says
# so: `lock_failures` times with the message apt prints while another apt job holds the lock, then `other_failures`
# times with an ordinary error.
FAKE_APT_GET = r'''
import json, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
cfg = json.load(open(os.path.join(HERE, "apt-fake.json")))
with open(os.path.join(HERE, "apt-calls.log"), "a") as f:
    f.write(json.dumps({"argv": sys.argv[1:], "frontend": os.environ.get("DEBIAN_FRONTEND"),
                        "listchanges": os.environ.get("APT_LISTCHANGES_FRONTEND")}) + "\n")
count_path = os.path.join(HERE, "apt-count")
n = int(open(count_path).read()) + 1 if os.path.exists(count_path) else 1
open(count_path, "w").write(str(n))
locks, others = cfg.get("lock_failures", 0), cfg.get("other_failures", 0)
if n <= locks:
    print("Reading package lists...")
    sys.stderr.write("E: Could not get lock /var/lib/apt/lists/lock. It is held by process 612 (apt-get)\n"
                     "E: Unable to lock directory /var/lib/apt/lists/\n")
    sys.exit(100)
if n <= locks + others:
    sys.stderr.write("E: Unable to locate package no-such-package\n")
    sys.exit(100)
print("Done")
'''


def cloud_state(projects: dict | None = None, billing=(), services: dict | None = None, keys=(), bindings=()) -> dict:
    """A gcloud-state.json for FAKE_GCLOUD. projects maps an id to its labels (lifecycle ACTIVE) or to a full record."""
    records = {}
    for pid, info in (projects or {}).items():
        records[pid] = info if "labels" in info else {"labels": dict(info), "lifecycleState": "ACTIVE"}
    return {"projects": records, "billing": list(billing), "services": {k: list(v) for k, v in (services or {}).items()},
            "keys": list(keys), "bindings": list(bindings), "diskpolicies": []}


MACHINE_LABELS = {"app": "aster", "role": "machine"}
# The APIs gcp-create-machine.sh enables, in one step, before their first use (see the script's REQUIRED_APIS).
REQUIRED_APIS = {"compute.googleapis.com", "iam.googleapis.com", "iap.googleapis.com", "oslogin.googleapis.com",
                 "logging.googleapis.com", "monitoring.googleapis.com", "cloudresourcemanager.googleapis.com"}
PROJECT_FILTER = "labels.app=aster AND labels.role=machine AND lifecycleState=ACTIVE"


def sudoers_rules(output: str) -> dict:
    """The sudoers files a machine-setup.sh dry run writes: {path: [rule lines]} (comments left out)."""
    rules, current = {}, None
    for line in output.splitlines():
        m = re.match(r"\[dry-run\] write (/etc/sudoers\.d/\S+) \(", line)
        if m:
            current = rules.setdefault(m.group(1), [])
        elif current is not None and line.startswith("[dry-run]   | "):
            text = line[len("[dry-run]   | "):]
            if text and not text.startswith("#"):
                current.append(text)
        else:
            current = None
    return rules


def selftest_rule(test: unittest.TestCase) -> dict:
    """The rule machine-setup.sh writes for the updater, read from its dry run: user, runas and the exact command."""
    sb = Sandbox(test)
    r = sb.run("machine-setup.sh", "--dry-run")
    test.assertEqual(r.returncode, 0, r.stdout)
    test.assertEqual(sb.calls(), [])
    lines = sudoers_rules(r.stdout)["/etc/sudoers.d/91-aster-selftest"]
    test.assertEqual(len(lines), 1, lines)
    m = re.fullmatch(r"(\S+) ALL=\((\S+)\) NOPASSWD: (.+)", lines[0])
    test.assertTrue(m, lines[0])
    return {"user": m.group(1), "runas": m.group(2), "command": shlex.split(m.group(3))}


class Sandbox:
    """A temp folder with the stub tools, a HOME, an empty gcloud config and a TMPDIR."""

    def __init__(self, test: unittest.TestCase):
        self.test = test
        self.dir = Path(tempfile.mkdtemp(prefix="aster-setup-test-"))
        test.addCleanup(shutil.rmtree, self.dir, True)
        self.stubs = self.dir / "stubs"
        self.home = self.dir / "home"
        self.gcloud_config = self.dir / "gcloud-config"
        self.tmp = self.dir / "tmp"
        for d in (self.stubs, self.home, self.gcloud_config, self.tmp):
            d.mkdir()
        self.log = self.stubs / "calls.log"
        for name in FORBIDDEN_TOOLS:
            self._write_tool(name, FORBIDDEN_STUB.format(name=shlex.quote(name), log=shlex.quote(str(self.log))))

    def _write_tool(self, name: str, text: str) -> None:
        path = self.stubs / name
        path.write_text(text)
        path.chmod(0o755)

    def fake(self, name: str, python_source: str) -> None:
        self._write_tool(name, "#!%s\n%s" % (sys.executable, python_source))

    def succeed(self, name: str) -> None:
        self._write_tool(name, SUCCEED_STUB.format(name=shlex.quote(name), log=shlex.quote(str(self.log))))

    def env(self, extra: dict | None = None) -> dict:
        env = {"PATH": "%s:/usr/bin:/bin" % self.stubs, "HOME": str(self.home), "CLOUDSDK_CONFIG": str(self.gcloud_config),
               "TMPDIR": str(self.tmp), "LC_ALL": "C"}
        env.update(extra or {})
        return env

    def _checked(self, script: str | Path, extra_env: dict | None) -> tuple[Path, dict]:
        env = self.env(extra_env)
        # The real gcloud (Homebrew) must be out of reach: the first gcloud on this PATH is always a stand-in.
        assert "/opt/homebrew" not in env["PATH"] and "google-cloud-sdk" not in env["PATH"]
        assert shutil.which("gcloud", path=env["PATH"]) == str(self.stubs / "gcloud")
        path = script if isinstance(script, Path) else SETUP / script
        assert path.is_file(), "missing script %s" % path  # a refusal test must never pass on a missing file
        return path, env

    def run(self, script: str | Path, *args: str, stdin: str | None = None, extra_env: dict | None = None,
            timeout: int = 90) -> subprocess.CompletedProcess:
        path, env = self._checked(script, extra_env)
        return subprocess.run([BASH, str(path), *args], env=env, cwd=str(self.dir), timeout=timeout, text=True,
                              input=stdin, stdin=None if stdin is not None else subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def start(self, script: str | Path, *args: str, extra_env: dict | None = None) -> subprocess.Popen:
        """The script in the background (its own session), for a test that signals it mid-run. It starts with
        SIGINT, SIGTERM and SIGHUP as a terminal leaves them: a suite run as a background job of a non-interactive
        shell inherits SIGINT ignored, and bash cannot trap a signal ignored at its start."""
        path, env = self._checked(script, extra_env)

        def default_signals() -> None:
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, signal.SIG_DFL)

        proc = subprocess.Popen([BASH, str(path), *args], env=env, cwd=str(self.dir), text=True,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                start_new_session=True, preexec_fn=default_signals)
        self.test.addCleanup(self._stop, proc)
        return proc

    @staticmethod
    def _stop(proc: subprocess.Popen) -> None:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
        proc.communicate()

    def calls(self) -> list[str]:
        return self.log.read_text().splitlines() if self.log.exists() else []

    def clear_calls(self) -> None:
        if self.log.exists():
            self.log.unlink()


def use_cloud(sb: Sandbox, state: dict | None = None, **cfg) -> Sandbox:
    """Swaps the gcloud stub for FAKE_GCLOUD, with an optional starting state and its settings (gcloud-fake.json)."""
    sb.fake("gcloud", FAKE_GCLOUD)
    if state is not None:
        (sb.stubs / "gcloud-state.json").write_text(json.dumps(state))
    (sb.stubs / "gcloud-fake.json").write_text(json.dumps(cfg))
    return sb


def cloud_now(sb: Sandbox) -> dict:
    return json.loads((sb.stubs / "gcloud-state.json").read_text())


def gcloud_settings(sb: Sandbox) -> list[dict]:
    """The gcloud settings each call to FAKE_GCLOUD ran with, in order."""
    path = sb.stubs / "gcloud-env.log"
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []


def function_body(text: str, name: str) -> str:
    """A shell function's text, from its `name() {` line to the closing `}` at the start of a line."""
    m = re.search(r"(?ms)^%s\(\) \{\n.*?^\}\n" % re.escape(name), text)
    assert m, "no function %s" % name
    return m.group(0)


def shell_code(text: str) -> str:
    """The lines of a shell script that are not comments."""
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def dry_run_commands(output: str, tool: str = "gcloud") -> list[list[str]]:
    """The commands a dry run printed ('[dry-run] <tool> …' lines), split like a shell would."""
    cmds = []
    for line in output.splitlines():
        if line.startswith("[dry-run] %s " % tool):
            cmds.append(shlex.split(line[len("[dry-run] "):]))
    return cmds


def vm_root(sb: Sandbox, *, os_id: str = "debian", version: str = "13", project: str = TEST_PROJECT,
            external_ip: bool = False, listeners: tuple = ("127.0.0.1:18789", "[::1]:18789"),
            outbound: bool = True) -> Path:
    """A fake VM for --preflight-only and the token step: os-release, metadata answers, ss output, outbound."""
    root = sb.dir / "vm"
    (root / "metadata" / "project").mkdir(parents=True)
    (root / "metadata" / "instance" / "network-interfaces" / "0").mkdir(parents=True)
    (root / "os-release").write_text('PRETTY_NAME="Debian GNU/Linux"\nNAME="Debian GNU/Linux"\nID=%s\n'
                                     'VERSION_ID="%s"\n' % (os_id, version))
    (root / "metadata" / "project" / "project-id").write_text(project)
    # What Google's metadata server really answers (seen on Aster's machine, 25 Oct): even a VM made with no external
    # IP lists one access config (access-configs/ -> "0/", type ONE_TO_ONE_NAT) whose external-ip is empty.
    configs = root / "metadata" / "instance" / "network-interfaces" / "0" / "access-configs" / "0"
    configs.mkdir(parents=True)
    (configs / "type").write_text("ONE_TO_ONE_NAT")
    (configs / "external-ip").write_text("203.0.113.20" if external_ip else "")
    lines = ["LISTEN 0      4096         0.0.0.0:22         0.0.0.0:*"]
    lines += ["LISTEN 0      511    %15s      0.0.0.0:*" % addr for addr in listeners]
    (root / "ss.txt").write_text("\n".join(lines) + "\n")
    if outbound:
        (root / "outbound-ok").write_text("ok\n")
    return root


def assert_no_secret(test: unittest.TestCase, text: str) -> None:
    test.assertIsNone(SECRET_SCAN.search(text))
    test.assertNotIn(SYNTHETIC_TOKEN, text)


SSH_KEY_FILES = ("google_compute_engine", "google_compute_engine.pub")


def give_ssh_key(sb: Sandbox, names=SSH_KEY_FILES) -> None:
    """Stand-ins for gcloud's SSH key files in the sandbox's HOME (synthetic text, not keys: the scripts only check that
    they are there)."""
    ssh = sb.home / ".ssh"
    ssh.mkdir(mode=0o700, exist_ok=True)
    for name in names:
        (ssh / name).write_text("synthetic stand-in, not a key\n")


def final_lines(out: str, n: int = 6) -> str:
    """The last n lines with text: what the person sees last."""
    return "\n".join([line for line in out.splitlines() if line.strip()][-n:])


def carry_on_commands(out: str) -> list[list[str]]:
    """The commands gcp-create-machine.sh printed for carrying on with its project (lines of their own, indented)."""
    return [shlex.split(m.group(1)) for m in re.finditer(r"(?m)^ +(\S*gcp-create-machine\.sh --project .*)$", out)]


def dry_output(test: unittest.TestCase, script: str, *args: str) -> str:
    """A script's --dry-run output; the run must succeed, reach no tool and print no secret."""
    sb = Sandbox(test)
    r = sb.run(script, "--dry-run", *args)
    test.assertEqual(r.returncode, 0, r.stdout)
    test.assertEqual(sb.calls(), [], "%s --dry-run invoked a tool" % script)
    test.assertIn("nothing", r.stdout.lower())
    assert_no_secret(test, r.stdout)
    return r.stdout


# ---------------------------------------------------------------------------------------------------------------------
class StaticChecks(unittest.TestCase):
    def test_every_file_of_the_step_exists_and_scripts_are_executable(self):
        for name in SCRIPTS + UNITS + ("chrome-policy.json", "aster-standing-orders.md", "bridge-env.template"):
            self.assertTrue((SETUP / name).is_file(), name)
        for name in SCRIPTS:
            self.assertTrue(os.access(SETUP / name, os.X_OK), "%s is not executable" % name)
            self.assertEqual((SETUP / name).read_text().splitlines()[0], "#!/bin/bash", name)

    def test_scripts_parse_with_bash_n(self):
        version = subprocess.run([BASH, "--version"], capture_output=True, text=True).stdout
        self.assertIn("version 3.2", version, "this check is meant to run under macOS /bin/bash 3.2")
        for name in SCRIPTS:
            r = subprocess.run([BASH, "-n", str(SETUP / name)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, "%s: %s" % (name, r.stderr))

    def test_scripts_avoid_bash4_only_syntax(self):
        # bash -n under 3.2 misses expansions and builtins that only fail when they run.
        patterns = {
            "|& pipe": r"\|&", "coproc": r"\bcoproc\b", "case fall-through": r";;&|(?<![;&]);&",
            "case modification": r"\$\{[A-Za-z_][A-Za-z0-9_]*(,,?|\^\^?)\}", "associative array": r"declare\s+-\w*A",
            "mapfile/readarray": r"\b(mapfile|readarray)\b", "nameref": r"(local|declare)\s+-n\b",
            "transformations": r"\$\{[^}]*@[QEPAaKk]\}", "wait -n": r"\bwait\s+-n\b", "&>> redirect": r"&>>",
            "EPOCH variables": r"\$\{?EPOCH(SECONDS|REALTIME)",
        }
        for name in SCRIPTS:
            text = (SETUP / name).read_text()
            for what, pattern in patterns.items():
                self.assertIsNone(re.search(pattern, text), "%s uses %s" % (name, what))

    def test_shellcheck(self):
        # It fails, rather than skips, without shellcheck: the machine gate counts a skip as a failure.
        shellcheck = shutil.which("shellcheck") or next(
            (p for p in ("/opt/homebrew/bin/shellcheck", "/usr/local/bin/shellcheck") if os.access(p, os.X_OK)), None)
        self.assertTrue(shellcheck, "shellcheck is not installed: brew install shellcheck")
        for name in SCRIPTS:
            r = subprocess.run([shellcheck, "-s", "bash", "-S", "warning", str(SETUP / name)],
                               capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, "%s:\n%s" % (name, r.stdout))

    def test_tools_are_called_by_bare_name(self):
        # The hermetic stubs only work when no script reaches for a tool by its absolute path.
        absolute = re.compile(r"(?<![\w.-])/(?:usr/)?(?:local/)?s?bin/(gcloud|curl|wget|sudo|apt-get|apt|dpkg|"
                              r"systemctl|loginctl|timedatectl|openclaw|ss|jq|useradd|visudo|gpg|python3?|pip3?|"
                              r"install|chown|sleep|ssh|scp)\b")
        for name in SCRIPTS:
            text = (SETUP / name).read_text()
            self.assertIsNone(absolute.search(text), "%s calls %s" % (name, (absolute.search(text) or [""])[0]))
            self.assertFalse("/opt/homebrew" in text or "google-cloud-sdk" in text, "%s names the SDK path" % name)

    def test_no_script_reads_prints_or_stores_a_model_key(self):
        model_key = re.compile(r"auth-profiles|authProfiles|auth_profiles|apiKey|api_key|_API_KEY|ANTHROPIC|"
                               r"OPENAI|GEMINI|GROQ|XAI_|\.openclaw/agents|\.openclaw/credentials", re.IGNORECASE)
        for name in SCRIPTS + ("bridge-env.template",):
            text = (SETUP / name).read_text()
            self.assertIsNone(model_key.search(text), "%s mentions %s" % (name, (model_key.search(text) or [""])[0]))
            assert_no_secret(self, text)
            if name != "connect-bridge.sh":
                self.assertNotIn("openclaw.json", text, name)
        # The one read of OpenClaw's config is the gateway token, by that exact jq filter, in connect-bridge.sh.
        bridge = (SETUP / "connect-bridge.sh").read_text()
        jq_calls = [line for line in bridge.splitlines() if re.search(r"(^|[\s(])jq\s", line)
                    and not line.lstrip().startswith("#")]
        self.assertTrue(jq_calls)
        for line in jq_calls:
            self.assertIn("'.gateway.auth.token | strings'", line)

    def test_no_secret_is_echoed(self):
        text = (SETUP / "connect-bridge.sh").read_text()
        code = [line for line in text.splitlines() if not line.lstrip().startswith("#")]
        joined = "\n".join(code)
        self.assertRegex(joined, r"(?m)^umask 077$", "the token step must run under umask 077")
        self.assertRegex(joined, r"(?m)^\s*read -rs [A-Za-z_]+", "a pasted token is read with read -rs (hidden)")
        first_umask = joined.index("umask 077")
        self.assertLess(first_umask, joined.index("read -rs"))
        self.assertLess(first_umask, joined.index("'.gateway.auth.token | strings'"))
        for name in SCRIPTS:
            script = (SETUP / name).read_text()
            self.assertIsNone(re.search(r"(?m)^\s*set\s+-[a-wyz]*x|set -o xtrace", script), "%s traces" % name)
        # The token only ever goes to a file: never echoed, never printed to the terminal or the log.
        for line in code:
            if re.search(r"\$\{?token\b", line):
                self.assertNotRegex(line, r"\becho\b", line)
                if re.search(r"\bprintf\b", line):
                    self.assertRegex(line, r'>\s*"\$[A-Za-z_]+"\s*$', line)  # into the temp token file only

    def test_systemd_units_match_the_design(self):
        def keys(name):
            pairs = []
            for line in (SETUP / name).read_text().splitlines():
                if "=" in line and not line.startswith(("#", ";", "[")):
                    k, _, v = line.partition("=")
                    pairs.append((k.strip(), v.strip()))
            return pairs
        bridge = keys("aster-bridge.service")
        for pair in [("User", "aster-bridge"), ("EnvironmentFile", "/etc/aster-bridge/bridge.env"),
                     ("ExecStart", "/opt/aster-bridge/venv/bin/python -m aster_bridge run"),
                     ("WorkingDirectory", "/opt/aster-bridge"), ("Restart", "always"), ("RestartSec", "5"),
                     ("RestartPreventExitStatus", "3"), ("RuntimeDirectory", "aster-bridge"),
                     ("RuntimeDirectoryMode", "0755"), ("NoNewPrivileges", "true"), ("ProtectSystem", "strict"),
                     ("ReadWritePaths", "/var/lib/aster-bridge"), ("PrivateTmp", "true"),
                     ("After", "network-online.target"), ("Wants", "network-online.target"),
                     ("WantedBy", "multi-user.target")]:
            self.assertIn(pair, bridge)
        service = keys("aster-openclaw-update.service")
        for pair in [("User", "claw"), ("Type", "oneshot"),
                     ("ExecStart", "/usr/bin/bash -lc /usr/local/lib/aster/openclaw-update.sh"),
                     ("StateDirectory", "aster-update")]:
            self.assertIn(pair, service)
        timer = keys("aster-openclaw-update.timer")
        for pair in [("OnCalendar", "*-*-* 04:00:00"), ("Persistent", "true"), ("RandomizedDelaySec", "10m"),
                     ("WantedBy", "timers.target")]:
            self.assertIn(pair, timer)

    def test_bridge_env_template_has_the_settings_and_no_secret(self):
        self.assertNotIn(".env", "bridge-env.template")  # the handoff's scan flags any path holding '.env'
        values = {}
        for line in (SETUP / "bridge-env.template").read_text().splitlines():
            if line and not line.startswith("#"):
                k, _, v = line.partition("=")
                values[k] = v
        self.assertEqual(values, {
            "ASTER_API_BASE": "https://aster-api-000000000000.europe-west2.run.app",
            "ASTER_ORIGIN": "https://aster-web.example.com",
            "OPENCLAW_GATEWAY_URL": "ws://127.0.0.1:18789",
            "OPENCLAW_GATEWAY_TOKEN_FILE": "/etc/aster-bridge/gateway.token",
            "ASTER_BRIDGE_STATE": "/var/lib/aster-bridge/state.json",
            "ASTER_BRIDGE_RUNTIME": "openclaw",
            "ASTER_BRIDGE_MAX_JOBS": "3",
            "ASTER_BRIDGE_EXEC": "auto",
            "ASTER_BRIDGE_IDLE_POLL": "long",
            "ASTER_BRIDGE_JOB_TOKEN_CAP": "2000000",
            "ASTER_BRIDGE_JOB_COST_CAP_USD": "5",  # the plan's flag table (B12): the runaway guard, about $5 a job
            "ASTER_BRIDGE_LOG": "info",
        })

    def test_standing_orders_repeat_the_job_message_rules(self):
        wire = WIRE.read_text()
        start = wire.index("Rules for Aster jobs:")
        rules = wire[start:wire.index("```", start)].strip()
        orders = (SETUP / "aster-standing-orders.md").read_text()
        self.assertTrue(orders.splitlines()[0].startswith("<!-- aster-standing-orders"), "the marker line comes first")
        self.assertIn(rules, orders)  # word for word, so the session rules and the job message never drift apart
        self.assertIn("Claude Code", orders)  # dev tools stay parked (founder, 24 Oct)
        assert_no_secret(self, orders)

    def test_the_standing_orders_are_one_block_pinned_to_its_version(self):
        orders = (SETUP / "aster-standing-orders.md").read_bytes()
        lines = orders.decode("utf-8").splitlines()
        m = re.match(r"<!-- aster-standing-orders v([0-9]+) ", lines[0])
        self.assertTrue(m, lines[0])
        # One block: the marker first, the end line last (a later kit replaces exactly these lines), neither in between.
        self.assertTrue(orders.endswith(b"\n" + ORDERS_END), "the end line comes last")
        self.assertEqual([n for n, line in enumerate(lines) if line.startswith("<!-- aster-standing-orders v")], [0])
        self.assertEqual([n for n, line in enumerate(lines) if line == ORDERS_END.decode().strip()], [len(lines) - 1])
        version = int(m.group(1))
        self.assertIn(version, ORDERS_SHA256, "v%d of the standing orders is new: pin its sha256 in ORDERS_SHA256" % version)
        self.assertEqual(hashlib.sha256(orders).hexdigest(), ORDERS_SHA256[version],
                         "the standing orders changed under v%d: bump the marker to v%d (machine-setup.sh replaces only "
                         "an older version, so the machine would keep the old text) and pin the new sha256"
                         % (version, version + 1))

    def test_chrome_policy_blocks_gateway_and_metadata(self):
        policy = json.loads((SETUP / "chrome-policy.json").read_text())
        self.assertIs(policy["AutofillCreditCardEnabled"], False)
        self.assertIs(policy["PaymentMethodQueryEnabled"], False)
        filters = policy["URLBlocklist"]

        def parse(f):
            scheme, sep, rest = f.partition("://")
            if not sep:
                scheme, rest = "", f
            hostport, slash, path = rest.partition("/")
            if hostport.startswith("["):
                host, _, port = hostport[1:].partition("]")
                port = port[1:] if port.startswith(":") else ""
                host = "[%s]" % host
            else:
                host, _, port = hostport.partition(":")
            return scheme, host, port, (slash + path) if slash else ""

        def blocked(url):
            # Chrome's URL filter format: optional scheme, exact host (or a domain and its subdomains), optional
            # port, and the path as a prefix. A trailing "/*" is not a wildcard there, so it would block nothing.
            u_scheme, u_host, u_port, u_path = parse(url)
            for f in filters:
                scheme, host, port, path = parse(f)
                host_ok = u_host == host or (not host.startswith("[") and u_host.endswith("." + host))
                if (scheme in ("", u_scheme) and host_ok and port in ("", u_port)
                        and u_path.startswith(path)):
                    return True
            return False

        for host in ("127.0.0.1", "localhost", "[::1]"):
            for scheme in ("http", "ws"):  # crit S22
                self.assertTrue(blocked("%s://%s:18789/" % (scheme, host)), (scheme, host))
                self.assertTrue(blocked("%s://%s:18789/__openclaw__/x" % (scheme, host)), (scheme, host))
        for url in ("http://169.254.169.254/computeMetadata/v1/", "http://metadata.google.internal/computeMetadata/v1/"):
            self.assertTrue(blocked(url), url)
        for url in ("https://www.google.com/travel/flights", "http://127.0.0.1:8080/", "https://www.skyscanner.net/"):
            self.assertFalse(blocked(url), url)

    def test_sudoers_selftest_rule_matches_the_updaters_command(self):
        # sudo lets claw run a command as aster-bridge without a password only when it matches the rule exactly (the
        # path and every argument). The rule is machine-setup.sh's; the command is the updater's (its unit runs it as
        # claw). If the two drift apart, the self-test is refused every night and every update is rolled back.
        rule = selftest_rule(self)
        sb = Sandbox(self)
        out = sb.run("openclaw-update.sh", "--dry-run").stdout
        sudo = [shlex.split(line[len("[dry-run] "):]) for line in out.splitlines() if line.startswith("[dry-run] sudo ")]
        self.assertEqual(sudo, [["sudo", "-n", "-u", rule["runas"]] + rule["command"]])
        unit = dict(line.split("=", 1) for line in (SETUP / "aster-openclaw-update.service").read_text().splitlines()
                    if "=" in line and not line.startswith("#"))
        self.assertEqual(unit["User"], rule["user"])
        self.assertEqual((rule["user"], rule["runas"]), ("claw", "aster-bridge"))
        # The command is the wrapper machine-setup.sh installs, with the self-test's quick mode.
        setup = Sandbox(self).run("machine-setup.sh", "--dry-run", "--continue").stdout
        self.assertIn("[dry-run] write %s (0755 root:root):" % rule["command"][0], setup)
        self.assertEqual(rule["command"][1:], ["selftest", "--quick"])

    def test_root_never_writes_where_claw_can(self):
        # With --no-sudo-for-agent claw must not get root. Root acting on a path claw controls (its home, its own
        # OpenClaw config, a fixed name in /tmp) would let a symlink there turn root's write or chown into claw's.
        text = (SETUP / "machine-setup.sh").read_text()
        step = "\n".join(line for line in shell_code(function_body(text, "standing_orders_step")).splitlines()
                         if not line.lstrip().startswith("say "))  # what it runs, not what it prints
        self.assertRegex(step, r'sudo -u "\$CLAW" -H bash -c')  # claw appends the standing orders itself
        for forbidden in (r">>", r"(?<![0-9&<])>\s*[\"$/]", r"\bchown\b", r"\binstall\b", r"\bmkdir\b", r"\btee\b",
                          r"\bcp\b", r"\bmv\b", r"\bln\b", r"\bgrep\b", r"\bcat\b"):
            self.assertIsNone(re.search(forbidden, step), "standing_orders_step (as root) uses %s" % forbidden)
        claw_side = shell_code(function_body(text, "append_orders_as_claw"))
        for forbidden in (r"\bsudo\b", r"\bchown\b", r"\bchmod\b"):
            self.assertIsNone(re.search(forbidden, claw_side), forbidden)
        # OpenClaw's config, in claw's home, is read as claw.
        bridge = shell_code((SETUP / "connect-bridge.sh").read_text())
        jq = [line for line in bridge.splitlines() if re.search(r"(^|[\s(])jq\s", line)]
        self.assertTrue(jq)
        for line in jq:
            self.assertRegex(line, r"sudo -u claw -H jq -er ")
        self.assertNotRegex(bridge, r"\[ -r \"\$openclaw_json\" \]")
        # No fixed names under /tmp (the kit's own /tmp/aster-setup is only named in messages).
        for name in ("machine-setup.sh", "connect-bridge.sh"):
            code = shell_code((SETUP / name).read_text())
            self.assertIsNone(re.search(r"/tmp/(?!aster-setup)", code), name)

    def test_every_apt_get_goes_through_the_quiet_wrapper(self):
        # A question from apt, debconf, apt-listchanges or a changed config file would stop the setup on the VM, and a
        # fresh VM's own apt jobs hold apt's locks for a while: every apt-get goes through apt_get().
        text = (SETUP / "machine-setup.sh").read_text()
        outside = shell_code(text.replace(function_body(text, "apt_get"), ""))
        self.assertIsNone(re.search(r"\bapt-get\b", outside), "an apt-get outside apt_get()")
        out = dry_output(self, "machine-setup.sh")
        apt = [shlex.split(line[len("[dry-run] "):]) for line in out.splitlines()
               if line.startswith("[dry-run] ") and not line.startswith("[dry-run]   |") and "apt-get" in line]
        self.assertGreaterEqual(len(apt), 5)  # update, upgrade, install; Chrome's update and install
        for cmd in apt:
            self.assertEqual(cmd[:4], ["env", "DEBIAN_FRONTEND=noninteractive", "APT_LISTCHANGES_FRONTEND=none",
                                       "apt-get"], cmd)
            for option in ("DPkg::Lock::Timeout=300", "Dpkg::Options::=--force-confdef",
                           "Dpkg::Options::=--force-confold"):
                self.assertIn(option, cmd)


# ---------------------------------------------------------------------------------------------------------------------
class DryRuns(unittest.TestCase):
    """--dry-run prints every command and invokes nothing: not gcloud, not even a describe."""

    def dry(self, script: str, *args: str) -> str:
        return dry_output(self, script, *args)

    def test_every_script_has_help_and_a_dry_run_that_invokes_nothing(self):
        for name in SCRIPTS:
            sb = Sandbox(self)
            r = sb.run(name, "--help")
            self.assertEqual(r.returncode, 0, "%s --help: %s" % (name, r.stdout))
            self.assertIn("--dry-run", r.stdout, name)
            self.assertEqual(sb.calls(), [], name)
        self.dry("gcp-create-machine.sh")
        self.dry("gcp-copy-files.sh", "--project", TEST_PROJECT)
        for mode in ((), ("--continue",), ("--bridge-only",), ("--no-sudo-for-agent",)):
            self.dry("machine-setup.sh", *mode)
        self.dry("connect-bridge.sh")
        self.dry("openclaw-update.sh")

    def test_mac_scripts_dry_run_invoke_nothing(self):
        out = self.dry("gcp-create-machine.sh", "--project", TEST_PROJECT)
        cmds = dry_run_commands(out)
        self.assertGreaterEqual(len(cmds), 25)  # a check and a create for each of the 14 resources, and the reads
        out = self.dry("gcp-copy-files.sh", "--project", TEST_PROJECT)
        self.assertTrue(dry_run_commands(out))
        # Without --project the dry run names an example project and says a real run looks for the labelled one.
        out = self.dry("gcp-create-machine.sh")
        self.assertRegex(out, r"aster-machine-\d{8}-[0-9a-f]{4}")

    def test_create_dry_run_prints_the_cost_before_any_command(self):
        out = self.dry("gcp-create-machine.sh", "--project", TEST_PROJECT)
        first_command = out.index("[dry-run] ")
        self.assertLess(out.index("a month"), first_command)
        self.assertLess(out.index("$126"), first_command)
        for name, args in (("gcp-copy-files.sh", ("--project", TEST_PROJECT)), ("machine-setup.sh", ()),
                           ("connect-bridge.sh", ()), ("openclaw-update.sh", ())):
            out = self.dry(name, *args)
            self.assertLess(out.lower().index("cost"), out.index("[dry-run] "), name)

    def test_create_dry_run_follows_design_section_6(self):
        out = self.dry("gcp-create-machine.sh", "--project", TEST_PROJECT)
        cmds = [" ".join(c) for c in dry_run_commands(out)]
        joined = "\n".join(cmds)

        def one(prefix):
            found = [c for c in cmds if c.startswith(prefix)]
            self.assertEqual(len(found), 1, prefix)
            return found[0]

        self.assertIn("gcloud projects create %s" % TEST_PROJECT, joined)
        self.assertIn("gcloud billing projects link %s" % TEST_PROJECT, joined)
        enable = one("gcloud services enable")
        for api in sorted(REQUIRED_APIS):
            self.assertIn(api, enable)
        sa = "aster-machine@%s.iam.gserviceaccount.com" % TEST_PROJECT
        grants = [c for c in cmds if c.startswith("gcloud projects add-iam-policy-binding")]
        self.assertEqual(sorted(re.search(r"--role=(\S+)", g).group(1) for g in grants),
                         ["roles/logging.logWriter", "roles/monitoring.metricWriter"])
        for g in grants:
            self.assertIn("gcloud projects add-iam-policy-binding %s " % TEST_PROJECT, g)
            self.assertIn("--member=serviceAccount:%s" % sa, g)
        self.assertIn("--subnet-mode=custom", one("gcloud compute networks create aster-vpc"))
        subnet = one("gcloud compute networks subnets create aster-subnet")
        for flag in ("--network=aster-vpc", "--region=%s" % REGION, "--range=10.20.0.0/24",
                     "--enable-private-ip-google-access"):
            self.assertIn(flag, subnet)
        self.assertIn("--network=aster-vpc", one("gcloud compute routers create aster-nat-router"))
        nat = one("gcloud compute routers nats create aster-nat")
        for flag in ("--router=aster-nat-router", "--auto-allocate-nat-external-ips", "--nat-all-subnet-ip-ranges"):
            self.assertIn(flag, nat)
        fw = one("gcloud compute firewall-rules create aster-allow-iap-ssh")
        for flag in ("--direction=INGRESS", "--action=ALLOW", "--rules=tcp:22", "--source-ranges=35.235.240.0/20",
                     "--target-tags=aster-machine", "--network=aster-vpc"):
            self.assertIn(flag, fw)
        self.assertEqual(len([c for c in cmds if c.startswith("gcloud compute firewall-rules create")]), 1)
        snap = one("gcloud compute resource-policies create snapshot-schedule aster-machine-daily")
        for flag in ("--max-retention-days=7", "--daily-schedule", "--on-source-disk-delete=keep-auto-snapshots",
                     "--storage-location=%s" % REGION, "--region=%s" % REGION):
            self.assertIn(flag, snap)
        start = re.search(r"--start-time=(\d\d):(\d\d)", snap)
        self.assertEqual(start.group(2), "00", "the Compute API takes snapshot start times on the hour")
        self.assertIn(start.group(1), ("00", "04", "08", "12", "16", "20"))
        vm = one("gcloud compute instances create %s" % VM)
        for flag in ("--zone=%s" % ZONE, "--machine-type=e2-standard-4", "--subnet=aster-subnet", "--no-address",
                     "--image-project=debian-cloud", "--boot-disk-size=100GB", "--boot-disk-type=pd-balanced",
                     "--tags=aster-machine", "--service-account=%s" % sa, "--scopes=logging-write,monitoring-write",
                     "--shielded-secure-boot", "--shielded-vtpm", "--shielded-integrity-monitoring",
                     "--maintenance-policy=MIGRATE", "--metadata=enable-oslogin=TRUE,block-project-ssh-keys=TRUE",
                     "--labels=app=aster,role=machine"):
            self.assertIn(flag, vm)
        self.assertRegex(vm, r"--image-family=debian-1[23]\b")
        self.assertNotIn("address=", vm.replace("--no-address", ""))
        self.assertIn("--resource-policies=aster-machine-daily",
                      one("gcloud compute disks add-resource-policies %s" % VM))
        self.assertIn("describe-from-family debian-13", joined)  # Debian 13 first, 12 as the fallback
        # Read before every create: idempotent.
        for describe in ("gcloud projects describe", "gcloud compute networks describe aster-vpc",
                         "gcloud compute instances describe %s" % VM, "gcloud compute disks describe %s" % VM,
                         "gcloud compute routers nats describe aster-nat"):
            self.assertIn(describe, joined)

    def test_create_dry_run_enables_every_api_before_first_use(self):
        # A new project has none of these APIs: the service account needs IAM, the network and the VM need Compute
        # Engine, SSH through IAP needs IAP, the VM's login needs OS Login, and the service account's two roles write to
        # Logging and Monitoring. One enable call names them all, after the billing link (Compute Engine needs billing)
        # and before the first call that uses one, and the script waits until they answer.
        out = self.dry("gcp-create-machine.sh", "--project", TEST_PROJECT)
        cmds = dry_run_commands(out)

        def first(test):
            return next(i for i, c in enumerate(cmds) if test(c))

        enables = [i for i, c in enumerate(cmds) if c[1:3] == ["services", "enable"]]
        self.assertEqual(len(enables), 1)
        enable = enables[0]
        self.assertEqual({a for a in cmds[enable][3:] if not a.startswith("--")}, REQUIRED_APIS)
        self.assertLess(first(lambda c: c[1:4] == ["billing", "projects", "link"]), enable)
        service_account = first(lambda c: c[1:3] == ["iam", "service-accounts"] and c[3] in ("describe", "create"))
        compute = first(lambda c: c[1] == "compute" and c[2:4] != ["regions", "describe"]
                        and "--project=debian-cloud" not in c)
        policy = first(lambda c: c[1:3] in (["projects", "get-iam-policy"], ["projects", "add-iam-policy-binding"]))
        for what, at in (("the service account", service_account), ("Compute Engine", compute),
                         ("the project's IAM policy", policy)):
            self.assertLess(enable, at, what)
        wait = cmds[enable + 1:service_account]
        self.assertIn(["gcloud", "services", "list", "--enabled", "--project=%s" % TEST_PROJECT,
                       "--format=value(config.name)"], wait)
        self.assertTrue(any(c[1:4] == ["iam", "service-accounts", "list"] for c in wait), wait)
        self.assertTrue(any(c[1:4] == ["compute", "regions", "describe"] for c in wait), wait)

    def test_create_dry_run_pins_the_project_labels_and_the_lookup_filter(self):
        # A re-run finds the machine project by these labels alone (mutations M1, M2): the create sets them, and the
        # lookup asks for exactly them, among active projects.
        cmds = dry_run_commands(self.dry("gcp-create-machine.sh"))  # no --project, so the lookup runs
        lookups = [c for c in cmds if c[1:3] == ["projects", "list"]]
        self.assertEqual(len(lookups), 1)
        self.assertIn("--filter=%s" % PROJECT_FILTER, lookups[0])
        creates = [c for c in cmds if c[1:3] == ["projects", "create"]]
        self.assertEqual(len(creates), 1)
        self.assertIn("--labels=app=aster,role=machine", creates[0])

    def test_every_gcloud_command_names_the_machine_project(self):
        # gcloud's default project on this Mac may well be the Aster project, so it must never be used implicitly.
        out = self.dry("gcp-create-machine.sh", "--project", TEST_PROJECT)
        out += self.dry("gcp-copy-files.sh", "--project", TEST_PROJECT)
        cmds = dry_run_commands(out)
        self.assertTrue(cmds)
        for cmd in cmds:
            text = " ".join(cmd)
            positional = [a for a in cmd[1:] if not a.startswith("--")]
            if positional[:2] == ["projects", "list"]:
                continue
            if positional[:1] == ["projects"] or positional[:1] == ["billing"]:
                target = positional[2] if positional[0] == "projects" else positional[3]
                if target == ASTER_PROJECT:
                    self.assertEqual(cmd, ["gcloud", "billing", "projects", "describe", ASTER_PROJECT,
                                           "--format=value(billingAccountName)"], "only a read of its billing")
                else:
                    self.assertEqual(target, TEST_PROJECT, text)
                continue
            if positional[:3] == ["compute", "images", "describe-from-family"]:
                self.assertIn("--project=debian-cloud", cmd)
                continue
            self.assertIn("--project=%s" % TEST_PROJECT, cmd, text)
            self.assertNotIn(ASTER_PROJECT, text)

    def test_copy_dry_run_goes_over_iap(self):
        out = self.dry("gcp-copy-files.sh", "--project", TEST_PROJECT)
        cmds = [c for c in dry_run_commands(out)]
        scp = [c for c in cmds if c[1:3] == ["compute", "scp"]]
        self.assertEqual(len(scp), 1)
        for flag in ("--tunnel-through-iap", "--recurse", "--zone=%s" % ZONE, "--project=%s" % TEST_PROJECT,
                     "%s:/tmp/aster-setup/" % VM):
            self.assertIn(flag, scp[0])
        ssh = [c for c in cmds if c[1:3] == ["compute", "ssh"]]
        self.assertTrue(ssh and all("--tunnel-through-iap" in c for c in ssh))
        self.assertIn("machine-setup.sh", out)

    def test_copy_dry_run_says_whether_a_real_run_would_stop_for_an_ssh_key(self):
        out = self.dry("gcp-copy-files.sh", "--project", TEST_PROJECT)  # this sandbox's HOME has no gcloud key
        self.assertIn("google_compute_engine", out)
        self.assertIn("--allow-new-ssh-key", out)
        for present in SSH_KEY_FILES:  # half a key stops a real run whatever the flags
            sb = Sandbox(self)
            give_ssh_key(sb, (present,))
            r = sb.run("gcp-copy-files.sh", "--dry-run", "--project", TEST_PROJECT, "--allow-new-ssh-key")
            self.assertEqual(r.returncode, 0, r.stdout)
            self.assertEqual(sb.calls(), [])
            self.assertIn("even with --allow-new-ssh-key", r.stdout)

    def test_machine_setup_dry_runs_cover_section_6_3(self):
        first = self.dry("machine-setup.sh")
        for text in ("timedatectl set-timezone Europe/London", "apt-get update", "upgrade",
                     "unattended-upgrades apt-listchanges ca-certificates curl gnupg jq git python3 python3-venv "
                     "fonts-liberation", 'Automatic-Reboot "true"', 'Automatic-Reboot-Time "04:30"',
                     "/etc/apt/keyrings/google-chrome.gpg", "https://dl.google.com/linux/chrome/deb/ stable main",
                     "google-chrome-stable", "/etc/opt/chrome/policies/managed/aster.json",
                     "useradd --create-home --shell /bin/bash claw", "--shell /usr/sbin/nologin aster-bridge",
                     "/etc/sudoers.d/90-aster-claw", "NOPASSWD", "loginctl enable-linger claw",
                     "https://openclaw.ai/install.sh", "openclaw onboard --install-daemon", "--continue"):
            self.assertIn(text, first)
        self.assertNotIn("openclaw config set", first)  # the freedom settings wait for --continue
        no_sudo = self.dry("machine-setup.sh", "--no-sudo-for-agent")
        self.assertNotIn("claw ALL=(ALL", no_sudo)
        self.assertIn("rm -f /etc/sudoers.d/90-aster-claw", no_sudo)
        cont = self.dry("machine-setup.sh", "--continue")
        for text in ("openclaw gateway status --deep --json", "openclaw health", "tools.exec.host gateway",
                     "tools.exec.mode full", "tools.exec.strictInlineEval false", "exec-policy preset yolo",
                     "agents.defaults.userTimezone Europe/London", "browser.executablePath /usr/bin/google-chrome",
                     "update.channel extended-stable", "update.auto.enabled false", "openclaw gateway restart",
                     "agents.defaults.workspace", "AGENTS.md", "python3 -m venv /opt/aster-bridge/venv",
                     "requirements.txt", "/usr/local/bin/aster-bridge", "/etc/aster-bridge/bridge.env",
                     "/var/lib/aster-bridge", "aster-bridge.service", "openclaw-update.sh", "connect-bridge.sh",
                     "systemctl enable --now aster-bridge", "systemctl enable --now aster-openclaw-update.timer"):
            self.assertIn(text, cont)
        self.assertNotIn("apt-get", cont)
        bridge_only = self.dry("machine-setup.sh", "--bridge-only")
        self.assertIn("systemctl try-restart aster-bridge", bridge_only)
        self.assertIn("python3 -m venv /opt/aster-bridge/venv", bridge_only)
        self.assertNotIn("openclaw config set", bridge_only)
        self.assertNotIn("useradd", bridge_only)

    def test_the_bridge_update_brings_the_standing_orders_up_to_date_first(self):
        # The founder's VM gets a new kit through gcp-copy-files.sh and --bridge-only (DEPLOY_NEXT's pairing note): that
        # run is what replaces its 25 Oct standing orders, before it changes anything else. It adds none of its own.
        out = self.dry("machine-setup.sh", "--bridge-only")
        self.assertIn("(as claw) openclaw config get agents.defaults.workspace", out)
        self.assertIn("replace an older version of", out)
        self.assertIn("add none", out)
        self.assertLess(out.index("agents.defaults.workspace"), out.index("python3 -m venv /opt/aster-bridge/venv"))
        cont = self.dry("machine-setup.sh", "--continue")
        self.assertIn("if it has none, or replace an older version", cont)
        self.assertNotIn("add none", cont)

    def test_connect_bridge_dry_run(self):
        out = self.dry("connect-bridge.sh")
        for text in ("jq -er '.gateway.auth.token | strings' /home/claw/.openclaw/openclaw.json",
                     "/etc/aster-bridge/gateway.token", "0600", "umask 077", "read -rs",
                     "sudo -u aster-bridge /usr/local/bin/aster-bridge pair", "systemctl enable --now aster-bridge",
                     "systemctl enable --now aster-openclaw-update.timer",
                     "sudo -u aster-bridge /usr/local/bin/aster-bridge selftest"):
            self.assertIn(text, out)

    def test_updater_dry_run(self):
        out = self.dry("openclaw-update.sh")
        for text in ("/run/aster-bridge/busy", "openclaw backup create --output", "--verify",
                     "openclaw update --channel extended-stable --yes", "openclaw --version", "openclaw health",
                     "openclaw gateway status --deep --json", "openclaw doctor --lint --json",
                     "aster-bridge selftest --quick", "openclaw update --tag", "/var/lib/aster-update/status"):
            self.assertIn(text, out)


# ---------------------------------------------------------------------------------------------------------------------
class AsterProjectRefusals(unittest.TestCase):
    def test_create_refuses_the_aster_project(self):
        for args, env in ((("--dry-run", "--project", ASTER_PROJECT), None),
                          (("--project=%s" % ASTER_PROJECT, "--yes"), None),
                          (("--dry-run",), {"ASTER_MACHINE_PROJECT": ASTER_PROJECT})):
            sb = Sandbox(self)
            sb.fake("gcloud", FAKE_GCLOUD)
            r = sb.run("gcp-create-machine.sh", *args, extra_env=env)
            self.assertNotEqual(r.returncode, 0, args)
            self.assertIn(ASTER_PROJECT, r.stdout)
            self.assertIn("refus", r.stdout.lower())
            self.assertEqual(sb.calls(), [], args)

    def test_copy_refuses_the_aster_project_and_needs_a_project(self):
        for args in (("--project", ASTER_PROJECT), ("--dry-run", "--project", ASTER_PROJECT), (ASTER_PROJECT,), ()):
            sb = Sandbox(self)
            r = sb.run("gcp-copy-files.sh", *args)
            self.assertNotEqual(r.returncode, 0, args)
            self.assertEqual(sb.calls(), [], args)

    def test_machine_setup_refuses_a_vm_in_the_aster_project(self):
        sb = Sandbox(self)
        root = vm_root(sb, project=ASTER_PROJECT)
        r = sb.run("machine-setup.sh", "--preflight-only", extra_env={"ASTER_SETUP_TEST_ROOT": str(root)})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn(ASTER_PROJECT, r.stdout)
        self.assertEqual(sb.calls(), [])

    def test_connect_bridge_refuses_a_vm_in_the_aster_project(self):
        sb = Sandbox(self)
        root = vm_root(sb, project=ASTER_PROJECT)
        (root / "etc" / "aster-bridge").mkdir(parents=True)
        sb.fake("jq", FAKE_JQ)
        r = sb.run("connect-bridge.sh", "--token-only", stdin=SYNTHETIC_TOKEN + "\n",
                   extra_env={"ASTER_SETUP_TEST_ROOT": str(root)})
        self.assertNotEqual(r.returncode, 0)
        self.assertFalse((root / "etc" / "aster-bridge" / "gateway.token").exists())
        self.assertEqual(sb.calls(), [])

    def test_updater_never_touches_google_cloud(self):
        text = (SETUP / "openclaw-update.sh").read_text()
        self.assertFalse("gcloud" in text or "metadata.google.internal" in text, "the updater reaches for the cloud")

    def test_gcloud_wrapper_refuses_the_aster_project_in_any_call(self):
        # The second layer: every gcloud call in the Mac scripts passes this wrapper, which refuses the Aster project
        # even when a bug feeds it past the early project check.
        driver = """ASTER_PROJECT=your-aster-project; DRY_RUN=0; exec 3>&1
eval "$(sed -n -e '/^refuse_aster() {/,/^}/p' -e '/^quote_args() {/,/^}/p' -e '/^gcloud() {/,/^}/p' "$SCRIPT")"
gcloud "$@"
"""
        refused = (["compute", "instances", "create", VM, "--project=%s" % ASTER_PROJECT],
                   ["projects", "add-iam-policy-binding", ASTER_PROJECT, "--role=roles/owner"],
                   ["projects", "describe", ASTER_PROJECT, "--format=value(projectId)"],
                   ["billing", "projects", "link", ASTER_PROJECT, "--billing-account=%s" % SYNTHETIC_BILLING],
                   ["iam", "service-accounts", "create", "x", "--project=%s" % ASTER_PROJECT])
        billing_read = ["billing", "projects", "describe", ASTER_PROJECT, "--format=value(billingAccountName)"]
        for name in MAC_SCRIPTS:
            for args in refused + ((billing_read,) if name == "gcp-copy-files.sh" else ()):
                sb = Sandbox(self)
                r = subprocess.run([BASH, "-c", driver, "driver", *args], env=sb.env({"SCRIPT": str(SETUP / name)}),
                                   capture_output=True, text=True, timeout=30)
                self.assertEqual(r.returncode, 3, (name, args, r.stdout, r.stderr))
                self.assertIn("Refusing", r.stderr)
                self.assertEqual(sb.calls(), [], (name, args))
        sb = Sandbox(self)  # the one call allowed to name it: the read of its billing account (it reaches gcloud)
        r = subprocess.run([BASH, "-c", driver, "driver", *billing_read],
                           env=sb.env({"SCRIPT": str(SETUP / "gcp-create-machine.sh")}), capture_output=True, text=True)
        self.assertEqual(sb.calls(), ["gcloud " + " ".join(billing_read)])

    def test_a_labelled_aster_project_is_never_adopted(self):
        sb = use_cloud(Sandbox(self), cloud_state(projects={ASTER_PROJECT: MACHINE_LABELS}))
        r = sb.run("gcp-create-machine.sh", "--yes")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("Refusing", r.stdout)
        self.assertEqual([c for c in sb.calls() if "WRITE" in c], [])
        self.assertEqual([c for c in sb.calls() if ASTER_PROJECT in c], [])


# ---------------------------------------------------------------------------------------------------------------------
class CreateWithFakeGcloud(unittest.TestCase):
    """Real runs (not dry runs) against the stand-in gcloud: idempotent, cost first, the Aster project read once."""

    def writes(self, sb):
        return [c for c in sb.calls() if c.startswith("gcloud WRITE")]

    def index_of(self, sb, prefix):
        calls = sb.calls()
        return next(i for i, c in enumerate(calls) if c.startswith(prefix))

    def test_create_is_idempotent_and_prints_the_cost_before_creating(self):
        sb = use_cloud(Sandbox(self))
        r = sb.run("gcp-create-machine.sh", "--yes")
        self.assertEqual(r.returncode, 0, r.stdout)
        writes = self.writes(sb)
        self.assertEqual(len(writes), 14, "\n".join(writes))  # every resource of design §6.1, once
        self.assertLess(r.stdout.index("a month"), r.stdout.index("FAKE-GCLOUD WRITE"))
        project = re.search(r"gcloud WRITE projects create (aster-machine-\d{8}-[0-9a-f]{4})\b", writes[0]).group(1)
        self.assertIn(project, r.stdout)
        own_lines = "\n".join(line for line in r.stdout.splitlines() if not line.startswith("FAKE-GCLOUD"))
        self.assertNotIn(SYNTHETIC_BILLING, own_lines)  # the script shows the billing account masked
        assert_no_secret(self, r.stdout)
        # The Aster project: one read of its billing account, nothing else.
        aster = [c for c in sb.calls() if ASTER_PROJECT in c]
        self.assertEqual(aster, ["gcloud READ billing projects describe %s --format=value(billingAccountName)"
                                 % ASTER_PROJECT])
        # The project carries the labels a re-run looks for (mutation M1).
        self.assertEqual(cloud_now(sb)["projects"], {project: {"labels": MACHINE_LABELS, "lifecycleState": "ACTIVE"}})
        # A second run finds the project by its labels (the stand-in applies the filter) and creates nothing.
        sb.clear_calls()
        r = sb.run("gcp-create-machine.sh", "--yes")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(self.writes(sb), [])
        self.assertIn("%s (found by its labels" % project, r.stdout)
        self.assertNotIn("FAKE-GCLOUD WRITE", r.stdout)
        self.assertEqual(list(cloud_now(sb)["projects"]), [project])  # never a second project

    def test_a_rerun_adopts_only_the_labelled_active_machine_project(self):
        # Projects that share only some of the labels, or are being deleted, are not the machine (mutation M2: a
        # looser or different lookup filter finds two, or none, and the run stops or makes a second project).
        real = "aster-machine-20261001-aaaa"
        projects = {real: MACHINE_LABELS,
                    "aster-machine-20260901-bbbb": {"labels": MACHINE_LABELS, "lifecycleState": "DELETE_REQUESTED"},
                    "aster-check-20261001-cccc": {"app": "aster", "role": "check-b"},
                    "other-machine-dddd": {"app": "other", "role": "machine"},
                    "no-labels-eeee": {}}
        sb = use_cloud(Sandbox(self), cloud_state(projects=projects))
        r = sb.run("gcp-create-machine.sh", "--yes")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("%s (found by its labels" % real, r.stdout)
        writes = self.writes(sb)
        self.assertFalse([w for w in writes if " projects create " in w], writes)
        for w in writes:
            self.assertRegex(w, r"(--project=| )%s\b" % real, w)  # everything goes into the adopted project
        self.assertEqual(sorted(cloud_now(sb)["projects"]), sorted(projects))

    def test_two_machine_projects_stop_the_run_before_anything(self):
        projects = {"aster-machine-20261001-aaaa": MACHINE_LABELS, "aster-machine-20261002-bbbb": MACHINE_LABELS}
        sb = use_cloud(Sandbox(self), cloud_state(projects=projects))
        r = sb.run("gcp-create-machine.sh", "--yes")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.writes(sb), [])
        # One exact command per project, to carry on with the one that is the machine.
        self.assertEqual(sorted(carry_on_commands(r.stdout)),
                         [[str(SETUP / "gcp-create-machine.sh"), "--project", p, "--yes"] for p in sorted(projects)])

    def test_create_resumes_a_half_made_machine(self):
        state = cloud_state(projects={TEST_PROJECT: MACHINE_LABELS}, billing=[TEST_PROJECT],
                            services={TEST_PROJECT: sorted(REQUIRED_APIS)},
                            keys=["sa aster-machine@%s.iam.gserviceaccount.com" % TEST_PROJECT,
                                  "%s|compute networks aster-vpc" % TEST_PROJECT])
        sb = use_cloud(Sandbox(self), state)
        r = sb.run("gcp-create-machine.sh", "--project", TEST_PROJECT, "--yes")
        self.assertEqual(r.returncode, 0, r.stdout)
        made = [c.split()[2:5] for c in self.writes(sb)]
        self.assertNotIn(["projects", "create", TEST_PROJECT], made)
        self.assertEqual(len(self.writes(sb)), 14 - 5)
        self.assertFalse(any(c.startswith("gcloud WRITE compute networks create aster-vpc") for c in sb.calls()))

    def test_a_project_an_older_run_left_without_iam_is_finished(self):
        # The first version enabled only Compute Engine, IAP and OS Login, so its service-account step failed: a re-run
        # enables the rest before it makes the service account.
        state = cloud_state(projects={TEST_PROJECT: MACHINE_LABELS}, billing=[TEST_PROJECT],
                            services={TEST_PROJECT: ["compute.googleapis.com", "iap.googleapis.com",
                                                     "oslogin.googleapis.com"]})
        sb = use_cloud(Sandbox(self), state)
        r = sb.run("gcp-create-machine.sh", "--project", TEST_PROJECT, "--yes")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(set(cloud_now(sb)["services"][TEST_PROJECT]), REQUIRED_APIS)
        self.assertLess(self.index_of(sb, "gcloud WRITE services enable"),
                        self.index_of(sb, "gcloud WRITE iam service-accounts create"))
        self.assertEqual(len([c for c in sb.calls() if c.startswith("gcloud WRITE iam service-accounts create")]), 1)

    def test_create_waits_until_newly_enabled_apis_answer(self):
        # An API answers a moment after it is enabled: the script waits for that before it makes the service account.
        sb = use_cloud(Sandbox(self), apis_settle_calls=2)
        sb.succeed("sleep")
        r = sb.run("gcp-create-machine.sh", "--yes")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(len(self.writes(sb)), 14, "\n".join(self.writes(sb)))
        calls = sb.calls()
        sleeps = [i for i, c in enumerate(calls) if c == "sleep 10"]
        self.assertEqual(len(sleeps), 2, calls)
        creates = [i for i, c in enumerate(calls) if c.startswith("gcloud WRITE iam service-accounts create")]
        self.assertEqual(len(creates), 1)
        self.assertLess(sleeps[-1], creates[0])

    def grants(self, sb) -> list[str]:
        return [c for c in sb.calls() if c.startswith("gcloud WRITE projects add-iam-policy-binding")]

    def test_role_grants_wait_for_a_new_service_account(self):
        # A new service account takes a minute or more to become usable: until then add-iam-policy-binding says it does
        # not exist. The two grants are tried again, 15 s apart, for longer than that (here the first 5 tries fail; the
        # earlier 3 tries, 20 s apart, gave up after about 45 s).
        sb = use_cloud(Sandbox(self), sa_settle_calls=5)
        sb.succeed("sleep")
        r = sb.run("gcp-create-machine.sh", "--yes")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("does not exist", r.stdout)  # gcloud's reason shows
        self.assertEqual(len(self.grants(sb)), 5 + 2, "\n".join(self.grants(sb)))
        self.assertEqual(sorted(role for _, role, _ in cloud_now(sb)["bindings"]),
                         ["roles/logging.logWriter", "roles/monitoring.metricWriter"])
        self.assertEqual([c for c in sb.calls() if c.startswith("sleep ")], ["sleep 15"] * 5)
        self.assertEqual(len(self.writes(sb)), 14 + 5)

    def test_role_grants_that_never_work_stop_after_a_bounded_wait(self):
        # The wait is bounded: 10 tries 15 s apart (over 2 minutes), then a plain stop. Nothing after the roles is made.
        sb = use_cloud(Sandbox(self), sa_settle_calls=999)
        sb.succeed("sleep")
        r = sb.run("gcp-create-machine.sh", "--yes")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertEqual(len(self.grants(sb)), 10, "\n".join(self.grants(sb)))
        self.assertEqual([c for c in sb.calls() if c.startswith("sleep ")], ["sleep 15"] * 9)
        self.assertIn("after 10 tries", r.stdout)
        self.assertFalse([c for c in sb.calls() if c.startswith("gcloud WRITE compute ")])
        self.assertEqual(cloud_now(sb)["bindings"], [])

    def test_every_call_keeps_quota_legacy_and_prompts_off(self):
        # A guard, not a fix: in SDK 590 the projects, billing, services, compute and iam command groups already send no
        # quota project (each group's DisableUserProjectQuota sets LEGACY as a fallback), but an explicit
        # billing/quota_project (gcloud config, the environment, --billing-project) outranks that fallback. The script
        # exports CLOUDSDK_BILLING_QUOTA_PROJECT=LEGACY, which outranks a config value, so one someone sets later (the
        # Aster project, say) cannot make these calls bill it. Prompts are off throughout.
        sb = use_cloud(Sandbox(self))
        (sb.gcloud_config / "properties").write_text("[billing]\nquota_project = %s\n" % ASTER_PROJECT)
        r = sb.run("gcp-create-machine.sh", "--yes", extra_env={"CLOUDSDK_BILLING_QUOTA_PROJECT": ASTER_PROJECT})
        self.assertEqual(r.returncode, 0, r.stdout)
        settings = gcloud_settings(sb)
        self.assertGreaterEqual(len(settings), 25)
        for s in settings:
            self.assertEqual((s["quota_project"], s["prompts_off"]), ("LEGACY", "1"), s)

    def test_create_without_yes_or_a_terminal_creates_nothing(self):
        sb = use_cloud(Sandbox(self))
        r = sb.run("gcp-create-machine.sh")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.writes(sb), [])
        self.assertIn("--yes", r.stdout)
        self.assertIn("a month", r.stdout)

    def test_create_takes_an_explicit_billing_account_without_reading_the_aster_project(self):
        sb = use_cloud(Sandbox(self))
        r = sb.run("gcp-create-machine.sh", "--project", TEST_PROJECT, "--billing-account", SYNTHETIC_BILLING, "--yes")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual([c for c in sb.calls() if ASTER_PROJECT in c], [])
        self.assertIn("gcloud WRITE billing projects link %s --billing-account=%s" % (TEST_PROJECT, SYNTHETIC_BILLING),
                      sb.calls())

    SCRIPT = str(SETUP / "gcp-create-machine.sh")  # $0 as the tests run it, so the printed command starts with it

    def new_project(self, out: str) -> str:
        return re.search(r"(?m)^Project: (aster-machine-\d{8}-[0-9a-f]{4}) \(new\)$", out).group(1)

    def test_every_stop_gives_the_exact_command_to_carry_on(self):
        # Google's project list is eventually consistent: seconds after a stop, a bare re-run may not find the new
        # project by its labels yet, and would make a second one. So once the project is known, every stop ends with the
        # exact command that carries on with it: --project <id> --yes. (The stand-in hides a new project from one list.)
        for why, cfg, args in (("APIs that never answer", {"apis_settle_calls": 999}, ("--yes",)),
                               ("role grants that never work", {"sa_settle_calls": 999}, ("--yes",)),
                               ("no terminal and no --yes", {}, ())):
            sb = use_cloud(Sandbox(self), projects_list_lag=1, **cfg)
            sb.succeed("sleep")
            r = sb.run("gcp-create-machine.sh", *args)
            self.assertEqual(r.returncode, 1, (why, r.stdout))
            self.assertIn("Stopped: ", r.stdout, why)
            project = self.new_project(r.stdout)
            command = [self.SCRIPT, "--project", project, "--yes"]
            self.assertEqual(carry_on_commands(final_lines(r.stdout, 2)), [command], (why, r.stdout))
            if why == "APIs that never answer":  # the hazard: a bare re-run, while the list still hides the project
                bare = use_cloud(Sandbox(self), cloud_now(sb), projects_list_lag=1)
                bare.succeed("sleep")
                bare.run("gcp-create-machine.sh", "--yes")
                self.assertEqual(len(cloud_now(bare)["projects"]), 2, "the stand-in no longer shows the hazard")
            # A few minutes later (the APIs answer, the account is usable), the printed command carries on with that
            # project and makes no second one.
            state = cloud_now(sb)
            state["settling"], state["sa_settling"] = {}, {}
            (sb.stubs / "gcloud-state.json").write_text(json.dumps(state))
            (sb.stubs / "gcloud-fake.json").write_text(json.dumps({"projects_list_lag": 1}))
            r = sb.run(Path(command[0]), *command[1:])
            self.assertEqual(r.returncode, 0, (why, r.stdout))
            self.assertEqual(list(cloud_now(sb)["projects"]), [project], why)
            self.assertEqual(len(cloud_now(sb)["bindings"]), 2, why)

    def test_a_stop_by_signal_gives_the_same_command(self):
        # SIGTERM (or Ctrl-C, or a closed terminal) after the project is made: the same exact command, exit 143.
        sb = use_cloud(Sandbox(self), slow={"services enable": 1.5})
        proc = sb.start("gcp-create-machine.sh", "--yes")
        deadline = time.monotonic() + 60
        while not [c for c in sb.calls() if c.startswith("gcloud WRITE services enable")]:
            self.assertIsNone(proc.poll(), "the run ended before the enable")
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.05)
        proc.send_signal(signal.SIGTERM)  # the script alone
        out = proc.communicate(timeout=60)[0]
        self.assertEqual(proc.returncode, 143, out)
        project = self.new_project(out)
        self.assertEqual(carry_on_commands(final_lines(out, 2)), [[self.SCRIPT, "--project", project, "--yes"]], out)

    def test_next_steps_give_the_exact_command_to_carry_on(self):
        sb = use_cloud(Sandbox(self))
        r = sb.run("gcp-create-machine.sh", "--yes")
        self.assertEqual(r.returncode, 0, r.stdout)
        project = self.new_project(r.stdout)
        self.assertEqual(carry_on_commands(r.stdout), [[self.SCRIPT, "--project", project, "--yes"]])
        r = sb.run("gcp-create-machine.sh", "--yes")  # everything is there: the same line
        self.assertEqual(carry_on_commands(r.stdout), [[self.SCRIPT, "--project", project, "--yes"]])
        # A billing account given on the command line is part of the exact command (one read from the Aster project is
        # read again by the next run, so it is not).
        sb = use_cloud(Sandbox(self))
        r = sb.run("gcp-create-machine.sh", "--project", TEST_PROJECT, "--billing-account", SYNTHETIC_BILLING, "--yes")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(carry_on_commands(r.stdout), [[self.SCRIPT, "--project", TEST_PROJECT, "--billing-account",
                                                        SYNTHETIC_BILLING, "--yes"]])
        # A dry run without --project only names an example project: no command to paste, just what a real run does.
        out = dry_output(self, "gcp-create-machine.sh")
        self.assertEqual(carry_on_commands(out), [])
        self.assertIn("a real run prints the exact command", out)
        out = dry_output(self, "gcp-create-machine.sh", "--project", TEST_PROJECT)
        self.assertEqual(carry_on_commands(out), [[self.SCRIPT, "--project", TEST_PROJECT, "--yes"]])


# ---------------------------------------------------------------------------------------------------------------------
class CopyWithFakeGcloud(unittest.TestCase):
    def machine_sandbox(self, bridge: bool = True, ssh_key=SSH_KEY_FILES) -> tuple[Sandbox, Path]:
        """A sandbox with the made machine in the stand-in cloud, a copy of machine/setup (and a bridge) to send, and
        stand-ins for the files of gcloud's SSH key named in ssh_key."""
        state = cloud_state(projects={TEST_PROJECT: MACHINE_LABELS}, billing=[TEST_PROJECT],
                            services={TEST_PROJECT: sorted(REQUIRED_APIS)},
                            keys=["%s|compute instances %s" % (TEST_PROJECT, VM)])
        sb = use_cloud(Sandbox(self), state)
        if ssh_key:
            give_ssh_key(sb, ssh_key)
        machine = sb.dir / "machine"
        shutil.copytree(SETUP, machine / "setup")
        if bridge:
            (machine / "bridge" / "aster_bridge").mkdir(parents=True)
            (machine / "bridge" / "requirements.txt").write_text("websockets==16.0\n")
            (machine / "bridge" / "aster_bridge" / "__init__.py").write_text('VERSION = "1.0.0"\n')
        return sb, machine

    def sent(self, sb: Sandbox) -> dict:
        return {line.split()[1]: line.split()[2] for line in sb.calls() if line.startswith("SCP-FILE ")}

    def test_copy_sends_a_clean_kit(self):
        sb, machine = self.machine_sandbox()
        bridge = machine / "bridge"
        (bridge / "aster_bridge" / "__pycache__").mkdir(parents=True)
        (bridge / "tests").mkdir()
        (bridge / "aster_bridge" / "__pycache__" / "x.cpython-314.pyc").write_text("junk")
        (bridge / "tests" / "test_x.py").write_text("")
        for junk in ("state.json", "gateway.token", "bridge.env", ".DS_Store"):
            (bridge / junk).write_text("synthetic junk\n")
        r = sb.run(machine / "setup" / "gcp-copy-files.sh", "--project", TEST_PROJECT)
        self.assertEqual(r.returncode, 0, r.stdout)
        files = self.sent(sb)
        self.assertIn("bridge/requirements.txt", files)
        self.assertIn("bridge/aster_bridge/__init__.py", files)
        self.assertEqual(files.get("setup/machine-setup.sh"), "755")
        self.assertEqual(files.get("setup/connect-bridge.sh"), "755")
        self.assertIn("setup/chrome-policy.json", files)
        for path in files:
            self.assertNotRegex(path, r"__pycache__|\.pyc$|(^|/)tests/|state\.json|\.token$|\.env$|\.DS_Store|"
                                      r"test_setup_scripts", path)
        # The staging folder is gone afterwards, and the copy went over IAP.
        for line in sb.calls():
            if line.startswith("SCP-SOURCE "):
                self.assertFalse(Path(line.split(" ", 1)[1]).exists())
        scp = [c for c in sb.calls() if c.startswith("gcloud WRITE compute scp")]
        self.assertEqual(len(scp), 1)
        self.assertIn("--tunnel-through-iap", scp[0])
        self.assertIn("%s:/tmp/aster-setup/" % VM, scp[0])

    def test_copy_sends_every_file_the_vm_scripts_need(self):
        # machine-setup.sh and connect-bridge.sh read the kit as "$SETUP_DIR/<file>" and "$BRIDGE_SRC/<path>". Each one
        # must reach the VM: a pattern added to the copy's exclusions (mutation M7) must not drop a template, a unit,
        # the timer, the standing orders, the updater or the Chrome policy.
        needed = set()
        for name in ("machine-setup.sh", "connect-bridge.sh"):
            text = shell_code((SETUP / name).read_text())
            needed |= {"setup/" + f for f in re.findall(r"\$SETUP_DIR/([A-Za-z0-9_.-]+)", text)}
            needed |= {"bridge/" + f for f in re.findall(r"\$BRIDGE_SRC/([A-Za-z0-9_.-]+)", text)}
        self.assertLessEqual({"setup/" + f for f in ("bridge-env.template", "aster-bridge.service",
                                                     "aster-openclaw-update.service", "aster-openclaw-update.timer",
                                                     "aster-standing-orders.md", "openclaw-update.sh",
                                                     "chrome-policy.json", "connect-bridge.sh")}
                             | {"bridge/requirements.txt", "bridge/aster_bridge"}, needed)  # the scan finds them
        for setup_only in (False, True):
            sb, machine = self.machine_sandbox()
            args = ("--project", TEST_PROJECT) + (("--setup-only",) if setup_only else ())
            r = sb.run(machine / "setup" / "gcp-copy-files.sh", *args)
            self.assertEqual(r.returncode, 0, r.stdout)
            sent = self.sent(sb)
            for path in sorted(needed):
                if setup_only and path.startswith("bridge/"):
                    continue
                if path == "bridge/aster_bridge":
                    self.assertTrue([p for p in sent if p.startswith("bridge/aster_bridge/")], sorted(sent))
                else:
                    self.assertIn(path, sent, "the copy leaves out %s" % path)
                    if path.endswith(".sh"):
                        self.assertEqual(sent[path], "755", path)

    def test_copy_stops_when_the_bridge_is_missing(self):
        sb, machine = self.machine_sandbox(bridge=False)
        r = sb.run(machine / "setup" / "gcp-copy-files.sh", "--project", TEST_PROJECT)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("--setup-only", r.stdout)
        self.assertEqual([c for c in sb.calls() if "WRITE" in c], [])

    def test_setup_only_copy_needs_no_bridge(self):
        # machine-setup.sh's first run (packages, Chrome, users, OpenClaw) needs no bridge; --continue does.
        sb, machine = self.machine_sandbox(bridge=False)
        r = sb.run(machine / "setup" / "gcp-copy-files.sh", "--project", TEST_PROJECT, "--setup-only")
        self.assertEqual(r.returncode, 0, r.stdout)
        files = [line.split()[1] for line in sb.calls() if line.startswith("SCP-FILE ")]
        self.assertIn("setup/machine-setup.sh", files)
        self.assertFalse([f for f in files if not f.startswith("setup/")], files)
        scp = [c for c in sb.calls() if c.startswith("gcloud WRITE compute scp")]
        self.assertEqual(len(scp), 1)
        self.assertNotIn("/bridge ", scp[0])
        self.assertIn("--continue", r.stdout)  # it says the bridge has to follow before --continue

    def gcloud_calls(self, sb: Sandbox) -> list[str]:
        return [c for c in sb.calls() if c.startswith("gcloud ")]

    def test_copy_without_gclouds_ssh_key_stops_before_any_call(self):
        # The copy's first IAP SSH would make ~/.ssh/google_compute_engine itself, without a passphrase (the script
        # turns gcloud's questions off), so without the key nothing runs. Making it is the operator's call:
        # --allow-new-ssh-key.
        sb, machine = self.machine_sandbox(ssh_key=())
        r = sb.run(machine / "setup" / "gcp-copy-files.sh", "--project", TEST_PROJECT)
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertEqual(self.gcloud_calls(sb), [])
        for needle in ("google_compute_engine", "passphrase", "--allow-new-ssh-key"):
            self.assertIn(needle, r.stdout)
        self.assertFalse((sb.home / ".ssh").exists())
        self.assertIn("--allow-new-ssh-key", sb.run("gcp-copy-files.sh", "--help").stdout)

    def test_copy_with_allow_new_ssh_key_lets_gcloud_make_one(self):
        sb, machine = self.machine_sandbox(ssh_key=())
        r = sb.run(machine / "setup" / "gcp-copy-files.sh", "--project", TEST_PROJECT, "--allow-new-ssh-key")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("passphrase", r.stdout)  # it says what gcloud is about to make
        self.assertEqual(len([c for c in sb.calls() if c.startswith("gcloud WRITE compute scp")]), 1)

    def test_copy_with_half_a_key_stops_even_with_allow_new_ssh_key(self):
        # gcloud calls half a key broken: with its questions off it refuses every SSH (and with
        # --force-key-file-overwrite it deletes the half that is there). The operator restores or removes the other
        # half.
        for present, absent in (SSH_KEY_FILES, SSH_KEY_FILES[::-1]):
            for flags in ((), ("--allow-new-ssh-key",)):
                sb, machine = self.machine_sandbox(ssh_key=(present,))
                r = sb.run(machine / "setup" / "gcp-copy-files.sh", "--project", TEST_PROJECT, *flags)
                self.assertEqual(r.returncode, 1, (present, flags, r.stdout))
                self.assertEqual(self.gcloud_calls(sb), [], (present, flags))
                self.assertIn("~/.ssh/%s without ~/.ssh/%s" % (present, absent), r.stdout)
                for needle in ("restore", "remove"):
                    self.assertIn(needle, r.stdout, (present, flags))
                self.assertEqual(sorted(p.name for p in (sb.home / ".ssh").iterdir()), [present])

    def test_copy_runs_every_gcloud_call_with_prompts_off(self):
        sb, machine = self.machine_sandbox()
        r = sb.run(machine / "setup" / "gcp-copy-files.sh", "--project", TEST_PROJECT)
        self.assertEqual(r.returncode, 0, r.stdout)
        settings = gcloud_settings(sb)
        self.assertEqual(len(settings), len(self.gcloud_calls(sb)))
        self.assertGreaterEqual(len(settings), 3)  # the describe, the ssh, the scp
        for s in settings:
            self.assertEqual(s["prompts_off"], "1", s)


# ---------------------------------------------------------------------------------------------------------------------
class MachineSetupPreflight(unittest.TestCase):
    def preflight(self, **vm):
        sb = Sandbox(self)
        root = vm_root(sb, **vm)
        r = sb.run("machine-setup.sh", "--preflight-only", extra_env={"ASTER_SETUP_TEST_ROOT": str(root)})
        # No stub is ever reached: sudo, apt-get and curl least of all.
        self.assertEqual(sb.calls(), [], vm)
        return r

    def test_machine_setup_preflight_refuses_external_ip_and_non_loopback_gateway(self):
        r = self.preflight(external_ip=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("external IP", r.stdout)
        for listener in ("0.0.0.0:18789", "*:18789", "[::]:18789", "10.20.0.2:18789"):
            r = self.preflight(listeners=("127.0.0.1:18789", listener))
            self.assertNotEqual(r.returncode, 0, listener)
            self.assertIn("18789", r.stdout)
            self.assertIn("loopback", r.stdout)

    def test_preflight_reads_the_external_ip_field_not_the_listing(self):
        """The 25 Oct real run: a VM with no external IP still lists access config 0 with an empty external-ip; the
        preflight must pass it, and fail (naming the address) only when external-ip holds one."""
        r = self.preflight()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("no external IP", r.stdout)
        r = self.preflight(external_ip=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("external IP", r.stdout)
        self.assertIn("203.0.113.20", r.stdout)

    def test_preflight_passes_on_a_good_vm_and_changes_nothing(self):
        for listeners in (("127.0.0.1:18789", "[::1]:18789"), ()):  # the gateway may not run yet
            r = self.preflight(listeners=listeners)
            self.assertEqual(r.returncode, 0, r.stdout)
            self.assertIn("passed", r.stdout.lower())
        r = self.preflight(version="12")
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_preflight_refuses_other_systems_and_no_outbound(self):
        for vm, word in (({"os_id": "ubuntu"}, "Debian"), ({"version": "11"}, "Debian"),
                         ({"outbound": False}, "outbound")):
            r = self.preflight(**vm)
            self.assertNotEqual(r.returncode, 0, vm)
            self.assertIn(word, r.stdout)

    def test_real_run_off_the_vm_refuses_and_invokes_nothing(self):
        # On this Mac (not root, no test root) every changing mode stops before its first command.
        for mode in ((), ("--continue",), ("--bridge-only",)):
            sb = Sandbox(self)
            r = sb.run("machine-setup.sh", *mode)
            self.assertNotEqual(r.returncode, 0, mode)
            self.assertEqual(sb.calls(), [], mode)
        sb = Sandbox(self)
        root = vm_root(sb)
        r = sb.run("machine-setup.sh", extra_env={"ASTER_SETUP_TEST_ROOT": str(root)})
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(sb.calls(), [])
        for args in ((), ("--token-only",)):
            sb = Sandbox(self)
            r = sb.run("connect-bridge.sh", *args)
            self.assertNotEqual(r.returncode, 0, args)
            self.assertEqual(sb.calls(), [], args)


# ---------------------------------------------------------------------------------------------------------------------
class StandingOrders(unittest.TestCase):
    """machine-setup.sh's standing-orders step on its own (the rest of --continue needs root and a VM).

    Root only reads claw's workspace setting; claw itself (through sudo -u claw, here a stand-in that runs the command as
    the test's user) checks the path and appends the orders, so a symlink or a path outside claw's home that claw set
    up can never make root write anything. A block of an older version is replaced, and every byte around it kept."""

    DRIVER = r'''CLAW=claw; DRY_RUN=0; SETUP_DIR="$KIT"
say() { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
die() { printf 'Stopped: %s\n' "$*" >&2; exit 1; }
as_claw() { [ -n "${WORKSPACE_SETTING+x}" ] || return 1; printf '%s\n' "$WORKSPACE_SETTING"; }
eval "$(sed -n -e '/^append_orders_as_claw() {/,/^}/p' -e '/^standing_orders_step() {/,/^}/p' "$SCRIPT")"
set -euo pipefail
standing_orders_step ${ORDERS_MODE:-}
'''
    # Synthetic text around a block, kept byte for byte: a CRLF line, UTF-8, trailing spaces, a marker quoted inside a
    # line (not a block), blank lines (a v1 append added the last one); after it, v1's last line and the end line
    # quoted again, and no newline at the very end.
    BEFORE = (b"# AGENTS.md - your workspace\r\n"
              b"Notes of my own: caf\xc3\xa9 \xc2\xb7 \xc2\xa384, trailing spaces   \n"
              b"\tquoted, not a block: <!-- aster-standing-orders v1 (appended once by machine-setup.sh) -->\n"
              b"\n"
              b"\n")
    AFTER = (b"\n## Added later, below the orders\n"
             b"asks for that himself.\n"
             b"<!-- end of aster-standing-orders --> quoted inside a line\n"
             b"the last line has no newline")
    NEWER = (b"<!-- aster-standing-orders v3 (from a newer kit) -->\n## Standing orders from Aster\n1. Newer rules.\n"
             + ORDERS_END)
    OLD_NS = 1_000_000_000 * 1_000_000_000  # 2001-09-09: a rewrite of the file shows in its time
    GETENT = """#!/bin/bash
[ "$*" = "passwd claw" ] || exit 2
printf 'claw:x:1001:1001::%s:/bin/bash\\n' "$CLAW_HOME"
"""

    def setUp(self):
        self.sb = Sandbox(self)
        self.sb.fake("sudo", FAKE_SUDO_AS_CLAW)
        self.sb._write_tool("getent", self.GETENT)
        self.home = self.sb.dir / "home-claw"
        self.home.mkdir()
        self.outside = self.sb.dir / "outside"
        self.outside.mkdir()
        (self.outside / "target.txt").write_text("not claw's\n")
        self.orders = (SETUP / "aster-standing-orders.md").read_text()
        self.orders_bytes = (SETUP / "aster-standing-orders.md").read_bytes()

    def run_step(self, setting: str | None = "~/.openclaw/workspace", refresh: bool = False
                 ) -> subprocess.CompletedProcess:
        env = self.sb.env({"SCRIPT": str(SETUP / "machine-setup.sh"), "KIT": str(SETUP), "CLAW_HOME": str(self.home)})
        if setting is not None:
            env["WORKSPACE_SETTING"] = setting
        if refresh:
            env["ORDERS_MODE"] = "refresh"  # as --bridge-only runs it
        return subprocess.run([BASH, "-c", self.DRIVER, "driver"], env=env, cwd=str(self.sb.dir), capture_output=True,
                              text=True, timeout=60)

    def assert_outside_untouched(self):
        self.assertEqual(sorted(p.name for p in self.outside.iterdir()), ["target.txt"])
        self.assertEqual((self.outside / "target.txt").read_text(), "not claw's\n")

    def agents_md(self, folder: str, content: bytes) -> Path:
        """<claw's home>/<folder>/AGENTS.md with that content, mode 0644 and an old time."""
        workspace = self.home / folder
        workspace.mkdir()
        agents = workspace / "AGENTS.md"
        agents.write_bytes(content)
        agents.chmod(0o644)
        os.utime(agents, ns=(self.OLD_NS, self.OLD_NS))
        return agents

    def assert_left_alone(self, agents: Path, content: bytes, before: os.stat_result):
        """The same bytes in the same file (not rewritten, not replaced), and nothing else in its folder."""
        self.assertEqual(agents.read_bytes(), content)
        now = agents.stat()
        self.assertEqual((now.st_ino, now.st_mtime_ns, stat.S_IMODE(now.st_mode)),
                         (before.st_ino, before.st_mtime_ns, stat.S_IMODE(before.st_mode)))
        self.assertEqual(sorted(p.name for p in agents.parent.iterdir()), ["AGENTS.md"])

    def test_an_older_block_is_replaced_and_every_byte_around_it_kept(self):
        # The founder's VM has kit bcb4046's v1 block (25 Oct) with the old rule 2, which asked for a short preview.
        for n, name in enumerate(V1_ORDERS):
            with self.subTest(v1=name):
                agents = self.agents_md("ws%d" % n, self.BEFORE + (FIXTURES / name).read_bytes() + self.AFTER)
                r = self.run_step(str(agents.parent))
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertIn("replaced the v1 standing orders", r.stdout)
                self.assertEqual(agents.read_bytes(), self.BEFORE + self.orders_bytes + self.AFTER)
                self.assertIn(b"the whole text exactly as it will go out", agents.read_bytes())
                self.assertIn(b"at most 280 characters of text, to at most 5 people", agents.read_bytes())
                self.assertNotIn(b"<short preview>", agents.read_bytes())
                self.assertEqual(stat.S_IMODE(agents.stat().st_mode), 0o644)
                self.assertEqual(sorted(p.name for p in agents.parent.iterdir()), ["AGENTS.md"])  # no temp file left
                done = agents.stat()
                r = self.run_step(str(agents.parent))  # again: the block is current now, so it is left alone
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertIn("already", r.stdout)
                self.assert_left_alone(agents, self.BEFORE + self.orders_bytes + self.AFTER, done)
        self.assert_outside_untouched()

    def test_a_current_block_is_left_alone(self):
        content = self.BEFORE + self.orders_bytes + self.AFTER
        agents = self.agents_md("ws", content)
        before = agents.stat()
        for refresh in (False, True):
            r = self.run_step(str(agents.parent), refresh=refresh)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("already", r.stdout)
            self.assert_left_alone(agents, content, before)

    def test_a_newer_block_is_left_alone(self):
        # An older kit never puts back the rules a newer one wrote.
        content = self.BEFORE + self.NEWER + self.AFTER
        agents = self.agents_md("ws", content)
        before = agents.stat()
        r = self.run_step(str(agents.parent))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("newer standing orders (v3) than this kit (v2)", r.stdout)
        self.assert_left_alone(agents, content, before)

    def test_a_file_with_no_block_gets_the_orders_appended_once(self):
        agents = self.agents_md("ws", self.BEFORE)  # a marker quoted inside a line is not a block
        r = self.run_step(str(agents.parent))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("appended to", r.stdout)
        self.assertEqual(agents.read_bytes(), self.BEFORE + b"\n" + self.orders_bytes)
        done = agents.stat()
        r = self.run_step(str(agents.parent))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("already", r.stdout)
        self.assert_left_alone(agents, self.BEFORE + b"\n" + self.orders_bytes, done)

    def test_a_block_without_its_end_or_a_second_block_is_refused_and_nothing_changes(self):
        v1 = (FIXTURES / V1_ORDERS[0]).read_bytes()
        v1_lines = v1.splitlines(keepends=True)
        v1_changed = "the first line of a v1 standing-orders block (line 6), but line 26 is not its last line"
        cases = (  # (the case, the block between BEFORE and AFTER, what the refusal says the file has)
            ("v2 without its end line", self.orders_bytes[:-len(ORDERS_END)],
             "the first line of a v2 standing-orders block (line 6) but no end line"),
            # v1 had no end line: its block is the 21 lines every v1 kit appended, ending "asks for that himself."
            ("v1 cut short", b"".join(v1_lines[:-1]), v1_changed),
            ("v1 with a line added", b"".join(v1_lines[:9] + [b"A line added by hand.\n"] + v1_lines[9:]), v1_changed),
            ("two blocks", v1 + b"\n" + self.orders_bytes, "2 standing-orders blocks (first lines 6,28)"),
        )
        for n, (case, block, named) in enumerate(cases):
            with self.subTest(case):
                content = self.BEFORE + block + self.AFTER
                agents = self.agents_md("ws%d" % n, content)
                before = agents.stat()
                for refresh in (False, True):
                    r = self.run_step(str(agents.parent), refresh=refresh)
                    self.assertNotEqual(r.returncode, 0, r.stdout)
                    self.assertIn("Stopped: the standing orders were not updated: %s/AGENTS.md has %s"
                                  % (agents.parent, named), r.stderr)
                    self.assertIn("Nothing was changed", r.stderr)
                    self.assert_left_alone(agents, content, before)

    def test_the_bridge_update_brings_an_older_block_up_to_date(self):
        agents = self.agents_md("ws", self.BEFORE + (FIXTURES / V1_ORDERS[0]).read_bytes() + self.AFTER)
        r = self.run_step(str(agents.parent), refresh=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("replaced the v1 standing orders", r.stdout)
        self.assertEqual(agents.read_bytes(), self.BEFORE + self.orders_bytes + self.AFTER)

    def test_the_bridge_update_adds_no_orders(self):
        # --bridge-only brings standing orders that are there up to date; adding them is --continue's (after OpenClaw's
        # onboarding has made the workspace). Without a block it makes no folder and changes no file.
        r = self.run_step(refresh=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("no standing orders to bring up to date", r.stdout)
        self.assertEqual(list(self.home.iterdir()), [])
        agents = self.agents_md("ws", self.BEFORE)
        before = agents.stat()
        r = self.run_step(str(agents.parent), refresh=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("no standing orders to bring up to date", r.stdout)
        self.assert_left_alone(agents, self.BEFORE, before)

    def test_claw_appends_the_orders_once(self):
        r = self.run_step()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        agents = self.home / ".openclaw" / "workspace" / "AGENTS.md"
        self.assertEqual(agents.read_text(), self.orders)
        for folder in (self.home / ".openclaw", self.home / ".openclaw" / "workspace"):
            self.assertEqual(stat.S_IMODE(folder.stat().st_mode), 0o700, folder)
        sudo = [c for c in self.sb.calls() if c.startswith("sudo ")]
        self.assertEqual(len(sudo), 1)
        self.assertTrue(sudo[0].startswith("sudo -u claw -H bash -c "), sudo[0])
        r = self.run_step()  # again: the marker line is there, nothing is added
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(agents.read_text(), self.orders)
        self.assertIn("already", r.stdout)

    def test_an_existing_agents_md_keeps_its_text(self):
        workspace = self.home / "ws"
        workspace.mkdir()
        (workspace / "AGENTS.md").write_text("# My own notes\n")
        r = self.run_step(str(workspace))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((workspace / "AGENTS.md").read_text(), "# My own notes\n\n" + self.orders)

    def test_no_setting_means_the_default_workspace(self):
        r = self.run_step(None)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertTrue((self.home / ".openclaw" / "workspace" / "AGENTS.md").is_file())

    def test_a_symlinked_agents_md_is_refused(self):
        workspace = self.home / ".openclaw" / "workspace"
        workspace.mkdir(parents=True)
        (workspace / "AGENTS.md").symlink_to(self.outside / "target.txt")
        r = self.run_step()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("symlink", r.stdout + r.stderr)
        self.assert_outside_untouched()

    def test_a_symlinked_folder_on_the_way_is_refused(self):
        (self.home / ".openclaw").symlink_to(self.outside)
        r = self.run_step()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("symlink", r.stdout + r.stderr)
        self.assert_outside_untouched()

    def test_a_workspace_outside_claws_home_is_refused(self):
        for setting in (str(self.outside), "~/../outside", str(self.home) + "/../outside", "~/a/../../outside"):
            r = self.run_step(setting)
            self.assertNotEqual(r.returncode, 0, setting)
            self.assertIn("Stopped", r.stderr, setting)
            self.assert_outside_untouched()
            self.assertEqual(list(self.home.iterdir()), [], setting)

    def test_a_file_where_a_folder_belongs_is_refused(self):
        (self.home / ".openclaw").write_text("a file\n")
        r = self.run_step()
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual((self.home / ".openclaw").read_text(), "a file\n")


# ---------------------------------------------------------------------------------------------------------------------
class AptWrapper(unittest.TestCase):
    """machine-setup.sh's apt_get on its own, with a stand-in apt-get: it never asks, and it waits out another apt job."""

    DRIVER = r'''DRY_RUN=0
eval "$(sed -n -e '/^APT_[A-Z_]*=/p' -e '/^say() {/p' -e '/^quote_args() {/,/^}/p' -e '/^run() {/,/^}/p' \
  -e '/^apt_get() {/,/^}/p' "$SCRIPT")"
set -euo pipefail
apt_get "$@"
'''
    OPTIONS = ["-o", "DPkg::Lock::Timeout=300", "-o", "Dpkg::Options::=--force-confdef", "-o",
               "Dpkg::Options::=--force-confold"]

    def apt(self, *args: str, **cfg) -> tuple[Sandbox, subprocess.CompletedProcess, list[dict]]:
        sb = Sandbox(self)
        sb.fake("apt-get", FAKE_APT_GET)
        sb.succeed("sleep")
        (sb.stubs / "apt-fake.json").write_text(json.dumps(cfg))
        r = subprocess.run([BASH, "-c", self.DRIVER, "driver", *args],
                           env=sb.env({"SCRIPT": str(SETUP / "machine-setup.sh")}), cwd=str(sb.dir),
                           capture_output=True, text=True, timeout=120)
        log = sb.stubs / "apt-calls.log"
        calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        return sb, r, calls

    def setting(self, name: str) -> int:
        return int(re.search(r"(?m)^%s=(\d+)" % name, (SETUP / "machine-setup.sh").read_text()).group(1))

    def test_apt_never_asks(self):
        sb, r, calls = self.apt("install", "-y", "jq")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(calls, [{"argv": ["install", "-y", "jq"] + self.OPTIONS, "frontend": "noninteractive",
                                  "listchanges": "none"}])

    def test_it_waits_for_the_lists_lock_and_tries_again(self):
        # apt waits for the dpkg lock by itself (DPkg::Lock::Timeout) but not for the lists lock apt-get update needs,
        # which a fresh VM's own first-boot apt job holds for a while.
        sb, r, calls = self.apt("update", lock_failures=3)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(calls), 4)
        self.assertTrue(all(c["argv"] == ["update"] + self.OPTIONS and c["frontend"] == "noninteractive"
                            for c in calls), calls)
        self.assertEqual([c for c in sb.calls() if c.startswith("sleep")],
                         ["sleep %d" % self.setting("APT_RETRY_SEC")] * 3)

    def test_the_wait_is_bounded(self):
        sb, r, calls = self.apt("install", "-y", "jq", lock_failures=999)
        self.assertNotEqual(r.returncode, 0)
        tries, pause = self.setting("APT_TRIES"), self.setting("APT_RETRY_SEC")
        self.assertEqual(len(calls), tries)
        self.assertLessEqual((tries - 1) * pause, 15 * 60)  # at most 15 minutes of waiting between tries
        self.assertIn("Could not get lock", r.stdout + r.stderr)  # apt's own reason is shown

    def test_an_install_error_is_not_tried_again(self):
        sb, r, calls = self.apt("install", "-y", "no-such-package", other_failures=1)
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(len(calls), 1)
        self.assertIn("Unable to locate package", r.stdout + r.stderr)

    def test_an_update_error_is_tried_again(self):
        # A fresh VM's network (Cloud NAT) or a mirror can fail an update for a moment.
        sb, r, calls = self.apt("update", other_failures=2)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(calls), 3)


# ---------------------------------------------------------------------------------------------------------------------
class GatewayToken(unittest.TestCase):
    """connect-bridge.sh --token-only on a fake VM root: the token lands in a 0600 file and is never shown."""

    def setup_vm(self, token_value):
        sb = Sandbox(self)
        root = vm_root(sb)
        etc = root / "etc" / "aster-bridge"
        etc.mkdir(parents=True)
        cfg = root / "home" / "claw" / ".openclaw"
        cfg.mkdir(parents=True)
        (cfg / "openclaw.json").write_text(json.dumps({"gateway": {"bind": "loopback", "auth": {"mode": "token",
                                                                                                "token": token_value}}}))
        sb.fake("jq", FAKE_JQ)
        sb.fake("sudo", FAKE_SUDO_AS_CLAW)  # claw reads its own config: root never opens a path in claw's home
        sb.succeed("chown")
        sb.succeed("systemctl")
        return sb, root, etc / "gateway.token"

    def check_token_file(self, path):
        self.assertEqual(path.read_text().strip(), SYNTHETIC_TOKEN)
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertEqual([p.name for p in path.parent.iterdir()], ["gateway.token"])  # no temp file left

    def test_token_from_openclaw_config_is_never_echoed(self):
        sb, root, token = self.setup_vm(SYNTHETIC_TOKEN)
        r = sb.run("connect-bridge.sh", "--token-only", extra_env={"ASTER_SETUP_TEST_ROOT": str(root)})
        self.assertEqual(r.returncode, 0, r.stdout)
        self.check_token_file(token)
        assert_no_secret(self, r.stdout)
        assert_no_secret(self, "\n".join(sb.calls()))
        self.assertTrue(any(c.startswith("chown aster-bridge:aster-bridge ") for c in sb.calls()))
        self.assertIn("systemctl try-restart aster-bridge", sb.calls())
        config = root / "home" / "claw" / ".openclaw" / "openclaw.json"
        self.assertIn("sudo -u claw -H jq -er .gateway.auth.token | strings %s" % config, sb.calls())

    def test_pasted_token_is_read_hidden_and_never_echoed(self):
        for value in ("${OPENCLAW_GATEWAY_TOKEN}", None, {"source": "env", "id": "OPENCLAW_GATEWAY_TOKEN"}):
            sb, root, token = self.setup_vm(value)
            r = sb.run("connect-bridge.sh", "--token-only", stdin=SYNTHETIC_TOKEN + "\n",
                       extra_env={"ASTER_SETUP_TEST_ROOT": str(root)})
            self.assertEqual(r.returncode, 0, r.stdout)
            self.check_token_file(token)
            assert_no_secret(self, r.stdout)
            self.assertIn("paste", r.stdout.lower())

    def test_pasted_token_stays_hidden_on_a_terminal(self):
        # On a real terminal the paste must not be echoed: wait until the script turns the terminal echo off
        # (read -rs), then type the token, and check it never comes back on the screen.
        sb, root, token = self.setup_vm(None)
        master, slave = pty.openpty()
        proc = subprocess.Popen([BASH, str(SETUP / "connect-bridge.sh"), "--token-only"], stdin=slave, stdout=slave,
                                stderr=slave, env=sb.env({"ASTER_SETUP_TEST_ROOT": str(root)}), cwd=str(sb.dir))
        os.close(slave)
        out = b""

        def read_some(wait):
            nonlocal out
            ready, _, _ = select.select([master], [], [], wait)
            if not ready:
                return True
            try:
                chunk = os.read(master, 4096)
            except OSError:
                return False
            out += chunk
            return bool(chunk)

        deadline = time.time() + 10
        while time.time() < deadline and (b"hidden" not in out or termios.tcgetattr(master)[3] & termios.ECHO):
            read_some(0.05)
        os.write(master, (SYNTHETIC_TOKEN + "\n").encode())
        deadline = time.time() + 30
        while time.time() < deadline and read_some(0.5) and proc.poll() is None:
            pass
        while read_some(0.2) and time.time() < deadline:
            pass
        proc.wait(timeout=30)
        os.close(master)
        self.assertEqual(proc.returncode, 0, out)
        self.assertNotIn(SYNTHETIC_TOKEN.encode(), out)
        self.check_token_file(token)

    def test_bad_paste_changes_nothing(self):
        for pasted in ("", "has a space in it 0123456789", "${OPENCLAW_GATEWAY_TOKEN}"):
            sb, root, token = self.setup_vm(None)
            r = sb.run("connect-bridge.sh", "--token-only", stdin=pasted + "\n",
                       extra_env={"ASTER_SETUP_TEST_ROOT": str(root)})
            self.assertNotEqual(r.returncode, 0, pasted)
            self.assertFalse(token.exists(), pasted)
            self.assertEqual(list(token.parent.iterdir()), [], pasted)

    def test_existing_token_is_kept_unless_replaced(self):
        sb, root, token = self.setup_vm("another-synthetic-token-abcdefabcdefabcdef")
        token.write_text(SYNTHETIC_TOKEN + "\n")
        token.chmod(0o600)
        r = sb.run("connect-bridge.sh", "--token-only", extra_env={"ASTER_SETUP_TEST_ROOT": str(root)})
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(token.read_text().strip(), SYNTHETIC_TOKEN)
        self.assertFalse(any(c.startswith("jq ") for c in sb.calls()))
        r = sb.run("connect-bridge.sh", "--token-only", "--replace-token",
                   extra_env={"ASTER_SETUP_TEST_ROOT": str(root)})
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(token.read_text().strip(), "another-synthetic-token-abcdefabcdefabcdef")
        self.assertNotIn("another-synthetic-token", r.stdout)


# ---------------------------------------------------------------------------------------------------------------------
class NightlyUpdater(unittest.TestCase):
    """openclaw-update.sh with stand-in openclaw, sudo (the bridge self-test) and sleep."""

    def updater_sandbox(self, rule: dict | None = None) -> Sandbox:
        sb = Sandbox(self)
        sb.fake("openclaw", FAKE_OPENCLAW)
        sb.fake("sudo", FAKE_SUDO)
        sb.succeed("sleep")
        (sb.stubs / "sudoers-rule.json").write_text(json.dumps(rule or selftest_rule(self)))
        return sb

    def run_updater(self, *, version="2026.10.5", update_to="2026.10.6", update_rc=0, health_fails_on=(),
                    selftest_fails_on=(), selftest_lines=None, busy=False, old_backups=0, rule=None):
        sb = self.updater_sandbox(rule)
        (sb.stubs / "openclaw-fake.json").write_text(json.dumps(
            {"version": version, "update_to": update_to, "update_rc": update_rc,
             "health_fails_on": list(health_fails_on)}))
        selftest = {"version": version, "fails_on": list(selftest_fails_on)}
        if selftest_lines is not None:
            selftest["lines"] = list(selftest_lines)
        (sb.stubs / "selftest.json").write_text(json.dumps(selftest))
        run_dir, state_dir = sb.dir / "run" / "aster-bridge", sb.dir / "var" / "lib" / "aster-update"
        run_dir.mkdir(parents=True)
        state_dir.mkdir(parents=True)
        if busy:
            (run_dir / "busy").write_text("1\n")
        backups = sb.home / "Backups" / "openclaw"
        if old_backups:
            backups.mkdir(parents=True)
            for i in range(old_backups):
                p = backups / ("old-%02d.tar.gz" % i)
                p.write_text("old\n")
                os.utime(p, (1_700_000_000 + i, 1_700_000_000 + i))
        env = {"ASTER_UPDATE_BUSY_FILE": str(run_dir / "busy"), "ASTER_UPDATE_STATUS_FILE": str(state_dir / "status")}
        r = sb.run("openclaw-update.sh", extra_env=env)
        status_file = state_dir / "status"
        status = status_file.read_text().strip() if status_file.exists() else None
        return sb, r, status, status_file

    def test_updater_rolls_back_on_bridge_selftest_failure(self):
        sb, r, status, status_file = self.run_updater(selftest_fails_on=("2026.10.6",))
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(status, "rolled_back_bridge 2026.10.5")  # B18
        calls = sb.calls()
        self.assertIn("openclaw update --channel extended-stable --yes", calls)
        self.assertIn("openclaw update --tag 2026.10.5 --yes", calls)
        self.assertLess(calls.index("openclaw update --channel extended-stable --yes"),
                        calls.index("openclaw update --tag 2026.10.5 --yes"))
        self.assertEqual(stat.S_IMODE(status_file.stat().st_mode), 0o644)

    def test_updater_keeps_a_good_update_when_only_aster_api_warns(self):
        # aster-api's side (the lane switched off, aster-api out of reach, the machine unpaired or revoked) is a warn on
        # the self-test's pairing line, and --quick still exits 0 (test_cli's test_quick_only_warns_on_aster_api_problems
        # runs the real command): the update is kept, and the warning shows in the updater's log.
        lines = ["gateway      ok   ws://127.0.0.1:18789 · protocol 4 · OpenClaw 2026.10.6",
                 "scopes       ok   read, write, questions, approvals, admin",
                 "methods      ok   all 8 the bridge needs",
                 "questions    ok   question.list answered",
                 "paired       warn events: aster-api not reachable (connection refused)"]
        sb, r, status, _ = self.run_updater(selftest_lines=lines)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(status, "ok 2026.10.6")
        selftest = "sudo -n -u aster-bridge /usr/local/bin/aster-bridge selftest --quick"
        self.assertEqual(sb.calls().count(selftest), 1, "it passed on the first try")
        self.assertFalse(any("--tag" in c for c in sb.calls()), "nothing is rolled back")
        self.assertIn("aster-update: selftest: paired       warn events: aster-api not reachable", r.stdout)

    def test_updater_skips_when_busy(self):
        sb, r, status, _ = self.run_updater(busy=True)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(status, "skipped_busy")
        calls = sb.calls()
        self.assertEqual(calls, ["sleep 1800"] * 3)  # waits 30 minutes, 3 times; never backs up or updates

    def test_updater_ok_backs_up_first_and_keeps_seven(self):
        sb, r, status, _ = self.run_updater(old_backups=9)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(status, "ok 2026.10.6")
        calls = sb.calls()
        backup = next(i for i, c in enumerate(calls) if c.startswith("openclaw backup create --output "))
        self.assertIn("--verify", calls[backup])
        self.assertLess(backup, calls.index("openclaw update --channel extended-stable --yes"))
        for check in ("openclaw health", "openclaw gateway status --deep --json", "openclaw doctor --lint --json",
                      "sudo -n -u aster-bridge /usr/local/bin/aster-bridge selftest --quick"):
            self.assertIn(check, calls)
        self.assertFalse(any("--tag" in c for c in calls))
        backups = sb.home / "Backups" / "openclaw"
        self.assertEqual(len(list(backups.iterdir())), 7)
        self.assertEqual(stat.S_IMODE(backups.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(backups.parent.stat().st_mode), 0o700)

    def test_updater_reports_a_failed_update_that_changed_nothing(self):
        # The update command failed and the version did not change: nothing was installed, so nothing was rolled back.
        # The status says it failed, and the log carries OpenClaw's own account (openclaw update status).
        sb, r, status, _ = self.run_updater(update_to="", update_rc=1)
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(status, "failed update")
        self.assertIn("openclaw update status", sb.calls())
        self.assertIn("last update: synthetic status", r.stdout)
        self.assertFalse(any("--tag" in c for c in sb.calls()))

    def test_updater_rolls_back_a_failed_update_that_changed_the_version(self):
        sb, r, status, _ = self.run_updater(update_to="2026.10.6", update_rc=1)
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(status, "rolled_back 2026.10.5")
        self.assertIn("openclaw update --tag 2026.10.5 --yes", sb.calls())

    def test_a_selftest_outside_the_sudoers_rule_is_refused(self):
        # What a drift between the rule and the updater would do (the static test above keeps them in step): sudo asks
        # for a password (refused with -n), the self-test fails, and every update is rolled back.
        rule = dict(selftest_rule(self), command=["/usr/local/bin/aster-bridge", "selftest"])
        sb, r, status, _ = self.run_updater(rule=rule)
        self.assertEqual(status, "rolled_back_bridge 2026.10.5")
        self.assertIn("a password is required", r.stdout)

    def test_updater_rolls_back_on_failed_health_after_update(self):
        sb, r, status, _ = self.run_updater(health_fails_on=("2026.10.6",))
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(status, "rolled_back 2026.10.5")
        self.assertIn("openclaw update --tag 2026.10.5 --yes", sb.calls())

    def test_updater_never_rolls_back_without_a_new_version(self):
        sb, r, status, _ = self.run_updater(update_to="", selftest_fails_on=("2026.10.5",))
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(status, "failed bridge_selftest")
        self.assertFalse(any("--tag" in c for c in sb.calls()))

    def test_updater_never_updates_without_a_backup(self):
        sb = self.updater_sandbox()
        (sb.stubs / "openclaw-fake.json").write_text(json.dumps({"version": "2026.10.5", "backup_rc": 1}))
        (sb.stubs / "selftest.json").write_text(json.dumps({"version": "2026.10.5"}))
        status = sb.dir / "status"
        r = sb.run("openclaw-update.sh", extra_env={"ASTER_UPDATE_BUSY_FILE": str(sb.dir / "busy"),
                                                    "ASTER_UPDATE_STATUS_FILE": str(status)})
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(status.read_text().strip(), "failed backup")
        self.assertFalse(any(c.startswith("openclaw update") for c in sb.calls()))


if __name__ == "__main__":
    unittest.main()
