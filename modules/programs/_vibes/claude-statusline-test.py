#!/usr/bin/env python3
"""Offline fixtures for claude-statusline.sh: both windows, one, none and merge."""

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("claude-statusline.sh")
SCRIPT_BIN = os.environ.get("SCRIPT_BIN")


class StatusLineTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.cwd = self.root / "repo"
        self.cwd.mkdir()
        self.state = self.root / "state"
        self.state.mkdir()
        self.prom = self.state / "claude-usage.prom"

    def payload(self, rate_limits=None, include_rate_limits=True):
        data = {
            "model": {"display_name": "Opus"},
            "workspace": {"current_dir": str(self.cwd)},
            "cost": {"total_cost_usd": 1.5},
            "context_window": {
                "used_percentage": 12.7,
                "context_window_size": 200000,
                "current_usage": {"input_tokens": 1000},
            },
        }
        if include_rate_limits:
            data["rate_limits"] = rate_limits
        return data

    def run_script(self, payload, state=None):
        env = os.environ.copy()
        env["CLAUDE_USAGE_DIR"] = str(state or self.state)
        cmd = [SCRIPT_BIN] if SCRIPT_BIN else ["bash", "-euo", "pipefail", str(SCRIPT)]
        return subprocess.run(
            cmd,
            input=json.dumps(payload),
            text=True,
            capture_output=True,
            env=env,
            check=False,
            timeout=60,
        )

    def read_metrics(self):
        metrics = {}
        for line in self.prom.read_text().splitlines():
            if line and not line.startswith("#"):
                key, value = line.split(" ", 1)
                metrics[key] = value
        return metrics

    def test_both_windows_print_and_publish(self):
        result = self.run_script(
            self.payload(
                {
                    "five_hour": {"used_percentage": 42.6, "resets_at": 1700000000},
                    "seven_day": {"used_percentage": 17, "resets_at": 1700500000},
                }
            )
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout,
            "Opus | repo | ctx 12% (1k/200k) | $1.50 | 5h 42% 7d 17%",
        )
        self.assertEqual(
            set(self.read_metrics()),
            {
                'claude_usage_percent{window="five_hour"}',
                'claude_usage_percent{window="seven_day"}',
                'claude_usage_resets_at_seconds{window="five_hour"}',
                'claude_usage_resets_at_seconds{window="seven_day"}',
                "claude_usage_updated_timestamp_seconds",
            },
        )
        metrics = self.read_metrics()
        self.assertEqual(metrics['claude_usage_percent{window="five_hour"}'], "42.6")
        self.assertEqual(metrics['claude_usage_percent{window="seven_day"}'], "17")
        self.assertEqual(
            metrics['claude_usage_resets_at_seconds{window="five_hour"}'],
            "1700000000",
        )
        self.assertEqual(
            metrics['claude_usage_resets_at_seconds{window="seven_day"}'],
            "1700500000",
        )
        self.assertGreater(int(metrics["claude_usage_updated_timestamp_seconds"]), 0)
        self.assertEqual(stat.S_IMODE(self.prom.stat().st_mode), 0o644)
        self.assertEqual(
            sorted(path.name for path in self.state.iterdir()),
            [".claude-usage.lock", "claude-usage.prom"],
        )

    def test_one_window_prints_and_publishes_only_that_window(self):
        result = self.run_script(
            self.payload(
                {"seven_day": {"used_percentage": 8.9, "resets_at": 1700600000}}
            )
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout,
            "Opus | repo | ctx 12% (1k/200k) | $1.50 | 7d 8%",
        )
        self.assertEqual(
            set(self.read_metrics()),
            {
                'claude_usage_percent{window="seven_day"}',
                'claude_usage_resets_at_seconds{window="seven_day"}',
                "claude_usage_updated_timestamp_seconds",
            },
        )

    def test_no_rate_limits_prints_without_publishing(self):
        for payload in (
            self.payload(include_rate_limits=False),
            self.payload(None),
        ):
            with self.subTest(payload=payload.get("rate_limits")):
                result = self.run_script(payload)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(
                    result.stdout,
                    "Opus | repo | ctx 12% (1k/200k) | $1.50",
                )
                self.assertFalse(self.prom.exists())

    def test_older_values_keep_later_reset_and_higher_same_reset(self):
        self.prom.write_text(
            "# existing\n"
            'claude_usage_percent{window="five_hour"} 50\n'
            'claude_usage_resets_at_seconds{window="five_hour"} 2000\n'
            'claude_usage_percent{window="seven_day"} 20\n'
            'claude_usage_resets_at_seconds{window="seven_day"} 3000\n'
            "claude_usage_updated_timestamp_seconds 1000\n"
        )
        result = self.run_script(
            self.payload(
                {
                    "five_hour": {"used_percentage": 90, "resets_at": 1500},
                    "seven_day": {"used_percentage": 10, "resets_at": 3000},
                }
            )
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("| 5h 90% 7d 10%", result.stdout)
        self.assertEqual(
            self.prom.read_text().splitlines()[1:],
            [
                'claude_usage_percent{window="five_hour"} 50',
                'claude_usage_resets_at_seconds{window="five_hour"} 2000',
                'claude_usage_percent{window="seven_day"} 20',
                'claude_usage_resets_at_seconds{window="seven_day"} 3000',
                "claude_usage_updated_timestamp_seconds 1000",
            ],
        )

        result = self.run_script(
            self.payload(
                {
                    "five_hour": {"used_percentage": 5, "resets_at": 2500},
                    "seven_day": {"used_percentage": 25, "resets_at": 3000},
                }
            )
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        metrics = self.read_metrics()
        self.assertEqual(metrics['claude_usage_percent{window="five_hour"}'], "5")
        self.assertEqual(
            metrics['claude_usage_resets_at_seconds{window="five_hour"}'], "2500"
        )
        self.assertEqual(metrics['claude_usage_percent{window="seven_day"}'], "25")
        self.assertEqual(
            metrics['claude_usage_resets_at_seconds{window="seven_day"}'], "3000"
        )
        self.assertNotEqual(metrics["claude_usage_updated_timestamp_seconds"], "1000")

    def test_concurrent_renders_keep_highest_same_reset_value(self):
        cmd = [SCRIPT_BIN] if SCRIPT_BIN else ["bash", "-euo", "pipefail", str(SCRIPT)]
        env = os.environ.copy()
        env["CLAUDE_USAGE_DIR"] = str(self.state)
        procs = []
        for i in range(1, 25):
            payload = self.payload(
                {
                    "five_hour": {"used_percentage": i, "resets_at": 5000},
                    "seven_day": {"used_percentage": i * 2, "resets_at": 9000},
                }
            )
            proc = subprocess.Popen(
                cmd,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                env=env,
            )
            proc.stdin.write(json.dumps(payload))
            proc.stdin.close()
            procs.append(proc)
        for proc in procs:
            proc.wait(timeout=60)
            self.assertEqual(proc.returncode, 0, proc.stderr.read())
        metrics = self.read_metrics()
        self.assertEqual(metrics['claude_usage_percent{window="five_hour"}'], "24")
        self.assertEqual(metrics['claude_usage_percent{window="seven_day"}'], "48")
        self.assertEqual(
            metrics['claude_usage_resets_at_seconds{window="five_hour"}'], "5000"
        )
        self.assertEqual(
            metrics['claude_usage_resets_at_seconds{window="seven_day"}'], "9000"
        )
        self.assertEqual(
            sorted(path.name for path in self.state.iterdir()),
            [".claude-usage.lock", "claude-usage.prom"],
        )

    def test_missing_directory_or_failed_write_never_breaks_status_line(self):
        result = self.run_script(
            self.payload({"five_hour": {"used_percentage": 10, "resets_at": 1000}}),
            state=self.root / "missing",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("| 5h 10%", result.stdout)
        self.assertFalse((self.root / "missing").exists())

        # A directory where the lock file belongs makes the write fail.
        (self.state / ".claude-usage.lock").mkdir()
        result = self.run_script(
            self.payload({"five_hour": {"used_percentage": 10, "resets_at": 1000}})
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("| 5h 10%", result.stdout)
        self.assertFalse(self.prom.exists())


if __name__ == "__main__":
    unittest.main()
