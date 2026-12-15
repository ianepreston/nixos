#!/usr/bin/env python3
"""Exercise the guard against the current workflow and disposable mutations."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

SCRIPT = Path(__file__).with_name("ci-eval-hosts.py")
WORKFLOW = Path(sys.argv.pop(1) if len(sys.argv) > 1 else ".github/workflows/check.yml")


class CoverageTest(unittest.TestCase):
    def setUp(self):
        self.workflow = yaml.safe_load(WORKFLOW.read_text())
        self.matrix = self.workflow["jobs"]["build"]["strategy"]["matrix"]["host"]
        self.host = self.matrix[0]
        self.steps = self.workflow["jobs"]["flake-check"]["steps"]
        self.eval_step = next(
            step for step in self.steps if "eval-configs" in step.get("run", "")
        )

    def run_guard(self, text):
        with tempfile.TemporaryDirectory() as tmp:
            workflow = Path(tmp) / "check.yml"
            workflow.write_text(text)
            return subprocess.run(
                [sys.executable, SCRIPT, workflow],
                capture_output=True,
                text=True,
                check=False,
            )

    def assert_fails(self, *messages):
        result = self.run_guard(yaml.safe_dump(self.workflow))
        self.assertEqual(result.returncode, 1, result)
        for message in messages:
            self.assertIn(message, result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_current_workflow_passes(self):
        result = self.run_guard(WORKFLOW.read_text())
        self.assertEqual((result.returncode, result.stderr), (0, ""), result)

    def test_host_removed_only_from_matrix(self):
        self.matrix.remove(self.host)
        self.assert_fails(
            self.host, "excluded from eval-configs but missing from build"
        )

    def test_host_removed_only_from_exclusions(self):
        self.eval_step["run"] = self.eval_step["run"].replace(
            f"--exclude-config {self.host}", ""
        )
        self.assert_fails(self.host, "missing from eval-configs --exclude-config")

    def test_missing_matrix(self):
        del self.workflow["jobs"]["build"]["strategy"]["matrix"]["host"]
        self.assert_fails("missing jobs.build.strategy.matrix.host list")

    def test_missing_exclusion_list(self):
        self.eval_step["run"] = "bash ./scripts/flake-checks.sh eval-configs"
        self.assert_fails("missing eval-configs --exclude-config host list")

    def test_missing_eval_command(self):
        self.steps.remove(self.eval_step)
        self.assert_fails("expected exactly one standalone", "eval-configs")

    def test_missing_eval_job(self):
        del self.workflow["jobs"]["flake-check"]
        self.assert_fails("missing jobs.flake-check.steps eval-configs command")

    def test_empty_matrix(self):
        self.matrix.clear()
        self.assert_fails("must be a non-empty host list")

    def test_malformed_exclusion_argument(self):
        self.eval_step["run"] += " --exclude-config"
        self.assert_fails("--exclude-config needs a host argument")

    def test_quoted_arguments_comments_and_line_continuations(self):
        self.eval_step["run"] = (
            "bash ./scripts/flake-checks.sh eval-configs \\\n"
            + " \\\n".join(
                f"--exclude-config '{host}'" for host in reversed(self.matrix)
            )
            + " # ignored --exclude-config other\n"
        )
        result = self.run_guard(yaml.safe_dump(self.workflow))
        self.assertEqual((result.returncode, result.stderr), (0, ""), result)

    def test_invalid_yaml(self):
        result = self.run_guard("jobs: [\n")
        self.assertEqual(result.returncode, 1, result)
        self.assertIn("ci-eval-hosts:", result.stderr)
        self.assertNotIn("Traceback", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
