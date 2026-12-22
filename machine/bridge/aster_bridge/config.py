"""The bridge's settings: environment variables over /etc/aster-bridge/bridge.env (design §4.9).

systemd hands bridge.env to the service as its environment. A command run by hand (`aster-bridge pair`, `status`)
gets no such environment, so load_config() reads the file as well; a real environment variable wins over the file.

- ASTER_API_BASE has no default: the bridge never guesses where aster-api is, so a test or a desk rehearsal cannot
  reach the live server by accident. It is https, or http to a loopback or private-network address (the LAN dev
  server of the desk rehearsal).
- OPENCLAW_GATEWAY_URL is ws:// to a loopback address with a port. The gateway is never reachable from outside the VM,
  and OpenClaw trusts a backend client without a device identity only on a direct loopback connection.
- A bad value for a tuning setting falls back to its default with one short warning (80 characters or fewer, so the
  heartbeat can carry it) instead of stopping the bridge; a bad ASTER_BRIDGE_EXEC falls back to the safer lens mode,
  never to auto (unset still means auto). A bad address, path or runtime is a ConfigError.
- The gateway token lives in its own 0600 file and is read only when the gateway client connects. No message here
  ever carries a secret: errors and warnings name settings and paths only.
"""

from __future__ import annotations

import ipaddress
import math
import os
import re
from dataclasses import dataclass
from urllib.parse import urlsplit

DEFAULT_ENV_FILE = "/etc/aster-bridge/bridge.env"
DEFAULT_ORIGIN = "https://aster-web.example.com"
DEFAULT_GATEWAY_URL = "ws://127.0.0.1:18789"
DEFAULT_TOKEN_FILE = "/etc/aster-bridge/gateway.token"
DEFAULT_STATE = "/var/lib/aster-bridge/state.json"
DEFAULT_BUSY_FILE = "/run/aster-bridge/busy"
DEFAULT_UPDATE_STATUS = "/var/lib/aster-update/status"

RUNTIMES = ("openclaw", "standin")  # standin: the stand-in gateway of the desk rehearsal (same protocol)
EXEC_MODES = ("auto", "lens")  # auto: unscoped exec approvals are allowed at once (the owner's choice)
IDLE_POLLS = ("long",)  # ASTER_BRIDGE_IDLE_POLL=short is cut from phase 1
LOG_LEVELS = ("info", "debug")
MAX_JOBS = 3  # WIRE.md limits.jobs.maxRunning
DEFAULT_TOKEN_CAP = 2_000_000
DEFAULT_COST_CAP_USD = 5.0  # critique B12, PLAN §5.5: about $5 a job
TOKEN_FILE_MAX = 4096

_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
_PRIVATE_NETS = tuple(ipaddress.ip_network(net) for net in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))


class ConfigError(Exception):
    """A setting the bridge cannot work with. The message names the setting or the file, never a secret."""


@dataclass(frozen=True)
class Config:
    api_base: str
    origin: str = DEFAULT_ORIGIN
    gateway_url: str = DEFAULT_GATEWAY_URL
    gateway_token_file: str = DEFAULT_TOKEN_FILE
    state_path: str = DEFAULT_STATE
    runtime: str = "openclaw"
    max_jobs: int = MAX_JOBS
    exec_mode: str = "auto"
    idle_poll: str = "long"
    job_token_cap: int = DEFAULT_TOKEN_CAP
    job_cost_cap_usd: float = DEFAULT_COST_CAP_USD
    log_level: str = "info"
    busy_file: str = DEFAULT_BUSY_FILE
    update_status_file: str = DEFAULT_UPDATE_STATUS
    warnings: tuple = ()


def load_config(environ=None, env_file=None):
    """The settings from `environ` (os.environ by default) over the env file.

    The env file is `env_file`, else $ASTER_BRIDGE_ENV_FILE, else /etc/aster-bridge/bridge.env. A missing file is
    fine (the desk rehearsal has none).
    """
    environ = dict(os.environ if environ is None else environ)
    path = os.fspath(env_file) if env_file is not None else environ.get("ASTER_BRIDGE_ENV_FILE") or DEFAULT_ENV_FILE
    values, unreadable = _env_file_values(path)
    values.update(environ)
    warnings = []

    def get(name):
        return str(values.get(name) or "").strip()

    api_raw = get("ASTER_API_BASE")
    if not api_raw:
        hint = f" ({path} is not readable: run this as the aster-bridge user)" if unreadable else ""
        raise ConfigError("ASTER_API_BASE is not set" + hint)
    runtime = (get("ASTER_BRIDGE_RUNTIME") or "openclaw").lower()
    if runtime == "hermes":
        raise ConfigError("ASTER_BRIDGE_RUNTIME=hermes: the Hermes runtime is not built yet (phase 1 runs OpenClaw)")
    if runtime not in RUNTIMES:
        raise ConfigError("ASTER_BRIDGE_RUNTIME must be openclaw or standin")

    def path_setting(name, default):
        return _abs_path(name, get(name) or default)

    return Config(
        api_base=_web_base("ASTER_API_BASE", api_raw),
        origin=_web_base("ASTER_ORIGIN", get("ASTER_ORIGIN") or DEFAULT_ORIGIN),
        gateway_url=_gateway_url(get("OPENCLAW_GATEWAY_URL") or DEFAULT_GATEWAY_URL),
        gateway_token_file=path_setting("OPENCLAW_GATEWAY_TOKEN_FILE", DEFAULT_TOKEN_FILE),
        state_path=path_setting("ASTER_BRIDGE_STATE", DEFAULT_STATE),
        runtime=runtime,
        max_jobs=_max_jobs(get("ASTER_BRIDGE_MAX_JOBS"), warnings),
        exec_mode=_choice("ASTER_BRIDGE_EXEC", get("ASTER_BRIDGE_EXEC"), EXEC_MODES, warnings),
        idle_poll=_choice("ASTER_BRIDGE_IDLE_POLL", get("ASTER_BRIDGE_IDLE_POLL"), IDLE_POLLS, warnings),
        job_token_cap=_positive("ASTER_BRIDGE_JOB_TOKEN_CAP", get("ASTER_BRIDGE_JOB_TOKEN_CAP"), DEFAULT_TOKEN_CAP,
                                warnings, whole=True),
        job_cost_cap_usd=_positive("ASTER_BRIDGE_JOB_COST_CAP_USD", get("ASTER_BRIDGE_JOB_COST_CAP_USD"),
                                   DEFAULT_COST_CAP_USD, warnings, whole=False),
        log_level=_choice("ASTER_BRIDGE_LOG", get("ASTER_BRIDGE_LOG"), LOG_LEVELS, warnings),
        busy_file=path_setting("ASTER_BRIDGE_BUSY_FILE", DEFAULT_BUSY_FILE),
        update_status_file=path_setting("ASTER_UPDATE_STATUS_FILE", DEFAULT_UPDATE_STATUS),
        warnings=tuple(warnings),
    )


def read_env_file(path):
    """The KEY=VALUE lines of a systemd EnvironmentFile.

    Blank lines, comments (# or ;), a leading `export ` and one pair of surrounding quotes are handled; any other
    line is skipped.
    """
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    values = {}
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line[0] in "#;":
            continue
        if line.startswith("export "):
            line = line[len("export "):].lstrip()
        name, sep, value = line.partition("=")
        name = name.strip()
        if not sep or not _NAME.fullmatch(name):
            continue
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
            value = value[1:-1]
        values[name] = value
    return values


def read_gateway_token(path):
    """The OpenClaw gateway token from its file (0600, written by machine-setup.sh --continue). Never logged."""
    path = os.fspath(path)
    try:
        with open(path, "rb") as handle:
            data = handle.read(TOKEN_FILE_MAX + 1)
    except FileNotFoundError:
        raise ConfigError(f"the gateway token file {path} is missing (machine-setup.sh --continue writes it)") from None
    except OSError:
        raise ConfigError(f"the gateway token file {path} is not readable by this user") from None
    if len(data) > TOKEN_FILE_MAX:
        raise ConfigError(f"the gateway token file {path} is too long to hold a token")
    try:
        token = data.decode("utf-8").strip()
    except UnicodeDecodeError:
        raise ConfigError(f"the gateway token file {path} is not text") from None
    if not token:
        raise ConfigError(f"the gateway token file {path} is empty")
    if any(char.isspace() for char in token):
        raise ConfigError(f"the gateway token file {path} holds more than one word")
    return token


def loose_permissions(path):
    """True when a secret file can be read or written by anyone but its owner (it should be 0600)."""
    return bool(os.stat(path).st_mode & 0o077)


def _env_file_values(path):
    try:
        return read_env_file(path), False
    except FileNotFoundError:
        return {}, False
    except (OSError, UnicodeDecodeError):
        return {}, True


def _web_base(name, raw):
    """scheme://host[:port]: https, or http to a loopback or private address; no user, path, query or fragment."""
    try:
        parts = urlsplit(raw)
        parts.port  # a bad port raises ValueError
    except ValueError:
        raise ConfigError(f"{name} is not a valid URL") from None
    if parts.scheme not in ("https", "http") or not parts.hostname:
        raise ConfigError(f"{name} must be an https:// address")
    if "@" in parts.netloc:
        raise ConfigError(f"{name} must not carry a user name or password")
    if parts.path not in ("", "/") or parts.query or parts.fragment:
        raise ConfigError(f"{name} must be scheme://host[:port] with nothing after it")
    if parts.scheme == "http" and not _local_host(parts.hostname):
        raise ConfigError(f"{name} must use https (http only for a loopback or private address)")
    return f"{parts.scheme}://{parts.netloc}"


def _gateway_url(raw):
    name = "OPENCLAW_GATEWAY_URL"
    try:
        parts = urlsplit(raw)
        port = parts.port
    except ValueError:
        raise ConfigError(f"{name} is not a valid URL") from None
    if parts.scheme != "ws" or not parts.hostname or not _loopback(parts.hostname):
        raise ConfigError(f"{name} must be ws:// to loopback (127.0.0.1, localhost or [::1])")
    if port is None:
        raise ConfigError(f"{name} needs the gateway's port (18789)")
    if "@" in parts.netloc or parts.path not in ("", "/") or parts.query or parts.fragment:
        raise ConfigError(f"{name} must be ws://<loopback>:<port> with nothing after it")
    return f"ws://{parts.netloc}"


def _loopback(host):
    if host.lower() == "localhost":
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


def _local_host(host):
    if _loopback(host):
        return True
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        return False
    return any(address.version == net.version and address in net for net in _PRIVATE_NETS)


def _abs_path(name, raw):
    if not os.path.isabs(raw):
        raise ConfigError(f"{name} must be an absolute path")
    return raw


def _choice(name, raw, choices, warnings):
    default = choices[0]
    if not raw:
        return default
    value = raw.lower()
    if value in choices:
        return value
    if name == "ASTER_BRIDGE_IDLE_POLL" and value == "short":
        warnings.append(f"{name}=short is not built yet; using {default}")
    elif name == "ASTER_BRIDGE_EXEC":  # a value it cannot read means the safer mode, never the freedom setting
        warnings.append(f"{name} must be auto or lens; using lens")
        return "lens"
    else:
        warnings.append(f"{name} must be {' or '.join(choices)}; using {default}")
    return default


def _max_jobs(raw, warnings):
    if not raw:
        return MAX_JOBS
    try:
        number = int(raw)
    except ValueError:
        warnings.append(f"ASTER_BRIDGE_MAX_JOBS is not a whole number; using {MAX_JOBS}")
        return MAX_JOBS
    if 1 <= number <= MAX_JOBS:
        return number
    kept = min(max(number, 1), MAX_JOBS)
    warnings.append(f"ASTER_BRIDGE_MAX_JOBS must be 1 to {MAX_JOBS}; using {kept}")
    return kept


def _positive(name, raw, default, warnings, whole):
    if not raw:
        return default
    try:
        number = int(raw) if whole else float(raw)
    except ValueError:
        number = None
    if number is None or not math.isfinite(number) or number <= 0:
        kind = "a positive whole number" if whole else "a positive number"
        shown = str(default) if whole else f"{default:g}"
        warnings.append(f"{name} must be {kind}; using {shown}")
        return default
    return number
