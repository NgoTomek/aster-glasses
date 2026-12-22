"""The OpenClaw gateway methods the bridge calls: the param keys each allows, and the builders that make those params.

CHECKED AGAINST THE PUBLISHED SCHEMA OF 2026.8.1, 2026.9.34 AND 2026.10.7; THE GATEWAY'S BEHAVIOUR IS CHECKED BY THE
VM SELF-TEST AGAINST HELLO-OK.
- Source: the design's [SCHEMA]-labelled frames (docs/wave2/cloud-bridge-design.md §4.2-§4.7), read from
  @openclaw/gateway-protocol 2026.8.1, then compared with the protocol.schema.json of that release, of 2026.9.34
  (extended-stable, which the VM's nightly updater follows) and of 2026.10.7 (latest): CHECKED_RELEASES holds each
  tarball's sha256 (WIRE.md section 14 item 28). Every request built here fits all three, protocol 4 is unchanged,
  and machine/bridge/tests/test_schema_fidelity.py validates the requests against a vendored 2026.9.34 subset.
- On the VM, `aster-bridge selftest` reports REQUIRED_METHODS against hello-ok's features.methods (discovery only) and
  checks REQUIRED_SCOPES against auth.scopes, and the first real calls show how the gateway behaves.
- PARAM_KEYS and NESTED_KEYS are the keys Aster sends, a subset of each schema's: the schema allows more
  (sessions.create model, connect client.deviceFamily, sessions.abort runId ...) that Aster never sends, so a key
  outside these sets is "not what Aster sends", not necessarily one the gateway refuses.
- Strict sending: request_frame() refuses params with a key outside these sets, a missing key, or a value Aster
  never sends (allow-always, a queue mode other than steer, clearQueued or includeApprovals other than true, incognito
  other than true, a patch.enabled that is not a boolean). The stand-in gateway checks the same sets.
- Every typed params schema the bridge uses is `additionalProperties: false` (STRICT_METHODS: all but
  exec.approval.list and plugin.approval.list, whose params are untyped), so a key the schema lacks is refused.
"""

from __future__ import annotations

import uuid

from . import VERSION

PROTOCOL_VERSION = 4  # PROTOCOL_VERSION and MIN_CLIENT_PROTOCOL_VERSION in all of CHECKED_RELEASES

# The @openclaw/gateway-protocol releases this file was checked against: version -> the npm tarball's sha256 (its
# dist.integrity verified first). Docs: WIRE.md section 14 item 28 and machine/README.md, which a test keeps in step.
CHECKED_RELEASES = {
    "2026.8.1": "f126d80e80a8db30a735ea65a08b62c84bd19c6a4499ee885720dd54a1b9e182",
    "2026.9.34": "53af6fff100c5eac869ff89846a1e3e8dae5edac6c28149bf9dc2f1d37afc858",  # extended-stable on 25 Oct
    "2026.10.7": "b3beaabba52f15a3c6a0cdfd98950ef810a35c719e14874f295afae36fff4578",  # latest on 25 Oct
}

FRAME_KEYS = {
    "req": frozenset({"type", "id", "method", "params"}),
    "res": frozenset({"type", "id", "ok", "payload", "error"}),
    "event": frozenset({"type", "event", "payload", "seq", "stateVersion"}),
}
ERROR_KEYS = frozenset({"code", "message", "details", "retryable", "retryAfterMs"})

# The keys Aster sends per method: a subset of each params schema's (the module docstring).
PARAM_KEYS = {
    "connect": frozenset({"minProtocol", "maxProtocol", "client", "role", "scopes", "caps", "auth", "locale",
                          "userAgent", "device"}),
    "sessions.create": frozenset({"label", "message", "idempotencyKey", "incognito", "permissionMode",
                                  "toolOverrides"}),
    "sessions.list": frozenset({"label", "activeMinutes", "limit"}),
    "sessions.messages.subscribe": frozenset({"key", "includeApprovals"}),
    "sessions.abort": frozenset({"key", "clearQueued"}),
    "chat.send": frozenset({"sessionKey", "message", "idempotencyKey", "queueMode"}),
    "chat.history": frozenset({"sessionKey", "limit"}),
    "question.list": frozenset(),
    "question.resolve": frozenset({"id", "answers", "resolvedBy", "cancel"}),
    "question.get": frozenset({"id"}),
    "approval.resolve": frozenset({"id", "kind", "decision"}),
    "exec.approval.list": frozenset(),
    "plugin.approval.list": frozenset(),
    "cron.list": frozenset({"enabled", "limit", "offset"}),
    "cron.update": frozenset({"id", "patch"}),
}

# Object-valued params and the keys each allows. `device` is the device-identity fallback, cut from phase 1.
NESTED_KEYS = {
    ("connect", "client"): frozenset({"id", "displayName", "version", "platform", "mode"}),
    ("connect", "auth"): frozenset({"token", "deviceToken"}),
    ("connect", "device"): frozenset({"id", "publicKey", "signature", "signedAt", "nonce"}),
    ("question.resolve", "answers"): frozenset({"answers"}),
    ("cron.update", "patch"): frozenset({"enabled"}),
}

# The keys every frame of ours carries for the method (the real schema may require fewer).
REQUIRED_KEYS = {
    "connect": frozenset({"minProtocol", "maxProtocol", "client", "role", "scopes", "caps", "auth"}),
    "sessions.create": frozenset({"label", "message", "idempotencyKey"}),
    "sessions.list": frozenset(),
    "sessions.messages.subscribe": frozenset({"key", "includeApprovals"}),
    "sessions.abort": frozenset({"key", "clearQueued"}),
    "chat.send": frozenset({"sessionKey", "message", "idempotencyKey"}),
    "chat.history": frozenset({"sessionKey"}),
    "question.list": frozenset(),
    "question.resolve": frozenset({"id", "resolvedBy"}),
    "question.get": frozenset({"id"}),
    "approval.resolve": frozenset({"id", "kind", "decision"}),
    "exec.approval.list": frozenset(),
    "plugin.approval.list": frozenset(),
    "cron.list": frozenset({"enabled", "limit", "offset"}),
    "cron.update": frozenset({"id", "patch"}),
}

UNTYPED_METHODS = frozenset({"exec.approval.list", "plugin.approval.list"})  # no params or result schema
STRICT_METHODS = frozenset(PARAM_KEYS) - UNTYPED_METHODS  # closed params schemas (additionalProperties: false)

CLIENT_ID = "gateway-client"
CLIENT_MODE = "backend"
ROLE = "operator"
CONNECT_SCOPES = ("operator.read", "operator.write", "operator.approvals", "operator.questions", "operator.admin")
CONNECT_CAPS = ("tool-events",)
# The methods jobs need. hello-ok's features.methods is conservative discovery, not a complete list (the package
# README): one it leaves out is a heartbeat warning and still tried; a method that is really gone fails on its call.
REQUIRED_METHODS = ("sessions.create", "sessions.messages.subscribe", "sessions.list", "chat.send", "sessions.abort",
                    "question.list", "question.resolve", "approval.resolve")
# Without one of these in hello-ok's auth.scopes the bridge takes no jobs (heartbeat gateway: "incompatible").
# operator.read covers sessions.list, sessions.messages.subscribe, chat.history and cron.list (the methods table).
REQUIRED_SCOPES = ("operator.read", "operator.write", "operator.questions", "operator.approvals")

APPROVAL_KINDS = ("exec", "plugin", "system-agent")
APPROVAL_DECISIONS = ("allow-once", "deny")  # never allow-always: Aster grants nothing standing
QUEUE_MODES = ("steer",)
PERMISSION_MODES = ("read-only", "guarded", "workspace", "full")  # semantics: a VM check (critique B12)


def connect_params(token, *, version=VERSION, platform="linux", locale="en-GB"):
    """Backend mode on loopback with the shared gateway token, exactly protocol 4 (design §4.2 step 3)."""
    if not token:
        raise ValueError("connect needs the gateway token")
    return {
        "minProtocol": PROTOCOL_VERSION,
        "maxProtocol": PROTOCOL_VERSION,
        "client": {"id": CLIENT_ID, "displayName": "Aster bridge", "version": version, "platform": platform,
                   "mode": CLIENT_MODE},
        "role": ROLE,
        "scopes": list(CONNECT_SCOPES),
        "caps": list(CONNECT_CAPS),
        "auth": {"token": token},
        "locale": locale,
        "userAgent": f"aster-bridge/{version}",
    }


def sessions_create_params(label, message, idempotency_key, *, incognito=False, permission_mode=None):
    """One session per job: the label carries the job id; incognito only for an off-the-record job with admin."""
    params = {"label": label, "message": message, "idempotencyKey": idempotency_key}
    if incognito:
        params["incognito"] = True
    if permission_mode is not None:
        if permission_mode not in PERMISSION_MODES:
            raise ValueError("permission_mode must be one of " + ", ".join(PERMISSION_MODES))
        params["permissionMode"] = permission_mode
    return params


def sessions_list_params(*, label=None, active_minutes=None, limit=None):
    """By label (adopting a job's session after a restart), or the active ones (stop everything)."""
    params = {}
    if label is not None:
        params["label"] = label
    if active_minutes is not None:
        params["activeMinutes"] = active_minutes
    if limit is not None:
        params["limit"] = limit
    return params


def sessions_subscribe_params(key):
    """The job's session with its approvals (includeApprovals is const true in the schema: the job's own and its
    descendants' approval events, and the pending set in the subscribe reply)."""
    return {"key": key, "includeApprovals": True}


def sessions_abort_params(key):
    """Always with clearQueued: queued turns must not resume after a cancel or stop everything."""
    return {"key": key, "clearQueued": True}


def chat_send_params(session_key, message, idempotency_key, *, queue_mode=None):
    """His steer and the wrap-up go with queue_mode "steer"; the repair turn goes without one."""
    params = {"sessionKey": session_key, "message": message, "idempotencyKey": idempotency_key}
    if queue_mode is not None:
        if queue_mode not in QUEUE_MODES:
            raise ValueError("queue_mode must be steer")
        params["queueMode"] = queue_mode
    return params


def chat_history_params(session_key, *, limit=50):
    return {"sessionKey": session_key, "limit": limit}


def question_list_params():
    return {}


def question_answer_params(record_id, answers):
    """Answers for one ask_user record: {questionId: [label or free text]} (one pick per question in phase 1)."""
    if not answers or not _answer_map(answers):
        raise ValueError("answers must map each question id to a list of strings")
    return {"id": record_id, "answers": {"answers": {key: list(value) for key, value in answers.items()}},
            "resolvedBy": "aster"}


def question_cancel_params(record_id):
    return {"id": record_id, "cancel": True, "resolvedBy": "aster"}


def question_get_params(record_id):
    """One ask_user record, pending or recently resolved: QuestionGetResult {question: QuestionRecord}."""
    return {"id": record_id}


def approval_resolve_params(approval_id, kind, decision):
    if kind not in APPROVAL_KINDS:
        raise ValueError("kind must be exec, plugin or system-agent")
    if decision not in APPROVAL_DECISIONS:
        raise ValueError("decision must be allow-once or deny")
    return {"id": approval_id, "kind": kind, "decision": decision}


def exec_approval_list_params():
    return {}


def plugin_approval_list_params():
    return {}


CRON_PAGE = 200  # CronListParams.limit's maximum


def cron_list_params(*, offset=0):
    """One page of the enabled cron jobs (stop everything pauses them all, page by page)."""
    return {"enabled": "enabled", "limit": CRON_PAGE, "offset": offset}


def cron_update_params(job_id, *, enabled):
    return {"id": job_id, "patch": {"enabled": bool(enabled)}}


BUILDERS = {
    "connect": (connect_params,),
    "sessions.create": (sessions_create_params,),
    "sessions.list": (sessions_list_params,),
    "sessions.messages.subscribe": (sessions_subscribe_params,),
    "sessions.abort": (sessions_abort_params,),
    "chat.send": (chat_send_params,),
    "chat.history": (chat_history_params,),
    "question.list": (question_list_params,),
    "question.resolve": (question_answer_params, question_cancel_params),
    "question.get": (question_get_params,),
    "approval.resolve": (approval_resolve_params,),
    "exec.approval.list": (exec_approval_list_params,),
    "plugin.approval.list": (plugin_approval_list_params,),
    "cron.list": (cron_list_params,),
    "cron.update": (cron_update_params,),
}


def check_params(method, params):
    """What a strict gateway would refuse in these params: unknown or missing keys, bad nested objects.

    Problems name keys only, never values, so a token never reaches a log or an error.
    """
    if method not in PARAM_KEYS:
        return [f"unknown method: {method}"]
    if not isinstance(params, dict):
        return ["params is not an object"]
    problems = [f"unknown key: {key}" for key in sorted(set(params) - PARAM_KEYS[method])]
    problems += [f"missing key: {key}" for key in sorted(REQUIRED_KEYS[method] - set(params))]
    for (owner, key), allowed in sorted(NESTED_KEYS.items()):
        if owner != method or key not in params:
            continue
        if not isinstance(params[key], dict):
            problems.append(f"{key} is not an object")
        else:
            problems += [f"unknown key: {key}.{name}" for name in sorted(set(params[key]) - allowed)]
    if method == "question.resolve":
        if ("answers" in params) == ("cancel" in params):
            problems.append("needs exactly one of answers or cancel")
        elif isinstance(params.get("answers"), dict) and not _answer_map(params["answers"].get("answers")):
            problems.append("answers.answers must map question ids to lists of strings")
    return problems


def policy_problems(method, params):
    """What Aster itself never sends, even where the schema would allow it."""
    if not isinstance(params, dict):
        return []
    problems = []
    if method == "connect":
        client = params.get("client") if isinstance(params.get("client"), dict) else {}
        if (params.get("minProtocol"), params.get("maxProtocol")) != (PROTOCOL_VERSION, PROTOCOL_VERSION):
            problems.append("protocol must be exactly 4")
        if (client.get("id"), client.get("mode")) != (CLIENT_ID, CLIENT_MODE):
            problems.append("client must be gateway-client in backend mode")
        if params.get("role") != ROLE:
            problems.append("role must be operator")
        if CONNECT_CAPS[0] not in (params.get("caps") or []):
            problems.append("caps must include tool-events")
    elif method == "approval.resolve":
        if params.get("decision") not in APPROVAL_DECISIONS:
            problems.append("decision must be allow-once or deny")
        if params.get("kind") not in APPROVAL_KINDS:
            problems.append("kind must be exec, plugin or system-agent")
    elif method == "chat.send":
        if "queueMode" in params and params["queueMode"] not in QUEUE_MODES:
            problems.append("queueMode must be steer")
    elif method == "question.resolve":
        if params.get("resolvedBy") != "aster":
            problems.append("resolvedBy must be aster")
        if "cancel" in params and params["cancel"] is not True:
            problems.append("cancel must be true")
    elif method == "sessions.create":
        if "permissionMode" in params and params["permissionMode"] not in PERMISSION_MODES:
            problems.append("permissionMode is not a known mode")
        if "incognito" in params and params["incognito"] is not True:
            problems.append("incognito only as true")
    elif method == "sessions.abort":
        if params.get("clearQueued") is not True:
            problems.append("clearQueued must be true")
    elif method == "sessions.messages.subscribe":
        if params.get("includeApprovals") is not True:
            problems.append("includeApprovals must be true")
    elif method == "cron.list":
        if params.get("enabled") != "enabled":
            problems.append("enabled must be enabled")
        if not (_whole(params.get("limit")) and 1 <= params["limit"] <= CRON_PAGE):
            problems.append(f"limit must be 1-{CRON_PAGE}")
        if not (_whole(params.get("offset")) and params["offset"] >= 0):
            problems.append("offset must be a whole number from 0")
    elif method == "cron.update":
        patch = params.get("patch") if isinstance(params.get("patch"), dict) else {}
        if not isinstance(patch.get("enabled"), bool):
            problems.append("patch.enabled must be true or false")
    return problems


def request_frame(number, method, params, *, nonce=None):
    """{"type":"req","id":"<n>:<uuid8>","method","params"}, after the strict-sending checks."""
    problems = check_params(method, params) + policy_problems(method, params)
    if problems:
        raise ValueError(f"refusing to send {method}: " + "; ".join(problems))
    return {"type": "req", "id": f"{number}:{nonce or uuid.uuid4().hex[:8]}", "method": method, "params": params}


def _whole(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _answer_map(value):
    return (isinstance(value, dict) and bool(value)
            and all(isinstance(key, str) and isinstance(item, list) and bool(item)
                    and all(isinstance(text, str) for text in item) for key, item in value.items()))
