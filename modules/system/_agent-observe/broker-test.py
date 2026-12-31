"""Dependency-free tests for the agent SSH observation broker."""

from __future__ import annotations

import base64
import contextlib
import hashlib
import importlib.util
import io
import json
import os
import socket
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

BROKER_PATH = Path(sys.argv.pop(1)).resolve()
SPEC = importlib.util.spec_from_file_location("agent_observe_broker", BROKER_PATH)
assert SPEC and SPEC.loader
BROKER = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = BROKER
SPEC.loader.exec_module(BROKER)

CONFIG = {
    "account": "agent-observe",
    "target": "amos1-agent-observe",
    "withheld_units": ["caddy.service"],
    "victorialogs_url": "http://127.0.0.1:9428",
    "victoriametrics_url": "http://127.0.0.1:8428",
    "history_retention_seconds": 30 * 86400,
    "metrics_retention_seconds": 45 * 86400,
}
NOW = 1_800_000_000.0
AUTH_INFO = "publickey ssh-ed25519 " + base64.b64encode(b"agent-key").decode()
KEY = "SHA256:" + base64.b64encode(
    hashlib.sha256(b"agent-key").digest()
).decode().rstrip("=")
MISSING = object()


class Recorder:
    def __init__(self, output: bytes = b"out\n", code: int = 0) -> None:
        self.calls: list[list[str]] = []
        self.inputs: list[bytes | None] = []
        self.output = output
        self.code = code

    def __call__(
        self, argv: list[str], input_bytes: bytes | None = None
    ) -> tuple[int, bytes]:
        self.calls.append(argv)
        self.inputs.append(input_bytes)
        return self.code, self.output


class ParseTest(unittest.TestCase):
    def test_allowed_grammar(self) -> None:
        self.assertEqual(
            BROKER.parse_request("failed", CONFIG), BROKER.Request("failed")
        )
        self.assertEqual(
            BROKER.parse_request("status llama-cpp.service", CONFIG),
            BROKER.Request("status", "llama-cpp.service"),
        )
        self.assertEqual(
            BROKER.parse_request("logs nginx.service", CONFIG),
            BROKER.Request("logs", "nginx.service", 3600, 200),
        )
        self.assertEqual(
            BROKER.parse_request("logs nginx.service --lines 50 --since 90m", CONFIG),
            BROKER.Request("logs", "nginx.service", 5400, 50),
        )
        self.assertEqual(
            BROKER.parse_request("logs nginx.service --since 7d --lines 1000", CONFIG),
            BROKER.Request("logs", "nginx.service", 604800, 1000),
        )
        self.assertEqual(
            BROKER.parse_request("history nginx.service", CONFIG),
            BROKER.Request("history", "nginx.service", 3600, 200),
        )
        self.assertEqual(
            BROKER.parse_request(
                "history nginx.service --since 30d --lines 100 --match connection refused",
                CONFIG,
            ),
            BROKER.Request(
                "history",
                "nginx.service",
                30 * 86400,
                100,
                matches=("connection", "refused"),
            ),
        )
        self.assertEqual(
            BROKER.parse_request(
                "history nginx.service --match foo-bar/1:2_x.y",
                CONFIG,
            ).matches,
            ("foo-bar/1:2_x.y",),
        )
        self.assertEqual(
            BROKER.parse_request("metrics", CONFIG),
            BROKER.Request("metrics", since_seconds=3600, step_seconds=60),
        )
        self.assertEqual(
            BROKER.parse_request("metrics --since 45d --step 5m", CONFIG),
            BROKER.Request("metrics", since_seconds=45 * 86400, step_seconds=300),
        )
        self.assertEqual(
            BROKER.parse_request("system", CONFIG), BROKER.Request("system")
        )

    def test_status_allows_withheld_units(self) -> None:
        self.assertEqual(
            BROKER.parse_request("status caddy.service", CONFIG),
            BROKER.Request("status", "caddy.service"),
        )

    def test_rejections(self) -> None:
        cases = {
            None: "interactive shell",
            "": "usage",
            "   ": "usage",
            "x" * 2000: "too long",
            "observe failed": "unknown command",
            "bash -c id": "unknown command",
            "sh -c id": "unknown command",
            "sudo -n true": "unknown command",
            "systemctl restart nginx.service": "unknown command",
            "podman restart x": "unknown command",
            "restart nginx.service": "unknown command",
            "internal-sftp": "unknown command",
            "scp -t /tmp": "unknown command",
            "sftp": "unknown command",
            "sftp-server": "unknown command",
            "-L 8080:localhost:80": "unknown command",
            "show nginx.service": "unknown command",
            "cat /etc/passwd": "unknown command",
            "journalctl -u nginx.service": "unknown command",
            "curl http://127.0.0.1:9428": "unknown command",
            "failed extra": "no arguments",
            "system extra": "no arguments",
            "status": "needs a unit",
            "logs": "needs a unit",
            "history": "needs a unit",
            "status nginx.service --full": "only a unit",
            "logs caddy": "full unit name",
            "logs system.slice": "full unit name",
            "logs caddy.scope": "full unit name",
            "logs caddy.service": "withheld",
            "history caddy": "full unit name",
            "history service": "full unit name",
            "history filterlog": "full unit name",
            "history system.slice": "full unit name",
            "history caddy.service": "withheld",
            "logs nginx*": "character outside",
            "logs nginx.service; id": "character outside",
            "logs $(id)": "character outside",
            "logs `id`": "character outside",
            "logs nginx.service > /tmp/x": "character outside",
            "logs nginx.service < /etc/passwd": "character outside",
            "logs nginx.service | cat": "character outside",
            "logs nginx.service && id": "character outside",
            "logs nginx.service &": "character outside",
            "logs nginx?": "character outside",
            "logs 'nginx.service'": "character outside",
            'logs "nginx.service"': "character outside",
            "logs FOO=bar": "character outside",
            "logs ../../etc/shadow": "invalid unit",
            "logs .hidden": "invalid unit",
            "logs " + "a" * 129: "character outside",
            "logs nginx.service --follow": "unsupported",
            "logs nginx.service -f": "unsupported",
            "logs nginx.service --since": "needs a value",
            "logs nginx.service --since 8d": "at most 7d",
            "logs nginx.service --since 0m": "takes <N>",
            "logs nginx.service --since -1h": "takes <N>",
            "logs nginx.service --since 1w": "takes <N>",
            "logs nginx.service --lines 1001": "at most 1000",
            "logs nginx.service --lines 0": "positive integer",
            "logs nginx.service --lines 5 --lines 6": "repeated",
            "logs nginx.service --grep x": "unsupported",
            "logs nginx.service --output=json": "character outside",
            "history nginx.service --since 31d": "at most 30d",
            "history nginx.service --match": "needs at least one word",
            "metrics extra": "unsupported or repeated metrics option",
            "metrics --lines 5": "unsupported or repeated metrics option",
            "metrics --since 46d": "at most 45d",
            "metrics --step 0s": "takes <N>",
            "metrics --since 2h --since 3h": "repeated",
        }
        for command, message in cases.items():
            with self.subTest(command=command):
                with self.assertRaises(BROKER.Denied) as raised:
                    BROKER.parse_request(command, CONFIG)
                self.assertIn(message, str(raised.exception))

    def test_metrics_input_validation(self) -> None:
        self.assertEqual(BROKER.parse_metrics_input("up\n"), "up\n")
        self.assertEqual(
            BROKER.parse_metrics_input('up{job="node"}'),
            'up{job="node"}',
        )
        for value, message in (
            (None, "needs a PromQL query"),
            ("", "empty"),
            (" \t\n", "empty"),
            ("up\x00", "control character"),
            ("up\x07", "control character"),
            ("up\x7f", "control character"),
            ("up\x9f", "control character"),
            ("x" * (BROKER.MAX_INPUT_BYTES + 1), "at most 8192 bytes"),
        ):
            with self.subTest(value=repr(value)[:40]):
                with self.assertRaises(BROKER.Denied) as raised:
                    BROKER.parse_metrics_input(value)
                self.assertIn(message, str(raised.exception))


class EndpointTest(unittest.TestCase):
    def test_loopback_http_endpoints_only(self) -> None:
        self.assertEqual(
            BROKER.validate_endpoint("http://127.0.0.1:9428"),
            "http://127.0.0.1:9428",
        )
        self.assertEqual(
            BROKER.validate_endpoint("http://[::1]:8428"),
            "http://[::1]:8428",
        )
        for url in (
            "https://127.0.0.1:9428",
            "http://localhost:9428",
            "http://127.0.0.1",
            "http://127.0.0.1:0",
            "http://127.0.0.1:65536",
            "http://127.0.0.1:9428/",
            "http://127.0.0.1:9428@evil.example",
            "http://127.0.0.2:9428",
            "http://[::1]:8428/api",
            "",
        ):
            with self.subTest(url=url), self.assertRaises(ValueError):
                BROKER.validate_endpoint(url)


class IdentityTest(unittest.TestCase):
    def test_key_fingerprint(self) -> None:
        self.assertEqual(BROKER.key_fingerprint(AUTH_INFO), KEY)
        self.assertEqual(BROKER.key_fingerprint("password\n" + AUTH_INFO + "\n"), KEY)
        for info in (
            "",
            "password",
            "publickey ssh-ed25519 !!!",
            "publickey ssh-ed25519 " + base64.b64encode(b"").decode(),
        ):
            with self.subTest(info=info):
                self.assertEqual(BROKER.key_fingerprint(info), "unknown")

    def test_audit_format(self) -> None:
        audit = io.StringIO()
        with contextlib.redirect_stderr(audit):
            BROKER.audit(CONFIG, KEY, "logs", "nginx.service", "deny-peer")
        self.assertEqual(
            audit.getvalue(),
            "agent-observe audit target=amos1-agent-observe "
            f"key={KEY} verb=logs unit=nginx.service result=deny-peer\n",
        )


class HandleTest(unittest.TestCase):
    def run_handle(
        self,
        command: str | None,
        runner: Recorder,
        input_value: object = MISSING,
        auth_info: str = AUTH_INFO,
        config: dict = CONFIG,
    ) -> tuple[int, bytes, str]:
        message: dict[str, object] = {
            "command": command,
            "auth_info": auth_info,
        }
        if input_value is not MISSING:
            message["input"] = input_value
        raw = json.dumps(message).encode()
        audit = io.StringIO()
        with contextlib.redirect_stderr(audit):
            status, body = BROKER.handle(raw, config, runner, NOW)
        return status, body, audit.getvalue()

    def test_logs_runs_one_bounded_journal_query(self) -> None:
        runner = Recorder(b"SECRET-LOG-PAYLOAD\n")
        status, body, audit = self.run_handle(
            "logs nginx.service --since 2h --lines 20", runner
        )
        self.assertEqual(status, 0)
        self.assertEqual(body, b"SECRET-LOG-PAYLOAD\n")
        self.assertEqual(
            runner.calls,
            [
                [
                    "journalctl",
                    "--no-pager",
                    "--quiet",
                    "--output=short-iso",
                    "--unit=nginx.service",
                    f"--since=@{int(NOW) - 7200}",
                    "--lines=20",
                ]
            ],
        )
        self.assertEqual(runner.inputs, [None])
        self.assertEqual(
            audit,
            f"agent-observe audit target=amos1-agent-observe key={KEY} "
            "verb=logs unit=nginx.service result=allow\n",
        )
        self.assertNotIn("SECRET-LOG-PAYLOAD", audit)

    def test_failed_runs_fixed_failed_units_command(self) -> None:
        runner = Recorder(b"failed.service\n")
        status, body, audit = self.run_handle("failed", runner)
        self.assertEqual(status, 0)
        self.assertEqual(body, b"failed.service\n")
        self.assertEqual(
            runner.calls,
            [
                [
                    "systemctl",
                    "list-units",
                    "--state=failed",
                    "--no-legend",
                    "--no-pager",
                ]
            ],
        )
        self.assertIn(f"key={KEY} verb=failed unit=- result=allow", audit)

    def test_status_uses_fixed_properties(self) -> None:
        runner = Recorder()
        status, _body, _audit = self.run_handle("status llama-cpp.service", runner)
        self.assertEqual(status, 0)
        (call,) = runner.calls
        self.assertEqual(call[:3], ["systemctl", "show", "--no-pager"])
        self.assertEqual(call[3], "--property=" + ",".join(BROKER.STATUS_PROPERTIES))
        self.assertTrue(call[3].startswith("--property=Id,"))
        self.assertEqual(call[-2:], ["--", "llama-cpp.service"])

    def test_status_allows_withheld_unit(self) -> None:
        runner = Recorder()
        status, _body, audit = self.run_handle("status caddy.service", runner)
        self.assertEqual(status, 0)
        self.assertEqual(runner.calls[0][-1], "caddy.service")
        self.assertIn("verb=status unit=caddy.service result=allow", audit)

    def test_history_query_fixed_endpoint_and_literal(self) -> None:
        runner = Recorder(b'{"_msg":"SECRET-LOG-PAYLOAD"}\n')
        status, body, audit = self.run_handle(
            "history nginx.service --since 2h --lines 50 --match connection refused",
            runner,
        )
        self.assertEqual(status, 0)
        self.assertEqual(body, b'{"_msg":"SECRET-LOG-PAYLOAD"}\n')
        self.assertEqual(
            runner.calls,
            [
                [
                    "curl",
                    "-q",
                    "--silent",
                    "--show-error",
                    "--fail-with-body",
                    "--max-time",
                    "20",
                    "--get",
                    "--proto",
                    "=http",
                    "--data-urlencode",
                    'query=_time:7200s unit:="nginx.service" "connection refused"',
                    "--data-urlencode",
                    "limit=50",
                    "http://127.0.0.1:9428/select/logsql/query",
                ]
            ],
        )
        self.assertEqual(runner.inputs, [None])
        self.assertIn(
            f"agent-observe audit target=amos1-agent-observe key={KEY} "
            "verb=history unit=nginx.service result=allow\n",
            audit,
        )
        self.assertNotIn("connection", audit)
        self.assertNotIn("SECRET-LOG-PAYLOAD", audit)

    def test_history_without_literal_uses_defaults(self) -> None:
        runner = Recorder()
        status, _body, _audit = self.run_handle("history nginx.service", runner)
        self.assertEqual(status, 0)
        call = runner.calls[0]
        self.assertIn('query=_time:3600s unit:="nginx.service"', call)
        self.assertIn("limit=200", call)
        self.assertEqual(call[-1], "http://127.0.0.1:9428/select/logsql/query")

    def test_history_exact_filter_keeps_similarly_named_units_apart(self) -> None:
        config = {
            **CONFIG,
            "withheld_units": ["caddy.service", "podman-omada.service"],
        }
        runner = Recorder()
        status, _body, audit = self.run_handle(
            "history omada.service", runner, config=config
        )
        self.assertEqual(status, 0)
        self.assertEqual(
            [arg for arg in runner.calls[0] if arg.startswith("query=")],
            ['query=_time:3600s unit:="omada.service"'],
        )
        joined = " ".join(runner.calls[0])
        self.assertIn('unit:="omada.service"', joined)
        self.assertNotIn('unit:"omada.service"', joined)
        self.assertIn("unit=omada.service result=allow", audit)

        denied = Recorder()
        status, _body, audit = self.run_handle(
            "history podman-omada.service", denied, config=config
        )
        self.assertEqual(status, 2)
        self.assertEqual(denied.calls, [])
        self.assertIn("result=deny", audit)

    def test_metrics_passes_stdin_query_without_auditing_it(self) -> None:
        query = 'up{job="node"}\n'
        runner = Recorder(b'{"status":"success"}\n')
        status, body, audit = self.run_handle(
            "metrics --since 30m --step 30s",
            runner,
            input_value=query,
        )
        self.assertEqual(status, 0)
        self.assertEqual(body, b'{"status":"success"}\n')
        self.assertEqual(
            runner.calls,
            [
                [
                    "curl",
                    "-q",
                    "--silent",
                    "--show-error",
                    "--fail-with-body",
                    "--max-time",
                    "20",
                    "--get",
                    "--proto",
                    "=http",
                    "--data-urlencode",
                    "query@-",
                    "--data-urlencode",
                    f"start={int(NOW) - 1800}",
                    "--data-urlencode",
                    f"end={int(NOW)}",
                    "--data-urlencode",
                    "step=30",
                    "http://127.0.0.1:8428/api/v1/query_range",
                ]
            ],
        )
        self.assertEqual(runner.inputs, [query.encode()])
        self.assertEqual(
            audit,
            f"agent-observe audit target=amos1-agent-observe key={KEY} "
            "verb=metrics unit=- result=allow\n",
        )
        self.assertNotIn("up{", audit)
        self.assertNotIn("node", audit)

    def test_metrics_defaults(self) -> None:
        runner = Recorder()
        status, _body, _audit = self.run_handle("metrics", runner, input_value="up\n")
        self.assertEqual(status, 0)
        call = runner.calls[0]
        self.assertIn(f"start={int(NOW) - 3600}", call)
        self.assertIn("step=60", call)
        self.assertIn("query@-", call)

    def test_denied_requests_run_nothing_and_are_audited(self) -> None:
        cases = (
            None,
            "bash -c id",
            "logs caddy",
            "logs caddy.service",
            "logs system.slice",
            "history caddy",
            "history service",
            "history filterlog",
            "history caddy.service",
            "status nginx.service --full",
            "logs nginx.service --lines 9999",
            "metrics --since 46d",
            "failed",
        )
        for command in cases:
            with self.subTest(command=command):
                runner = Recorder()
                input_value = "up\n" if command == "failed" else MISSING
                status, body, audit = self.run_handle(
                    command, runner, input_value=input_value
                )
                self.assertEqual(status, 2)
                self.assertEqual(runner.calls, [])
                self.assertTrue(body.startswith(b"agent-observe: "))
                self.assertIn(f"key={KEY}", audit)
                self.assertIn("result=deny", audit)
                self.assertNotIn("SECRET", audit)

    def test_metrics_rejects_bad_queries_before_running_curl(self) -> None:
        for value, message in (
            (MISSING, "needs a PromQL query"),
            ("", "empty"),
            ("up\x00", "control character"),
            ("x" * (BROKER.MAX_INPUT_BYTES + 1), "at most 8192 bytes"),
        ):
            with self.subTest(value=repr(value)[:40]):
                runner = Recorder()
                status, body, audit = self.run_handle(
                    "metrics",
                    runner,
                    input_value=value,
                )
                self.assertEqual(status, 2)
                self.assertEqual(runner.calls, [])
                self.assertIn(message.encode(), body)
                self.assertIn("result=deny", audit)
                self.assertIn(f"key={KEY}", audit)

    def test_malformed_request_audited_unknown(self) -> None:
        for raw in (
            b"not json",
            b"[]",
            b'{"command": 5}',
            b'{"command": "failed", "input": 5}',
            b'{"command": "failed", "auth_info": 5}',
            b"\xff",
        ):
            with self.subTest(raw=raw):
                audit = io.StringIO()
                runner = Recorder()
                with contextlib.redirect_stderr(audit):
                    status, body = BROKER.handle(raw, CONFIG, runner, NOW)
                self.assertEqual(status, 2)
                self.assertEqual(body, b"malformed broker request\n")
                self.assertIn(
                    "agent-observe audit target=amos1-agent-observe "
                    "key=unknown verb=? unit=- result=deny",
                    audit.getvalue(),
                )
                self.assertEqual(runner.calls, [])

    def test_large_command_is_denied_before_running(self) -> None:
        runner = Recorder()
        status, _body, audit = self.run_handle("logs " + "a" * 1100, runner)
        self.assertEqual(status, 2)
        self.assertEqual(runner.calls, [])
        self.assertIn("result=deny", audit)


class SystemTest(unittest.TestCase):
    def test_read_system_dedupes_devices_and_parses_generation(self) -> None:
        devices = {"/": 1, "/nix": 1, "/var": 2, "/boot": 3}
        sizes = {
            "/": (1000, 400, 300, 4096),
            "/var": (2000, 1500, 1400, 4096),
            "/boot": (500, 250, 200, 4096),
        }

        def fake_stat(path: str) -> SimpleNamespace:
            return SimpleNamespace(st_dev=devices[path])

        def fake_statvfs(path: str) -> SimpleNamespace:
            blocks, free, avail, frsize = sizes[path]
            return SimpleNamespace(
                f_blocks=blocks,
                f_bfree=free,
                f_bavail=avail,
                f_frsize=frsize,
            )

        def fake_readlink(path: str) -> str:
            if path == "/run/current-system":
                return "/nix/store/abc-nixos-system-hpp-1"
            if path == "/nix/var/nix/profiles/system":
                return "system-123-link"
            raise OSError(path)

        calls: list[int] = []

        def fake_clock(clock_id: int) -> float:
            calls.append(clock_id)
            return 1234.9

        with mock.patch.object(BROKER.time, "CLOCK_BOOTTIME", 7, create=True):
            info = BROKER.read_system(
                readlink=fake_readlink,
                stat=fake_stat,
                statvfs=fake_statvfs,
                clock_gettime=fake_clock,
            )
        self.assertEqual(calls, [7])
        self.assertEqual(
            info,
            {
                "system": "/nix/store/abc-nixos-system-hpp-1",
                "generation": 123,
                "uptime_seconds": 1234,
                "filesystems": [
                    {
                        "mountpoint": "/",
                        "total_bytes": 1000 * 4096,
                        "used_bytes": 600 * 4096,
                        "available_bytes": 300 * 4096,
                    },
                    {
                        "mountpoint": "/var",
                        "total_bytes": 2000 * 4096,
                        "used_bytes": 500 * 4096,
                        "available_bytes": 1400 * 4096,
                    },
                    {
                        "mountpoint": "/boot",
                        "total_bytes": 500 * 4096,
                        "used_bytes": 250 * 4096,
                        "available_bytes": 200 * 4096,
                    },
                ],
            },
        )

    def test_system_request_returns_json_without_subprocess(self) -> None:
        runner = Recorder()
        message = {"command": "system", "auth_info": AUTH_INFO}
        audit = io.StringIO()
        with (
            mock.patch.object(
                BROKER, "read_system", return_value={"system": "/nix/store/x"}
            ),
            contextlib.redirect_stderr(audit),
        ):
            status, body = BROKER.handle(
                json.dumps(message).encode(), CONFIG, runner, NOW
            )
        self.assertEqual(status, 0)
        self.assertEqual(json.loads(body), {"system": "/nix/store/x"})
        self.assertEqual(runner.calls, [])
        self.assertIn("verb=system unit=- result=allow", audit.getvalue())

    def test_system_request_with_real_reader_defaults(self) -> None:
        runner = Recorder()
        message = {"command": "system", "auth_info": AUTH_INFO}
        audit = io.StringIO()
        with contextlib.redirect_stderr(audit):
            status, body = BROKER.handle(
                json.dumps(message).encode(), CONFIG, runner, NOW
            )
        self.assertEqual(status, 0)
        payload = json.loads(body)
        for field in ("system", "generation", "uptime_seconds", "filesystems"):
            self.assertIn(field, payload)
        self.assertIsInstance(payload["filesystems"], list)
        if payload["uptime_seconds"] is not None:
            self.assertIsInstance(payload["uptime_seconds"], int)
        self.assertEqual(runner.calls, [])
        self.assertIn("verb=system unit=- result=allow", audit.getvalue())


class FramingTest(unittest.TestCase):
    def test_read_request_bounds(self) -> None:
        self.assertEqual(
            BROKER.read_request(io.BytesIO(b'{"command":"failed"}\n')),
            b'{"command":"failed"}',
        )
        with self.assertRaises(ValueError):
            BROKER.read_request(io.BytesIO(b"x" * (BROKER.MAX_REQUEST_BYTES + 1)))

    @unittest.skipUnless(hasattr(socket, "SO_PEERCRED"), "needs SO_PEERCRED")
    def test_peer_uid(self) -> None:
        left, right = socket.socketpair()
        try:
            self.assertEqual(BROKER.peer_uid(left), os.getuid())
        finally:
            left.close()
            right.close()


if __name__ == "__main__":
    unittest.main(verbosity=1)
