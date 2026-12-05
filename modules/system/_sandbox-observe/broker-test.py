"""Dependency-free tests for the sandbox SSH observation broker."""

from __future__ import annotations

import base64
import contextlib
import importlib.util
import io
import json
import struct
import sys
import unittest
from pathlib import Path

BROKER_PATH = Path(sys.argv.pop(1)).resolve()
SPEC = importlib.util.spec_from_file_location("sandbox_observe_broker", BROKER_PATH)
assert SPEC and SPEC.loader
BROKER = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = BROKER
SPEC.loader.exec_module(BROKER)

UNITS = ["llama-cpp.service", "nixos-upgrade.service"]
CONFIG = {"account": "sandbox-observe", "target": "amos1-observe", "units": UNITS}
NOW = 1_800_000_000.0


def ssh_string(value: bytes) -> bytes:
    return struct.pack(">I", len(value)) + value


def certificate_line(serial: int, key_id: str) -> str:
    blob = (
        ssh_string(b"ssh-ed25519-cert-v01@openssh.com")
        + ssh_string(b"n" * 32)
        + ssh_string(b"k" * 32)
        + struct.pack(">QI", serial, 1)
        + ssh_string(key_id.encode())
        + ssh_string(b"")
    )
    return (
        "publickey ssh-ed25519-cert-v01@openssh.com " + base64.b64encode(blob).decode()
    )


class Recorder:
    def __init__(self, output: bytes = b"out\n", code: int = 0) -> None:
        self.calls: list[list[str]] = []
        self.output = output
        self.code = code

    def __call__(self, argv: list[str]) -> tuple[int, bytes]:
        self.calls.append(argv)
        return self.code, self.output


class ParseTest(unittest.TestCase):
    def test_allowed_grammar(self) -> None:
        self.assertEqual(BROKER.parse_request("units", UNITS), BROKER.Request("units"))
        self.assertEqual(
            BROKER.parse_request("observe units", UNITS), BROKER.Request("units")
        )
        self.assertEqual(
            BROKER.parse_request("status llama-cpp.service", UNITS),
            BROKER.Request("status", "llama-cpp.service"),
        )
        self.assertEqual(
            BROKER.parse_request("observe logs nixos-upgrade.service", UNITS),
            BROKER.Request("logs", "nixos-upgrade.service", 3600, 200),
        )
        self.assertEqual(
            BROKER.parse_request(
                "logs llama-cpp.service --lines 50 --since 90m", UNITS
            ),
            BROKER.Request("logs", "llama-cpp.service", 5400, 50),
        )
        self.assertEqual(
            BROKER.parse_request(
                "logs llama-cpp.service --since 24h --lines 1000", UNITS
            ),
            BROKER.Request("logs", "llama-cpp.service", 86400, 1000),
        )

    def test_rejections(self) -> None:
        cases = {
            None: "interactive shell",
            "": "usage",
            "observe": "usage",
            "bash -c id": "unknown command",
            "sudo -n true": "unknown command",
            "nixos-rebuild switch": "unknown command",
            "systemctl restart llama-cpp.service": "unknown command",
            "podman restart x": "unknown command",
            "restart llama-cpp.service": "unknown command",
            "internal-sftp": "unknown command",
            "scp -t /tmp": "character outside",
            "scp -t tmp": "unknown command",
            "show llama-cpp.service": "unknown command",
            "cat llama-cpp.service": "unknown command",
            "journalctl -u llama-cpp.service": "unknown command",
            "units extra": "no arguments",
            "status": "needs a unit",
            "status caddy.service": "not published",
            "status llama-cpp": "not published",
            "status llama-cpp.service --full": "only a unit",
            "logs llama-cpp*": "character outside",
            "logs llama-cpp.service; id": "character outside",
            "logs $(id)": "character outside",
            "logs ../../etc/shadow": "character outside",
            "logs FOO=bar": "character outside",
            "logs llama-cpp.service --follow": "unsupported",
            "logs llama-cpp.service -f": "unsupported",
            "logs llama-cpp.service --since": "needs a value",
            "logs llama-cpp.service --since 25h": "at most 24h",
            "logs llama-cpp.service --since 0m": "takes <N>s",
            "logs llama-cpp.service --since 1d": "takes <N>s",
            "logs llama-cpp.service --since -1h": "takes <N>s",
            "logs llama-cpp.service --lines 1001": "at most 1000",
            "logs llama-cpp.service --lines 0": "positive integer",
            "logs llama-cpp.service --lines 5 --lines 6": "repeated",
            "logs llama-cpp.service --grep x": "unsupported",
            "logs llama-cpp.service --output=json": "character outside",
            "x" * 2000: "too long",
        }
        for command, message in cases.items():
            with self.subTest(command=command):
                with self.assertRaises(BROKER.Denied) as raised:
                    BROKER.parse_request(command, UNITS)
                self.assertIn(message, str(raised.exception))


class CertificateTest(unittest.TestCase):
    def test_serial_and_key_id(self) -> None:
        info = "publickey ssh-ed25519 AAAA\n" + certificate_line(
            123456789, "coding-sandbox:coding-sandbox-x-0123:amos1-observe"
        )
        self.assertEqual(
            BROKER.certificate_identity(info),
            {
                "serial": "123456789",
                "key_id": "coding-sandbox:coding-sandbox-x-0123:amos1-observe",
            },
        )

    def test_unparseable_is_unknown(self) -> None:
        for info in ("", "publickey ssh-ed25519-cert-v01@openssh.com !!!", "password"):
            with self.subTest(info=info):
                self.assertEqual(
                    BROKER.certificate_identity(info),
                    {"serial": "unknown", "key_id": "unknown"},
                )
        hostile = certificate_line(7, "id with spaces; rm")
        self.assertEqual(BROKER.certificate_identity(hostile)["key_id"], "?")


class HandleTest(unittest.TestCase):
    def run_handle(
        self, command: str | None, runner: Recorder, auth_info: str = ""
    ) -> tuple[int, bytes, str]:
        raw = json.dumps({"command": command, "auth_info": auth_info}).encode()
        audit = io.StringIO()
        with contextlib.redirect_stderr(audit):
            status, body = BROKER.handle(raw, CONFIG, runner, NOW)
        return status, body, audit.getvalue()

    def test_logs_runs_one_bounded_journal_query(self) -> None:
        runner = Recorder(b"SECRET-LOG-PAYLOAD\n")
        status, body, audit = self.run_handle(
            "logs llama-cpp.service --since 2h --lines 20",
            runner,
            certificate_line(42, "coding-sandbox:x:amos1-observe"),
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
                    "--unit=llama-cpp.service",
                    f"--since=@{int(NOW) - 7200}",
                    "--lines=20",
                ]
            ],
        )
        self.assertEqual(
            audit,
            "sandbox-observe audit target=amos1-observe serial=42 key_id=coding-sandbox:x:amos1-observe"
            " verb=logs unit=llama-cpp.service result=allow\n",
        )
        self.assertNotIn("SECRET-LOG-PAYLOAD", audit)

    def test_status_uses_fixed_properties(self) -> None:
        runner = Recorder()
        status, _body, _audit = self.run_handle("status nixos-upgrade.service", runner)
        self.assertEqual(status, 0)
        (call,) = runner.calls
        self.assertEqual(call[:3], ["systemctl", "show", "--no-pager"])
        self.assertTrue(call[3].startswith("--property=Id,"))
        self.assertEqual(call[-2:], ["--", "nixos-upgrade.service"])

    def test_units_lists_only_the_allowlist(self) -> None:
        runner = Recorder(b"active\nrunning\n")
        status, body, _audit = self.run_handle("units", runner)
        self.assertEqual(status, 0)
        self.assertEqual(
            body,
            b"llama-cpp.service active running\nnixos-upgrade.service active running\n",
        )
        self.assertEqual([call[-1] for call in runner.calls], UNITS)

    def test_denied_requests_run_nothing_and_are_audited(self) -> None:
        for command in (
            None,
            "bash -c id",
            "status caddy.service",
            "logs llama-cpp.service --lines 9999",
        ):
            with self.subTest(command=command):
                runner = Recorder()
                status, body, audit = self.run_handle(command, runner)
                self.assertEqual(status, 2)
                self.assertEqual(runner.calls, [])
                self.assertTrue(body.startswith(b"sandbox-observe: "))
                self.assertIn("result=deny", audit)
                self.assertNotIn(";", audit)

    def test_malformed_request(self) -> None:
        audit = io.StringIO()
        runner = Recorder()
        with contextlib.redirect_stderr(audit):
            for raw in (b"not json", b"[]", b'{"command": 5}', b"\xff"):
                status, _body = BROKER.handle(raw, CONFIG, runner, NOW)
                self.assertEqual(status, 2)
        self.assertEqual(runner.calls, [])


if __name__ == "__main__":
    unittest.main(verbosity=1)
