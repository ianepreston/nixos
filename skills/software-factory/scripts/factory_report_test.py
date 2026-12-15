#!/usr/bin/env python3
"""Offline checks for factory_report.py, run through its CLI."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CLI = Path(__file__).with_name("factory_report.py")

IMPLEMENT = """Done; edits left uncommitted.

FACTORY-REPORT
role: implement
head: none
pr: none
checks: python3 scripts/factory_report_test.py => exit 0
checks: git diff --check => exit 0
checks: nix build .#checks.x86_64-linux.software-factory => deferred: build slot held
verdict: n/a
still-running: none
blockers: none
END-FACTORY-REPORT
"""


def block(**overrides):
    fields = {
        "role": "review",
        "head": "0123abc",
        "pr": "https://github.com/ianepreston/nixos/pull/1",
        "checks": "none",
        "verdict": "APPROVE",
        "still-running": "none",
        "blockers": "none",
        **overrides,
    }
    lines = [f"{key}: {value}" for key, value in fields.items() if value is not None]
    return "\n".join(["FACTORY-REPORT", *lines, "END-FACTORY-REPORT"]) + "\n"


class FactoryReportTests(unittest.TestCase):
    def call(self, text, ok=True, via_file=False):
        with tempfile.TemporaryDirectory() as directory:
            args = [sys.executable, str(CLI)]
            stdin = text
            if via_file:
                path = Path(directory) / "message.txt"
                path.write_text(text)
                args.append(str(path))
                stdin = None
            process = subprocess.run(
                args, input=stdin, capture_output=True, text=True, check=False
            )
        if ok:
            self.assertEqual(process.returncode, 0, process.stderr)
            return json.loads(process.stdout)
        self.assertEqual(process.returncode, 1, process.stdout)
        self.assertEqual(process.stdout, "")
        return process.stderr

    def test_valid_block_prints_task_data(self):
        self.assertEqual(
            self.call(IMPLEMENT, via_file=True),
            {
                "report_implement": {
                    "role": "implement",
                    "head": None,
                    "pr": None,
                    "checks": [
                        {
                            "command": "python3 scripts/factory_report_test.py",
                            "exit": 0,
                        },
                        {"command": "git diff --check", "exit": 0},
                        {
                            "command": "nix build .#checks.x86_64-linux.software-factory",
                            "deferred": "build slot held",
                        },
                    ],
                    "verdict": "n/a",
                    "still_running": None,
                    "blockers": None,
                }
            },
        )

    def test_last_block_wins_and_tolerates_indent_and_fences(self):
        quoted = block(verdict="REQUEST_CHANGES")
        last = "```\n" + "".join(f"  {line}\n" for line in block().splitlines()) + "```"
        report = self.call(f"Packet format:\n{quoted}\nFinal:\n{last}")["report_review"]
        self.assertEqual(report["verdict"], "APPROVE")
        self.assertEqual(report["checks"], [])
        self.assertEqual(report["head"], "0123abc")

    def test_missing_block(self):
        error = self.call("Pushed. Now update the PR body.\n", ok=False)
        self.assertIn("no FACTORY-REPORT block", error)

    def test_truncated_block(self):
        truncated = IMPLEMENT.split("still-running")[0]
        self.assertIn("truncated", self.call(truncated, ok=False))
        # An earlier complete block does not rescue a truncated final one.
        self.assertIn("truncated", self.call(block() + truncated, ok=False))

    def test_text_after_end_line(self):
        pending = block() + "Started another long check; result pending.\n"
        self.assertIn("does not end the turn", self.call(pending, ok=False))
        # Only blank lines and a closing fence may follow.
        self.assertEqual(
            self.call("```\n" + block() + "```\n\n")["report_review"]["verdict"],
            "APPROVE",
        )

    def test_invalid_fields(self):
        cases = {
            "verdict must be one of": block(verdict="LGTM"),
            "a review reports APPROVE": block(verdict="n/a"),
            "role must be one of": block(role="deploy"),
            "head must be": block(head="HEAD~1"),
            "reviewed revision": block(head="none"),
            "pr must be": block(pr="#12"),
            "checks lines read": block(checks="task check passed"),
            "missing field(s): blockers": block(blockers=None),
            "unknown field": block(notes="extra"),
        }
        for expected, text in cases.items():
            with self.subTest(expected):
                self.assertIn(expected, self.call(text, ok=False))


if __name__ == "__main__":
    unittest.main()
