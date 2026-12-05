"""Read-only observation broker for coding-sandbox SSH grants (#782).

One program, two roles:

* ``client`` (the default) runs as the ``sandbox-observe`` account under
  sshd's ForceCommand, and as that account's login shell. It has no journal
  access. It forwards the requested command line and sshd's ExposeAuthInfo
  record to the local broker socket and relays the answer.
* ``serve`` runs once per connection as a socket-activated systemd service
  with journal read access. It authorizes the request against the target's
  literal unit allowlist, runs a fixed, non-mutating systemctl or journalctl
  query, and writes one audit record to its own journal.

Nothing here passes a requested string through a shell: the command line is
split on whitespace into a fixed grammar, and every token must match a small
character set before it is interpreted.
"""

from __future__ import annotations

import base64
import json
import os
import pwd
import re
import socket
import struct
import subprocess
import sys
import time
from collections.abc import Callable
from dataclasses import dataclass
from typing import Any

SOCKET_PATH = "/run/sandbox-observe/broker.sock"
MAX_REQUEST_BYTES = 16384
MAX_OUTPUT_BYTES = 4 * 1024 * 1024
COMMAND_TIMEOUT_SECONDS = 20
DEFAULT_SINCE_SECONDS = 3600
MAX_SINCE_SECONDS = 24 * 3600
DEFAULT_LINES = 200
MAX_LINES = 1000

TOKEN_RE = re.compile(r"[A-Za-z0-9@:._-]{1,128}\Z")
DURATION_RE = re.compile(r"([1-9][0-9]{0,5})([smh])\Z")
COUNT_RE = re.compile(r"[1-9][0-9]{0,5}\Z")
DURATION_UNITS = {"s": 1, "m": 60, "h": 3600}

# Non-mutating properties for `status`. A fixed list rather than the whole
# `systemctl show` output, which includes command lines and environment.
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

USAGE = """usage:
  observe units
  observe status <unit>
  observe logs <unit> [--since <N>s|<N>m|<N>h] [--lines <N>]
logs defaults to the last 1h and at most 200 lines; --since is at most 24h
and --lines at most 1000. The leading `observe` is optional."""


class Denied(Exception):
    """A request the broker refuses; the message goes back to the caller."""


@dataclass(frozen=True)
class Request:
    verb: str
    unit: str | None = None
    since_seconds: int = DEFAULT_SINCE_SECONDS
    lines: int = DEFAULT_LINES


def safe_label(token: str) -> str:
    """A token as it may appear in an audit record."""
    return token[:32] if TOKEN_RE.fullmatch(token) else "?"


def parse_request(command: str | None, units: list[str]) -> Request:
    """Parse sshd's SSH_ORIGINAL_COMMAND into one allowed request."""
    if command is None:
        raise Denied("an interactive shell is not available; " + USAGE)
    if len(command) > 1024:
        raise Denied("command too long")
    tokens = command.split()
    if any(not TOKEN_RE.fullmatch(token) for token in tokens):
        raise Denied("command contains a character outside [A-Za-z0-9@:._-]")
    if tokens[:1] == ["observe"]:
        tokens = tokens[1:]
    if not tokens:
        raise Denied(USAGE)
    verb, arguments = tokens[0], tokens[1:]

    if verb == "units":
        if arguments:
            raise Denied("units takes no arguments")
        return Request("units")
    if verb not in {"status", "logs"}:
        raise Denied(f"unknown command {safe_label(verb)!r}; " + USAGE)
    if not arguments:
        raise Denied(f"{verb} needs a unit name")
    unit, options = arguments[0], arguments[1:]
    if unit not in units:
        raise Denied(f"unit {safe_label(unit)!r} is not published for inspection")
    if verb == "status":
        if options:
            raise Denied("status takes only a unit name")
        return Request("status", unit)

    since_seconds, lines = DEFAULT_SINCE_SECONDS, DEFAULT_LINES
    seen: set[str] = set()
    while options:
        option = options.pop(0)
        if option not in {"--since", "--lines"} or option in seen:
            raise Denied(f"unsupported or repeated logs option {safe_label(option)!r}")
        seen.add(option)
        if not options:
            raise Denied(f"{option} needs a value")
        value = options.pop(0)
        if option == "--since":
            match = DURATION_RE.fullmatch(value)
            if not match:
                raise Denied("--since takes <N>s, <N>m or <N>h")
            since_seconds = int(match[1]) * DURATION_UNITS[match[2]]
            if since_seconds > MAX_SINCE_SECONDS:
                raise Denied("--since is at most 24h")
        else:
            if not COUNT_RE.fullmatch(value):
                raise Denied("--lines takes a positive integer")
            lines = int(value)
            if lines > MAX_LINES:
                raise Denied(f"--lines is at most {MAX_LINES}")
    return Request("logs", unit, since_seconds, lines)


def read_ssh_string(blob: bytes, offset: int) -> tuple[bytes, int]:
    if offset + 4 > len(blob):
        raise ValueError("truncated")
    (length,) = struct.unpack_from(">I", blob, offset)
    offset += 4
    if offset + length > len(blob):
        raise ValueError("truncated")
    return blob[offset : offset + length], offset + length


def certificate_identity(auth_info: str) -> dict[str, str]:
    """The serial and key ID of the Ed25519 user certificate sshd accepted.

    sshd's ExposeAuthInfo record holds one ``publickey <type> <base64>`` line
    per successful authentication method. Anything unparseable is reported
    as unknown rather than trusted.
    """
    for line in auth_info.splitlines():
        fields = line.split()
        if len(fields) < 3 or fields[0] != "publickey":
            continue
        if fields[1] != "ssh-ed25519-cert-v01@openssh.com":
            continue
        try:
            blob = base64.b64decode(fields[2], validate=True)
            key_type, offset = read_ssh_string(blob, 0)
            if key_type != b"ssh-ed25519-cert-v01@openssh.com":
                continue
            _nonce, offset = read_ssh_string(blob, offset)
            _public_key, offset = read_ssh_string(blob, offset)
            if offset + 12 > len(blob):
                raise ValueError("truncated")
            (serial,) = struct.unpack_from(">Q", blob, offset)
            offset += 12  # serial (8) and certificate type (4)
            key_id, offset = read_ssh_string(blob, offset)
        except (ValueError, struct.error):
            continue
        label = key_id.decode("ascii", "replace")
        return {
            "serial": str(serial),
            "key_id": label if TOKEN_RE.fullmatch(label) else "?",
        }
    return {"serial": "unknown", "key_id": "unknown"}


Runner = Callable[[list[str]], tuple[int, bytes]]


def run_command(argv: list[str]) -> tuple[int, bytes]:
    """Run one fixed query with a bounded runtime and output size."""
    try:
        result = subprocess.run(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=COMMAND_TIMEOUT_SECONDS,
            check=False,
            env={
                "PATH": os.environ.get("PATH", ""),
                "LC_ALL": "C.UTF-8",
                "SYSTEMD_PAGER": "",
            },
        )
    except subprocess.TimeoutExpired:
        return 124, b"query timed out\n"
    output = result.stdout
    if len(output) > MAX_OUTPUT_BYTES:
        output = output[:MAX_OUTPUT_BYTES] + b"\n[output truncated]\n"
    return result.returncode, output


def query_argv(request: Request, now: float) -> list[str]:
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
    assert request.verb == "logs" and request.unit is not None
    return [
        "journalctl",
        "--no-pager",
        "--quiet",
        "--output=short-iso",
        f"--unit={request.unit}",
        f"--since=@{int(now) - request.since_seconds}",
        f"--lines={request.lines}",
    ]


def answer(
    request: Request, units: list[str], runner: Runner, now: float
) -> tuple[int, bytes]:
    if request.verb == "units":
        lines = []
        for unit in units:
            code, output = runner(
                [
                    "systemctl",
                    "show",
                    "--no-pager",
                    "--property=ActiveState,SubState",
                    "--value",
                    "--",
                    unit,
                ]
            )
            state = (
                " ".join(output.decode("utf-8", "replace").split())
                if code == 0
                else "unknown"
            )
            lines.append(f"{unit} {state}")
        return 0, ("\n".join(lines) + "\n").encode() if lines else b""
    return runner(query_argv(request, now))


def audit(
    config: dict[str, Any], identity: dict[str, str], fields: dict[str, str]
) -> None:
    """One metadata-only record per request; never a credential or payload."""
    record = {"target": config["target"], **identity, **fields}
    print(
        "sandbox-observe audit "
        + " ".join(f"{key}={value}" for key, value in record.items()),
        file=sys.stderr,
        flush=True,
    )


def handle(
    raw: bytes, config: dict[str, Any], runner: Runner, now: float
) -> tuple[int, bytes]:
    """Authorize and answer one client request; returns (status, body)."""
    try:
        message = json.loads(raw.decode("utf-8"))
        if not isinstance(message, dict):
            raise TypeError("not an object")
        command = message.get("command")
        auth_info = message.get("auth_info", "")
        if command is not None and not isinstance(command, str):
            raise TypeError("command is not a string")
        if not isinstance(auth_info, str):
            raise TypeError("auth_info is not a string")
    except (UnicodeDecodeError, ValueError, TypeError):
        audit(
            config,
            {"serial": "unknown", "key_id": "unknown"},
            {"verb": "?", "unit": "-", "result": "deny"},
        )
        return 2, b"malformed broker request\n"

    identity = certificate_identity(auth_info)
    units = config["units"]
    try:
        request = parse_request(command, units)
    except Denied as error:
        verb = safe_label(command.split()[0]) if command and command.split() else "-"
        audit(config, identity, {"verb": verb, "unit": "-", "result": "deny"})
        return 2, f"sandbox-observe: {error}\n".encode()

    audit(
        config,
        identity,
        {"verb": request.verb, "unit": request.unit or "-", "result": "allow"},
    )
    return answer(request, units, runner, now)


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
    with open(os.environ["SANDBOX_OBSERVE_CONFIG"], encoding="utf-8") as config_file:
        config = json.load(config_file)
    connection = socket.socket(fileno=os.dup(0))
    if peer_uid(connection) != pwd.getpwnam(config["account"]).pw_uid:
        audit(
            config,
            {"serial": "unknown", "key_id": "unknown"},
            {"verb": "-", "unit": "-", "result": "deny-peer"},
        )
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
    request = json.dumps(
        {"command": os.environ.get("SSH_ORIGINAL_COMMAND"), "auth_info": auth_info}
    ).encode()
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
            f"sandbox-observe: broker unavailable: {error.strerror or error}",
            file=sys.stderr,
        )
        return 1
    header, _, body = response.partition(b"\n")
    try:
        status = int(header)
    except ValueError:
        print("sandbox-observe: malformed broker answer", file=sys.stderr)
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
