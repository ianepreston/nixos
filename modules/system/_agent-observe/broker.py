"""Read-only observation broker for trusted agent SSH sessions (#1583).

One program, two roles:

* ``client`` (the default) runs as the ``agent-observe`` account under
  sshd's ForceCommand, and as that account's login shell. It has no journal
  or network access of its own. It forwards the requested command line,
  sshd's ExposeAuthInfo record and (for ``metrics`` only) a bounded stdin
  query to the local broker socket, then relays the answer.
* ``serve`` runs once per connection as a socket-activated systemd service
  with journal read access and loopback-only network access. It authorizes
  the request against a fixed grammar, runs a fixed read-only query, and
  writes one metadata-only audit record to its own journal.

Nothing here passes a requested string through a shell: the command line is
split on whitespace into a fixed grammar, every token must match a small
character set before it is interpreted, and query endpoints come only from
the broker configuration.
"""

from __future__ import annotations

import base64
import binascii
import hashlib
import json
import os
import pwd
import re
import socket
import struct
import subprocess
import sys
import time
import unicodedata
from collections.abc import Callable
from dataclasses import dataclass, replace
from typing import Any

SOCKET_PATH = "/run/agent-observe/broker.sock"
MAX_REQUEST_BYTES = 65536
MAX_INPUT_BYTES = 8192
MAX_OUTPUT_BYTES = 4 * 1024 * 1024
COMMAND_TIMEOUT_SECONDS = 20
DEFAULT_SINCE_SECONDS = 3600
DEFAULT_LINES = 200
MAX_LINES = 1000
MAX_LOGS_SINCE_SECONDS = 7 * 24 * 3600
DEFAULT_STEP_SECONDS = 60
MAX_COMMAND_BYTES = 1024

TOKEN_RE = re.compile(r"[A-Za-z0-9@:._/-]{1,128}\Z")
UNIT_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9@:._-]{0,127}\Z")
DURATION_RE = re.compile(r"([1-9][0-9]{0,5})([smhd])\Z")
COUNT_RE = re.compile(r"[1-9][0-9]{0,5}\Z")
DURATION_UNITS = {"s": 1, "m": 60, "h": 3600, "d": 86400}
ENDPOINT_RE = re.compile(r"http://(127\.0\.0\.1|\[::1\]):([1-9][0-9]{0,4})\Z")
# Unit suffixes whose journal/VictoriaLogs history is queryable with `logs`
# and `history`. Slices (system.slice and friends) aggregate every unit in
# them, and scopes carry per-session operator activity, so neither is
# exposed; `status` remains available for any syntactic unit name.
QUERY_UNIT_SUFFIXES = (
    ".service",
    ".timer",
    ".socket",
    ".mount",
    ".target",
    ".path",
    ".automount",
)

# Non-mutating properties for `status`, matching the sandbox observation
# broker. A fixed list rather than the whole `systemctl show` output, which
# includes command lines and environment.
STATUS_PROPERTIES = (
    "Id",
    "Description",
    "LoadState",
    "ActiveState",
    "SubState",
    "Result",
    "NRestarts",
    "ExecMainStatus",
    "ActiveEnterTimestamp",
    "StateChangeTimestamp",
)

FILESYSTEM_PATHS = ("/", "/nix", "/var", "/boot")
SYSTEM_LINK = "/run/current-system"
SYSTEM_PROFILE = "/nix/var/nix/profiles/system"

USAGE = """usage:
  failed
  status <unit>
  logs <unit> [--since <N>s|<N>m|<N>h|<N>d] [--lines <N>]
  history <unit> [--since ...] [--lines <N>] [--match <word>...]
  metrics [--since ...] [--step ...] (PromQL on stdin)
  system"""


class Denied(Exception):
    """A request the broker refuses; the message goes back to the caller."""


@dataclass(frozen=True)
class Request:
    verb: str
    unit: str | None = None
    since_seconds: int = DEFAULT_SINCE_SECONDS
    lines: int = DEFAULT_LINES
    step_seconds: int = DEFAULT_STEP_SECONDS
    matches: tuple[str, ...] = ()
    query: str | None = None


def safe_label(token: str) -> str:
    """A token as it may appear in an audit record."""
    return token if TOKEN_RE.fullmatch(token) else "?"


def format_window(seconds: int) -> str:
    for unit, size in (("d", 86400), ("h", 3600), ("m", 60)):
        if seconds % size == 0:
            return f"{seconds // size}{unit}"
    return f"{seconds}s"


def parse_duration(value: str, option: str) -> int:
    match = DURATION_RE.fullmatch(value)
    if not match:
        raise Denied(f"{option} takes <N>s, <N>m, <N>h or <N>d")
    return int(match[1]) * DURATION_UNITS[match[2]]


def parse_lines(value: str) -> int:
    if not COUNT_RE.fullmatch(value):
        raise Denied("--lines takes a positive integer")
    lines = int(value)
    if lines > MAX_LINES:
        raise Denied(f"--lines is at most {MAX_LINES}")
    return lines


def parse_logs_options(options: list[str]) -> tuple[int, int]:
    since_seconds, lines = DEFAULT_SINCE_SECONDS, DEFAULT_LINES
    seen: set[str] = set()
    remaining = list(options)
    while remaining:
        option = remaining.pop(0)
        if option not in {"--since", "--lines"} or option in seen:
            raise Denied(f"unsupported or repeated logs option {safe_label(option)!r}")
        seen.add(option)
        if not remaining:
            raise Denied(f"{option} needs a value")
        value = remaining.pop(0)
        if option == "--since":
            since_seconds = parse_duration(value, "--since")
            if since_seconds > MAX_LOGS_SINCE_SECONDS:
                raise Denied(
                    f"--since is at most {format_window(MAX_LOGS_SINCE_SECONDS)}"
                )
        else:
            lines = parse_lines(value)
    return since_seconds, lines


def parse_history_options(
    options: list[str], config: dict[str, Any]
) -> tuple[int, int, tuple[str, ...]]:
    since_seconds, lines = DEFAULT_SINCE_SECONDS, DEFAULT_LINES
    matches: tuple[str, ...] = ()
    seen: set[str] = set()
    remaining = list(options)
    max_since = int(config.get("history_retention_seconds", 0))
    while remaining:
        option = remaining.pop(0)
        if option not in {"--since", "--lines", "--match"} or option in seen:
            raise Denied(
                f"unsupported or repeated history option {safe_label(option)!r}"
            )
        seen.add(option)
        if option == "--match":
            if not remaining:
                raise Denied("--match needs at least one word")
            matches = tuple(remaining)
            break
        if not remaining:
            raise Denied(f"{option} needs a value")
        value = remaining.pop(0)
        if option == "--since":
            since_seconds = parse_duration(value, "--since")
            if since_seconds > max_since:
                raise Denied(f"--since is at most {format_window(max_since)}")
        else:
            lines = parse_lines(value)
    return since_seconds, lines, matches


def parse_metrics_options(
    options: list[str], config: dict[str, Any]
) -> tuple[int, int]:
    since_seconds, step_seconds = DEFAULT_SINCE_SECONDS, DEFAULT_STEP_SECONDS
    seen: set[str] = set()
    remaining = list(options)
    max_since = int(config.get("metrics_retention_seconds", 0))
    while remaining:
        option = remaining.pop(0)
        if option not in {"--since", "--step"} or option in seen:
            raise Denied(
                f"unsupported or repeated metrics option {safe_label(option)!r}"
            )
        seen.add(option)
        if not remaining:
            raise Denied(f"{option} needs a value")
        value = remaining.pop(0)
        seconds = parse_duration(value, option)
        if option == "--since":
            if seconds > max_since:
                raise Denied(f"--since is at most {format_window(max_since)}")
            since_seconds = seconds
        else:
            step_seconds = seconds
    return since_seconds, step_seconds


def parse_request(command: str | None, config: dict[str, Any]) -> Request:
    """Parse sshd's SSH_ORIGINAL_COMMAND into one allowed request."""
    if command is None:
        raise Denied("an interactive shell is not available; " + USAGE)
    if len(command) > MAX_COMMAND_BYTES:
        raise Denied("command too long")
    tokens = command.split()
    if any(not TOKEN_RE.fullmatch(token) for token in tokens):
        raise Denied("command contains a character outside [A-Za-z0-9@:._/-]")
    if not tokens:
        raise Denied(USAGE)
    verb, arguments = tokens[0], tokens[1:]

    if verb == "failed":
        if arguments:
            raise Denied("failed takes no arguments")
        return Request("failed")
    if verb == "system":
        if arguments:
            raise Denied("system takes no arguments")
        return Request("system")
    if verb not in {"status", "logs", "history", "metrics"}:
        raise Denied(f"unknown command {safe_label(verb)!r}; " + USAGE)
    if verb == "metrics":
        since_seconds, step_seconds = parse_metrics_options(arguments, config)
        return Request(
            "metrics",
            since_seconds=since_seconds,
            step_seconds=step_seconds,
        )
    if not arguments:
        raise Denied(f"{verb} needs a unit name")
    unit, options = arguments[0], arguments[1:]
    if not UNIT_RE.fullmatch(unit):
        raise Denied(f"invalid unit name {safe_label(unit)!r}")
    if verb in {"logs", "history"} and not unit.endswith(QUERY_UNIT_SUFFIXES):
        raise Denied(
            f"{verb} needs a full unit name ending in " + ", ".join(QUERY_UNIT_SUFFIXES)
        )
    withholds = {str(item) for item in config.get("withheld_units", [])}
    if verb in {"logs", "history"} and unit in withholds:
        raise Denied(f"unit {safe_label(unit)!r} is withheld from {verb}")
    if verb == "status":
        if options:
            raise Denied("status takes only a unit name")
        return Request("status", unit)
    if verb == "logs":
        since_seconds, lines = parse_logs_options(options)
        return Request("logs", unit, since_seconds=since_seconds, lines=lines)
    since_seconds, lines, matches = parse_history_options(options, config)
    return Request(
        "history",
        unit,
        since_seconds=since_seconds,
        lines=lines,
        matches=matches,
    )


def parse_metrics_input(value: str | None) -> str:
    """Validate the bounded PromQL query read from stdin."""
    if value is None:
        raise Denied("metrics needs a PromQL query on stdin")
    try:
        encoded = value.encode("utf-8")
    except UnicodeEncodeError:
        raise Denied("query is not valid UTF-8") from None
    if len(encoded) > MAX_INPUT_BYTES:
        raise Denied(f"query is at most {MAX_INPUT_BYTES} bytes")
    if not value.strip():
        raise Denied("query is empty")
    for char in value:
        if unicodedata.category(char) == "Cc" and not char.isspace():
            raise Denied("query contains a control character")
    return value


def key_fingerprint(auth_info: str) -> str:
    """The SHA256 fingerprint of the public key sshd accepted, or unknown.

    sshd's ExposeAuthInfo record holds one ``publickey <type> <base64>`` line
    per successful authentication method. Only the fingerprint is audited;
    the key itself never leaves this function.
    """
    for line in auth_info.splitlines():
        fields = line.split()
        if len(fields) < 3 or fields[0] != "publickey":
            continue
        try:
            blob = base64.b64decode(fields[2], validate=True)
        except (binascii.Error, ValueError):
            continue
        if not blob:
            continue
        digest = hashlib.sha256(blob).digest()
        encoded = base64.b64encode(digest).decode("ascii").rstrip("=")
        return f"SHA256:{encoded}"
    return "unknown"


def validate_endpoint(url: str) -> str:
    """Allow only a fixed loopback HTTP endpoint from broker config."""
    match = ENDPOINT_RE.fullmatch(url) if isinstance(url, str) else None
    if not match:
        raise ValueError(
            "endpoint must be http://127.0.0.1:<port> or http://[::1]:<port>"
        )
    if int(match.group(2)) > 65535:
        raise ValueError("endpoint port is out of range")
    return url


def quote_logsql_phrase(value: str) -> str:
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def history_query(request: Request) -> str:
    assert request.unit is not None
    query = f'_time:{request.since_seconds}s unit:="{request.unit}"'
    if request.matches:
        query += " " + quote_logsql_phrase(" ".join(request.matches))
    return query


def curl_prefix() -> list[str]:
    return [
        "curl",
        "-q",
        "--silent",
        "--show-error",
        "--fail-with-body",
        "--max-time",
        str(COMMAND_TIMEOUT_SECONDS),
        "--get",
        "--proto",
        "=http",
    ]


def query_argv(request: Request, config: dict[str, Any], now: float) -> list[str]:
    if request.verb == "failed":
        return [
            "systemctl",
            "list-units",
            "--state=failed",
            "--no-legend",
            "--no-pager",
        ]
    if request.verb == "status":
        assert request.unit is not None
        return [
            "systemctl",
            "show",
            "--no-pager",
            "--property=" + ",".join(STATUS_PROPERTIES),
            "--",
            request.unit,
        ]
    if request.verb == "logs":
        assert request.unit is not None
        return [
            "journalctl",
            "--no-pager",
            "--quiet",
            "--output=short-iso",
            f"--unit={request.unit}",
            f"--since=@{int(now) - request.since_seconds}",
            f"--lines={request.lines}",
        ]
    if request.verb == "history":
        base = validate_endpoint(config["victorialogs_url"])
        return curl_prefix() + [
            "--data-urlencode",
            f"query={history_query(request)}",
            "--data-urlencode",
            f"limit={request.lines}",
            base + "/select/logsql/query",
        ]
    if request.verb == "metrics":
        base = validate_endpoint(config["victoriametrics_url"])
        return curl_prefix() + [
            "--data-urlencode",
            "query@-",
            "--data-urlencode",
            f"start={int(now) - request.since_seconds}",
            "--data-urlencode",
            f"end={int(now)}",
            "--data-urlencode",
            f"step={request.step_seconds}",
            base + "/api/v1/query_range",
        ]
    raise ValueError(f"no query defined for {request.verb}")


Runner = Callable[[list[str], bytes | None], tuple[int, bytes]]


def run_command(argv: list[str], input_bytes: bytes | None = None) -> tuple[int, bytes]:
    """Run one fixed query with a bounded runtime and output size."""
    kwargs: dict[str, Any] = {}
    if input_bytes is None:
        kwargs["stdin"] = subprocess.DEVNULL
    else:
        kwargs["input"] = input_bytes
    try:
        result = subprocess.run(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=COMMAND_TIMEOUT_SECONDS,
            check=False,
            env={
                "PATH": os.environ.get("PATH", ""),
                "LC_ALL": "C.UTF-8",
                "SYSTEMD_PAGER": "",
            },
            **kwargs,
        )
    except subprocess.TimeoutExpired:
        return 124, b"query timed out\n"
    output = result.stdout
    if len(output) > MAX_OUTPUT_BYTES:
        output = output[:MAX_OUTPUT_BYTES] + b"\n[output truncated]\n"
    return result.returncode, output


def read_system(
    readlink: Callable[[str], str] = os.readlink,
    stat: Callable[[str], os.stat_result] = os.stat,
    statvfs: Callable[[str], Any] = os.statvfs,
    clock_gettime: Callable[[int], tuple[float, float]] = time.clock_gettime,
) -> dict[str, Any]:
    """Collect system identity and local filesystem usage without network."""
    try:
        system = readlink(SYSTEM_LINK)
    except OSError:
        system = None
    generation = None
    try:
        profile = os.path.basename(readlink(SYSTEM_PROFILE))
        match = re.fullmatch(r"system-([0-9]+)-link", profile)
        if match:
            generation = int(match.group(1))
    except OSError:
        pass
    clock_id = getattr(time, "CLOCK_BOOTTIME", None)
    uptime = None
    if clock_id is not None:
        try:
            uptime = int(clock_gettime(clock_id))
        except OSError:
            uptime = None
    filesystems = []
    seen_devices: set[int] = set()
    for path in FILESYSTEM_PATHS:
        try:
            device = stat(path).st_dev
            if device in seen_devices:
                continue
            stats = statvfs(path)
        except OSError:
            continue
        seen_devices.add(device)
        total = stats.f_blocks * stats.f_frsize
        free = stats.f_bfree * stats.f_frsize
        filesystems.append(
            {
                "mountpoint": path,
                "total_bytes": total,
                "used_bytes": total - free,
                "available_bytes": stats.f_bavail * stats.f_frsize,
            }
        )
    return {
        "system": system,
        "generation": generation,
        "uptime_seconds": uptime,
        "filesystems": filesystems,
    }


def answer(
    request: Request,
    config: dict[str, Any],
    runner: Runner,
    now: float,
) -> tuple[int, bytes]:
    if request.verb == "system":
        return 0, (json.dumps(read_system(), sort_keys=True) + "\n").encode()
    input_bytes = None
    if request.verb == "metrics":
        if request.query is None:
            raise ValueError("metrics request has no query")
        input_bytes = request.query.encode("utf-8")
    return runner(query_argv(request, config, now), input_bytes)


def audit(
    config: dict[str, Any],
    key: str,
    verb: str,
    unit: str,
    result: str,
) -> None:
    """One metadata-only record per request; never a query, literal or output."""
    print(
        f"agent-observe audit target={config['target']} key={key} "
        f"verb={verb} unit={unit} result={result}",
        file=sys.stderr,
        flush=True,
    )


def handle(
    raw: bytes,
    config: dict[str, Any],
    runner: Runner,
    now: float,
) -> tuple[int, bytes]:
    """Authorize and answer one client request; returns (status, body)."""
    try:
        message = json.loads(raw.decode("utf-8"))
        if not isinstance(message, dict):
            raise TypeError("not an object")
        command = message.get("command")
        auth_info = message.get("auth_info", "")
        input_value = message.get("input")
        if command is not None and not isinstance(command, str):
            raise TypeError("command is not a string")
        if not isinstance(auth_info, str):
            raise TypeError("auth_info is not a string")
        if input_value is not None and not isinstance(input_value, str):
            raise TypeError("input is not a string")
    except (UnicodeDecodeError, ValueError, TypeError):
        audit(config, "unknown", "?", "-", "deny")
        return 2, b"malformed broker request\n"

    key = key_fingerprint(auth_info)
    try:
        request = parse_request(command, config)
        if request.verb == "metrics":
            request = replace(request, query=parse_metrics_input(input_value))
        elif input_value is not None:
            raise Denied("input is only accepted for metrics")
    except Denied as error:
        tokens = command.split() if isinstance(command, str) else []
        verb = safe_label(tokens[0]) if tokens else "-"
        unit = "-"
        if (
            tokens
            and tokens[0] in {"status", "logs", "history"}
            and len(tokens) > 1
            and UNIT_RE.fullmatch(tokens[1])
        ):
            unit = tokens[1]
        audit(config, key, verb, unit, "deny")
        return 2, f"agent-observe: {error}\n".encode()

    audit(config, key, request.verb, request.unit or "-", "allow")
    return answer(request, config, runner, now)


def peer_uid(connection: socket.socket) -> int:
    credentials = connection.getsockopt(
        socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")
    )
    _pid, uid, _gid = struct.unpack("3i", credentials)
    return uid


def read_request(stream: Any) -> bytes:
    data = b""
    while b"\n" not in data:
        chunk = stream.read(4096)
        if not chunk:
            break
        data += chunk
        if len(data) > MAX_REQUEST_BYTES:
            raise ValueError("request too large")
    return data.split(b"\n", 1)[0]


def serve() -> int:
    """systemd Accept=yes: stdin and stdout are the accepted connection."""
    with open(os.environ["AGENT_OBSERVE_CONFIG"], encoding="utf-8") as config_file:
        config = json.load(config_file)
    try:
        validate_endpoint(config["victorialogs_url"])
        validate_endpoint(config["victoriametrics_url"])
    except (KeyError, ValueError) as error:
        print(f"agent-observe: invalid config: {error}", file=sys.stderr)
        return 1
    connection = socket.socket(fileno=os.dup(0))
    if peer_uid(connection) != pwd.getpwnam(config["account"]).pw_uid:
        audit(config, "unknown", "-", "-", "deny-peer")
        return 1
    try:
        raw = read_request(sys.stdin.buffer)
    except ValueError:
        raw = b""
    status, body = handle(raw, config, run_command, time.time())
    sys.stdout.buffer.write(f"{status}\n".encode() + body)
    sys.stdout.buffer.flush()
    return 0


def client() -> int:
    """Relay one request; the only program the observer account runs."""
    auth_info = ""
    auth_path = os.environ.get("SSH_USER_AUTH")
    if auth_path:
        try:
            with open(auth_path, encoding="utf-8", errors="replace") as auth_file:
                auth_info = auth_file.read(MAX_REQUEST_BYTES // 2)
        except OSError:
            auth_info = ""
    command = os.environ.get("SSH_ORIGINAL_COMMAND")
    message: dict[str, Any] = {"command": command, "auth_info": auth_info}
    tokens = command.split() if command else []
    if tokens[:1] == ["metrics"]:
        data = sys.stdin.buffer.read(MAX_INPUT_BYTES + 1)
        message["input"] = data.decode("utf-8", "replace")
    request = json.dumps(message).encode()
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
            connection.settimeout(COMMAND_TIMEOUT_SECONDS * 3)
            connection.connect(SOCKET_PATH)
            connection.sendall(request + b"\n")
            connection.shutdown(socket.SHUT_WR)
            response = b""
            while chunk := connection.recv(65536):
                response += chunk
                if len(response) > MAX_OUTPUT_BYTES + 4096:
                    break
    except OSError as error:
        print(
            f"agent-observe: broker unavailable: {error.strerror or error}",
            file=sys.stderr,
        )
        return 1
    header, _, body = response.partition(b"\n")
    try:
        status = int(header)
    except ValueError:
        print("agent-observe: malformed broker answer", file=sys.stderr)
        return 1
    (sys.stderr if status == 2 else sys.stdout).buffer.write(body)
    return status


def main(argv: list[str]) -> int:
    # sshd starts the login shell as `<shell> -c <ForceCommand>`; any
    # argument other than `serve` means the client role.
    if argv[:1] == ["serve"]:
        return serve()
    return client()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
