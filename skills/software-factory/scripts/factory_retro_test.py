#!/usr/bin/env python3
"""Offline retrospective checks against the factory's real commands and schema."""

import io
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from contextlib import closing, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

import factory
import factory_retro as retro
from factory_test import GH_STUB, pull

CLI = Path(__file__).with_name("factory_retro.py")


class FactoryRetroTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.path = self.root / "state with spaces ?#.sqlite3"
        self.command(0, "init", "--max-active", "2")

    def command(self, hour, *argv, data=None):
        args = ["--owner", "fixture-supervisor", *argv]
        if data is not None:
            path = self.root / "task.json"
            path.write_text(json.dumps(data))
            args += ["--data-file", str(path)]
        with mock.patch.object(factory, "database_path", return_value=self.path):
            result = factory.run(factory.parser().parse_args(args))
        with closing(sqlite3.connect(self.path, isolation_level=None)) as db:
            db.execute(
                "UPDATE events SET at = ? WHERE id = (SELECT max(id) FROM events)",
                (f"2026-12-01T{hour:02}:00:00.000Z",),
            )
        return result

    def fixture(self):
        self.command(0, "task", "1", "--status", "ready")
        self.command(
            1,
            "task",
            "1",
            "--status",
            "awaiting_manual",
            data={"review": {"verdict": "REQUEST_CHANGES", "note": "REQUEST_CHANGES"}},
        )
        self.command(2, "task", "2", "--status", "blocked")
        # Same-status metadata updates must not lose or duplicate dwell.
        self.command(3, "task", "1", data={"evidence": "fixture"})
        self.command(
            5,
            "task",
            "1",
            "--status",
            "reviewing",
            data={"review": {"verdict": "REQUEST_CHANGES"}},
        )
        self.command(
            5,
            "task",
            "2",
            "--status",
            "awaiting_manual",
            data={"review": {"verdict": "REQUEST_CHANGES"}},
        )
        self.command(7, "task", "2", "--status", "ready")
        self.command(8, "task", "1", "--status", "blocked")
        self.command(11, "task", "1", "--status", "ready")
        # A claim-created task has no task event from which to infer dwell.
        self.command(11, "claim", "issue:3")

    def test_counts_events_and_dwell_per_issue(self):
        self.fixture()
        with closing(retro.open_database(self.path)) as db:
            measured = retro.metrics(db)
        self.assertEqual(
            {i: m["changes"] for i, m in measured.items()}, {1: 2, 2: 1, 3: 0}
        )
        self.assertEqual(
            dict(measured[1]["hours"]),
            {"ready": 1, "awaiting_manual": 4, "reviewing": 3, "blocked": 3},
        )
        self.assertEqual(
            dict(measured[2]["hours"]), {"blocked": 3, "awaiting_manual": 2}
        )
        self.assertEqual(dict(measured[3]["hours"]), {})

    def test_optional_cutoff_closes_final_intervals(self):
        self.fixture()
        with closing(retro.open_database(self.path)) as db:
            measured = retro.metrics(db, retro.timestamp("2026-12-01T12:00:00Z"))
            self.assertEqual(measured[1]["hours"]["ready"], 2)
            self.assertEqual(measured[2]["hours"]["ready"], 5)
            with self.assertRaisesRegex(
                ValueError, "after every task or reconcile event"
            ):
                retro.metrics(db, retro.timestamp("2026-12-01T10:00:00Z"))
        with self.assertRaisesRegex(ValueError, "timezone"):
            retro.timestamp("2026-12-01T12:00:00")

    def test_reconcile_closes_previous_status_and_starts_merged_interval(self):
        repo = self.root / "repo"
        subprocess.run(
            ["git", "init", "--quiet", str(repo)], check=True, capture_output=True
        )
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        gh = bin_dir / "gh"
        gh.write_text(f"#!{sys.executable}\n{GH_STUB}")
        gh.chmod(0o755)
        pr = pull(11, "MERGED", "fixture/1", "a")
        closed_pr = pull(12, "CLOSED", "fixture/2", "b")
        prs = self.root / "prs.json"
        prs.write_text(
            json.dumps({"view": {p["url"]: p for p in (pr, closed_pr)}, "list": {}})
        )
        self.command(
            1,
            "task",
            "1",
            "--status",
            "ready_to_merge",
            data={"pr": {"url": pr["url"]}},
        )
        self.command(
            0,
            "task",
            "2",
            "--status",
            "ready_to_merge",
            data={"pr": {"url": closed_pr["url"]}},
        )
        with mock.patch.dict(
            os.environ,
            {
                "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
                "STUB_LOG": str(self.root / "stub.log"),
                "STUB_PRS": str(prs),
            },
        ):
            result = self.command(3, "--repo", str(repo), "reconcile", "--apply")
        self.assertEqual(len(result["tasks"]), 2)
        self.assertTrue(all(task["applied"] for task in result["tasks"]))
        with closing(retro.open_database(self.path)) as db:
            measured = retro.metrics(db)
            self.assertEqual(dict(measured[1]["hours"]), {"ready_to_merge": 2})
            measured = retro.metrics(db, retro.timestamp("2026-12-01T06:00:00Z"))
            self.assertEqual(
                dict(measured[1]["hours"]), {"ready_to_merge": 2, "merged": 3}
            )
            self.assertEqual(
                dict(measured[2]["hours"]), {"ready_to_merge": 3, "obsolete": 3}
            )
            with self.assertRaisesRegex(
                ValueError, "after every task or reconcile event"
            ):
                retro.metrics(db, retro.timestamp("2026-12-01T02:00:00Z"))
        with redirect_stdout(io.StringIO()) as output:
            self.assertEqual(
                retro.main(["--db", str(self.path), "--until", "2026-12-01T06:00:00Z"]),
                0,
            )
        self.assertIn("ready_to_merge hours | merged hours", output.getvalue())
        self.assertIn(
            "| 1 | 0 | 0.000 | 0.000 | 2.000 | 3.000 | 0.000 |", output.getvalue()
        )

    def test_connection_rejects_writes_and_report_runs_no_subprocess(self):
        self.fixture()
        before = self.path.read_bytes()
        with (
            mock.patch(
                "subprocess.Popen", side_effect=AssertionError("external action")
            ),
            closing(retro.open_database(self.path)) as db,
        ):
            db.execute("BEGIN")
            output = retro.report(db)
            with self.assertRaisesRegex(sqlite3.OperationalError, "readonly"):
                db.execute("DELETE FROM claims")
        self.assertIn("| 1 | 2 | 4.000 | 3.000 |", output)
        self.assertEqual(self.path.read_bytes(), before)

    def pr_fixture(self):
        url = "https://github.com/ianepreston/nixos/pull/11"
        self.command(
            0, "task", "1", data={"pr": {"url": url}, "packet": {"branch": "other"}}
        )
        self.command(0, "task", "2", data={"packet": {"branch": "fixture/2"}})
        for issue in (1, 2):
            self.command(0, "claim", f"issue:{issue}")
            self.command(0, "claim", f"worker:fixture-{issue}", "--issue", str(issue))
        return [
            {"url": url, "state": "MERGED", "headRefName": "fixture/1"},
            {
                "url": "https://github.com/ianepreston/nixos/pull/12",
                "mergedAt": "2026-12-01T00:00:00Z",
                "headRefName": "fixture/2",
                "isCrossRepository": False,
            },
        ]

    def test_cli_reports_claims_using_saved_pr_dump(self):
        prs = self.pr_fixture()
        path = self.root / "prs.json"
        path.write_text(json.dumps(prs))
        before = self.path.read_bytes()
        process = subprocess.run(
            [sys.executable, str(CLI), "--db", str(self.path), "--prs", str(path)],
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertEqual(process.returncode, 0, process.stderr)
        for issue, pr in zip((1, 2), prs):
            self.assertIn(
                f"| {issue} | worker:fixture-{issue} | {pr['url']} |", process.stdout
            )
        self.assertEqual(self.path.read_bytes(), before)

    def test_claim_matching_excludes_open_ambiguous_and_fork_prs(self):
        prs = self.pr_fixture()
        with closing(retro.open_database(self.path)) as db:
            prs[0]["state"] = "OPEN"
            self.assertEqual({r[0] for r in retro.merged_claims(db, prs)}, {2})
            # A recorded URL prevents falling back to a different PR on the branch.
            prs.append({"url": "different", "state": "MERGED", "headRefName": "other"})
            prs.append({"url": "another", "state": "OPEN", "headRefName": "fixture/2"})
            self.assertEqual(retro.merged_claims(db, prs), [])
            prs.pop()
            prs[1]["isCrossRepository"] = True
            self.assertEqual(retro.merged_claims(db, prs), [])

    def test_missing_database_fails_without_creating_it(self):
        path = self.root / "absent.sqlite3"
        with redirect_stderr(io.StringIO()) as error:
            self.assertEqual(retro.main(["--db", str(path)]), 1)
        self.assertIn("unable to open database", error.getvalue())
        self.assertFalse(path.exists())

    def test_invalid_pr_dump_fails_without_partial_output(self):
        for value in (None, {}, [1]):
            with self.subTest(value=value):
                path = self.root / "prs.json"
                path.write_text(json.dumps(value))
                with (
                    redirect_stderr(io.StringIO()) as error,
                    redirect_stdout(io.StringIO()) as output,
                ):
                    self.assertEqual(
                        retro.main(["--db", str(self.path), "--prs", str(path)]), 1
                    )
                self.assertIn("array of objects", error.getvalue())
                self.assertEqual(output.getvalue(), "")


if __name__ == "__main__":
    unittest.main()
