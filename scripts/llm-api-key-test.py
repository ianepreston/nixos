#!/usr/bin/env python3
"""Checks for scripts/llm-api-key.sh, the operator tasks' API key reader.

Needs Bash 4+, GNU sed and coreutils on PATH (the `llm-api-key` flake check
provides them). `spec` and `read` run against a fake llm-host-attr.sh,
hostname, sudo and ssh in a scratch directory, so no flake is evaluated and
no host is contacted. Set LLM_API_KEY_SCRIPT to test a copy other than the
one beside this file.
"""

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(
    os.environ.get(
        "LLM_API_KEY_SCRIPT", Path(__file__).resolve().parent / "llm-api-key.sh"
    )
)
PRIMARY = "primary-" + "k" * 35
SECONDARY = "sandbox-" + "s" * 35


class ReaderTests(unittest.TestCase):
    """`llm_api_key`, as the remote task bodies call it after `bash -s`."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="llm api key ")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)

    def write(self, name, text):
        path = self.root / name
        path.write_text(text)
        path.chmod(0o600)
        return path

    def call(self, *args):
        body = SCRIPT.read_text() + 'llm_api_key "$@"\n'
        return subprocess.run(
            ["bash", "-s", "--", *map(str, args)],
            input=body,
            capture_output=True,
            text=True,
            check=False,
        )

    def assert_key(self, result, key):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, key + "\n")
        self.assertEqual(result.stderr, "")

    def assert_refused(self, result, *secrets):
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        for secret in secrets:
            self.assertNotIn(secret, result.stderr)

    def test_env_takes_the_primary_key_of_the_list(self):
        path = self.write(
            "llama-cpp.env",
            f"OTHER=x\nLLAMA_API_KEY={PRIMARY},{SECONDARY}\nLLAMA_API_KEY=later\n",
        )
        self.assert_key(self.call(path, "env", "LLAMA_API_KEY"), PRIMARY)

    def test_env_single_key_without_trailing_newline(self):
        path = self.write("single.env", f"LLAMA_API_KEY={PRIMARY}")
        self.assert_key(self.call(path, "env", "LLAMA_API_KEY"), PRIMARY)

    def test_env_needs_the_whole_variable_name(self):
        path = self.write("prefixed.env", f"XLLAMA_API_KEY={PRIMARY}\n")
        self.assert_refused(self.call(path, "env", "LLAMA_API_KEY"), PRIMARY)

    def test_env_rejects_a_variable_name_that_is_a_pattern(self):
        path = self.write("llama-cpp.env", f"LLAMA_API_KEY={PRIMARY}\n")
        for var in ["", "LLAMA.*", "1KEY", "A/B"]:
            with self.subTest(var=var):
                self.assert_refused(self.call(path, "env", var), PRIMARY)

    def test_raw_takes_the_first_line(self):
        path = self.write("api_key", f"{PRIMARY}\n{SECONDARY}\n")
        self.assert_key(self.call(path, "raw", ""), PRIMARY)

    def test_raw_without_trailing_newline(self):
        path = self.write("api_key", PRIMARY)
        self.assert_key(self.call(path, "raw"), PRIMARY)

    def test_empty_file_and_missing_file_fail(self):
        empty = self.write("empty", "")
        self.assert_refused(self.call(empty, "raw"))
        self.assert_refused(self.call(empty, "env", "LLAMA_API_KEY"))
        self.assert_refused(self.call(self.root / "absent", "raw"))

    def test_unknown_format_fails_without_reading(self):
        path = self.write("api_key", PRIMARY + "\n")
        self.assert_refused(self.call(path, "json", "LLAMA_API_KEY"), PRIMARY)

    def test_sourcing_defines_the_function_and_runs_nothing(self):
        path = self.write("api_key", PRIMARY + "\n")
        result = subprocess.run(
            [
                "bash",
                "-c",
                '. "$1"; llm_api_key "$2" raw',
                "bash",
                str(SCRIPT),
                str(path),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assert_key(result, PRIMARY)


class ByteTests(unittest.TestCase):
    """Bytes in and out, so a stray CR or control byte is never normalised away."""

    KEY = PRIMARY.encode()

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="llm api key ")
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name) / "key"

    def call(self, content: bytes, *args):
        self.path.write_bytes(content)
        body = SCRIPT.read_bytes() + b'llm_api_key "$@"\n'
        return subprocess.run(
            ["bash", "-s", "--", str(self.path), *args],
            input=body,
            capture_output=True,
            check=False,
        )

    def assert_key(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, self.KEY + b"\n")
        self.assertEqual(result.stderr, b"")

    def assert_refused(self, result):
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")
        self.assertNotIn(self.KEY, result.stderr)
        self.assertNotIn(b"\r", result.stderr)

    def test_crlf_raw(self):
        self.assert_key(self.call(self.KEY + b"\r\n", "raw"))
        self.assert_key(self.call(self.KEY + b"\r", "raw"))

    def test_crlf_env(self):
        env = ("env", "LLAMA_API_KEY")
        self.assert_key(self.call(b"LLAMA_API_KEY=" + self.KEY + b"\r\n", *env))
        self.assert_key(self.call(b"LLAMA_API_KEY=" + self.KEY + b",other\r\n", *env))

    def test_cr_only_is_missing(self):
        self.assert_refused(self.call(b"\r\n", "raw"))
        self.assert_refused(self.call(b"LLAMA_API_KEY=\r\n", "env", "LLAMA_API_KEY"))

    def test_non_printable_key_refused_without_echo(self):
        for content in [
            self.KEY + b"\r\r\n",
            b"\r" + self.KEY + b"\n",
            self.KEY[:10] + b" " + self.KEY[10:] + b"\n",
            self.KEY + b"\x01\n",
            self.KEY + b"\xc3\xa9\n",
            b"\t" + self.KEY + b"\n",
        ]:
            with self.subTest(content=content):
                self.assert_refused(self.call(content, "raw"))
                self.assert_refused(
                    self.call(b"LLAMA_API_KEY=" + content, "env", "LLAMA_API_KEY")
                )


class CommandTests(unittest.TestCase):
    """`spec` and `read`, run from a copy beside a fake llm-host-attr.sh."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="llm api key ")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        scripts = self.root / "scripts"
        scripts.mkdir()
        self.script = scripts / "llm-api-key.sh"
        shutil.copy(SCRIPT, self.script)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.log = self.root / "calls.log"
        self.key = self.root / "secret key"
        self.key.write_text(PRIMARY + "\n")
        self.operator = {
            "apiKeyFile": str(self.key),
            "apiKeyFormat": "raw",
            "apiKeyEnvVar": None,
            "port": 8080,
        }
        (self.root / "operator.json").write_text(json.dumps(self.operator))
        self.executable(
            scripts / "llm-host-attr.sh",
            f'[ "$2 $3" = "operator --json" ] || exit 9\ncat "{self.root}/operator.json"\n',
        )
        self.executable(self.bin / "hostname", 'echo "$FAKE_HOSTNAME"\n')
        # Both log their argv, which must never carry the key.
        self.executable(
            self.bin / "sudo",
            f'printf "sudo %s\\n" "$*" >> "{self.log}"\n[ "$1" = -- ] && shift\nexec "$@"\n',
        )
        self.executable(
            self.bin / "ssh",
            f'printf "ssh %s\\n" "$*" >> "{self.log}"\nshift\neval "$*"\n',
        )

    @staticmethod
    def executable(path, body):
        # An absolute interpreter: the build sandbox has no /usr/bin/env.
        path.write_text(f"#!{shutil.which('bash')}\nset -euo pipefail\n" + body)
        path.chmod(0o755)

    def run_script(self, *args, hostname="workstation"):
        return subprocess.run(
            ["bash", str(self.script), *args],
            capture_output=True,
            text=True,
            check=False,
            env={
                **os.environ,
                "PATH": f"{self.bin}:{os.environ['PATH']}",
                "FAKE_HOSTNAME": hostname,
            },
        )

    def calls(self):
        return self.log.read_text() if self.log.exists() else ""

    def test_spec_prints_quoted_assignments(self):
        result = self.run_script("spec", "serving-host")
        self.assertEqual(result.returncode, 0, result.stderr)
        values = subprocess.run(
            [
                "bash",
                "-c",
                'eval "$1"; printf "%s|%s|%s" "$key_file" "$key_format" "$key_var"',
                "bash",
                result.stdout,
            ],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        self.assertEqual(values, f"{self.key}|raw|")
        self.assertNotIn(PRIMARY, result.stdout)

    def test_read_on_the_host_uses_sudo(self):
        result = self.run_script("read", "serving-host", hostname="serving-host")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, PRIMARY + "\n")
        self.assertIn("sudo -- bash -s --", self.calls())
        self.assertNotIn("ssh ", self.calls())
        self.assertNotIn(PRIMARY, self.calls())

    def test_read_elsewhere_uses_ssh(self):
        self.operator |= {
            "apiKeyFormat": "env",
            "apiKeyEnvVar": "LLAMA_API_KEY",
        }
        (self.root / "operator.json").write_text(json.dumps(self.operator))
        self.key.write_text(f"LLAMA_API_KEY={PRIMARY},{SECONDARY}\n")
        result = self.run_script("read", "serving-host")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, PRIMARY + "\n")
        self.assertIn("ssh serving-host sudo -- bash -s --", self.calls())
        self.assertNotIn(PRIMARY, self.calls())
        self.assertNotIn(SECONDARY, result.stdout + result.stderr + self.calls())

    def test_read_fails_when_the_file_has_no_key(self):
        self.key.write_text("")
        result = self.run_script("read", "serving-host", hostname="serving-host")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")

    def test_usage(self):
        for args in [(), ("spec",), ("write", "serving-host"), ("read", "a", "b")]:
            with self.subTest(args=args):
                self.assertEqual(self.run_script(*args).returncode, 2)


if __name__ == "__main__":
    unittest.main()
