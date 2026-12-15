#!/usr/bin/env python3
"""Behavioral checks using disposable repositories; no network or host access.

`gh` (and, for the `show` check, `git`) are stubs on PATH that log their calls;
the `gh` stub answers from a JSON fixture of PRs.
"""

import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest import mock

CLI = Path(__file__).with_name("factory.py")
sys.path.insert(0, str(CLI.parent))
import factory

GH_STUB = """
import json, os, sys
with open(os.environ["STUB_LOG"], "a") as log:
    log.write(json.dumps(["gh", *sys.argv[1:]]) + "\\n")
prs = json.load(open(os.environ["STUB_PRS"]))
args = sys.argv[1:]
if args[:2] == ["pr", "view"] and args[2] in prs["view"]:
    print(json.dumps(prs["view"][args[2]]))
elif args[:2] == ["pr", "list"] and "--head" in args:
    print(json.dumps(prs["list"].get(args[args.index("--head") + 1], [])))
else:
    sys.exit("gh stub: no pull request for " + " ".join(args))
"""
GIT_STUB = """
import json, os, sys
with open(os.environ["STUB_LOG"], "a") as log:
    log.write(json.dumps(["git", *sys.argv[1:]]) + "\\n")
os.execv(os.environ["REAL_GIT"], ["git", *sys.argv[1:]])
"""


def pull(number, state, branch, head, at="2026-12-01T00:00:00Z"):
    return {
        "number": number,
        "url": f"https://github.com/ianepreston/nixos/pull/{number}",
        "state": state,
        "mergedAt": at if state == "MERGED" else None,
        "closedAt": None if state == "OPEN" else at,
        "headRefOid": head * 40,
        "headRefName": branch,
        "isCrossRepository": False,
    }


class FactoryTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.repo = self.root / "repo with spaces"
        subprocess.run(
            ["git", "init", "--quiet", str(self.repo)], check=True, capture_output=True
        )
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        gh = bin_dir / "gh"
        gh.write_text(f"#!{sys.executable}\n{GH_STUB}")
        gh.chmod(0o755)
        self.log = self.root / "stub.log"
        self.prs = self.root / "prs.json"
        self.prs.write_text(json.dumps({"view": {}, "list": {}}))
        self.env = {
            **os.environ,
            "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            "STUB_LOG": str(self.log),
            "STUB_PRS": str(self.prs),
            "REAL_GIT": shutil.which("git"),
        }

    def call(self, *args, owner="supervisor-a", repo=None, ok=True):
        process = subprocess.run(
            [
                sys.executable,
                str(CLI),
                "--repo",
                str(repo or self.repo),
                *(("--owner", owner) if owner else ()),
                *args,
            ],
            check=False,
            capture_output=True,
            text=True,
            env=self.env,
        )
        if ok:
            self.assertEqual(process.returncode, 0, process.stderr)
            return json.loads(process.stdout)
        self.assertNotEqual(process.returncode, 0, process.stdout)
        return process.stderr

    def task(self, issue, status, data):
        path = self.root / f"task-{issue}.json"
        path.write_text(json.dumps(data))
        self.call("task", str(issue), "--status", status, "--data-file", str(path))

    def calls(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def database_bytes(self):
        return Path(self.call("show")["database"]).read_bytes()

    def commit(self, repo):
        subprocess.run(
            [
                "git",
                "-C",
                str(repo),
                "-c",
                "core.hooksPath=/dev/null",
                "-c",
                "user.name=fixture",
                "-c",
                "user.email=fixture@example.invalid",
                "-c",
                "commit.gpgsign=false",
                "commit",
                "--allow-empty",
                "-m",
                "fixture",
            ],
            check=True,
            capture_output=True,
        )

    def prepare(self, *issues, active=2):
        self.call("init", "--max-active", str(active))
        for issue in issues:
            self.call("task", str(issue), "--status", "ready")
            self.call("claim", f"issue:{issue}")

    def test_show_does_not_initialize(self):
        state = self.call("show")
        self.assertIsNone(state["supervisor"])
        self.assertFalse(Path(state["database"]).exists())

    def test_owner_takeover_preserves_work_and_rejects_stale_writer(self):
        self.prepare(1)
        self.call("claim", "worker:one", "--issue", "1")
        self.call("claim", "validation", "--issue", "1")
        self.call("init", owner="other", ok=False)
        self.call("takeover", "--previous-owner", "wrong", owner="new", ok=False)
        state = self.call("takeover", "--previous-owner", "supervisor-a", owner="new")
        self.assertEqual(len(state["claims"]), 3)
        self.call("release", "validation", ok=False)
        self.call("release", "validation", owner="new")

    def test_issue_and_worker_caps_rollback_failed_claims(self):
        self.prepare(1, active=1)
        self.call("task", "2")
        self.call("claim", "issue:2", ok=False)
        self.call("claim", "worker:a", "--issue", "1")
        self.call("claim", "worker:b", "--issue", "1")
        self.call("claim", "worker:c", "--issue", "1", ok=False)
        state = self.call("show")
        self.assertEqual(
            {claim["resource"] for claim in state["claims"]},
            {"issue:1", "worker:a", "worker:b"},
        )
        self.call("limits", "--max-active", "2", "--max-workers", "1", ok=False)
        self.call("limits", "--max-active", "2", "--max-workers", "2")
        self.call("claim", "issue:2")

    def test_resources_need_issue_and_prevent_premature_release(self):
        self.call("init")
        self.call("task", "1")
        self.call("claim", "build", "--issue", "1", ok=False)
        self.call("claim", "issue:1")
        self.call("claim", "build", "--issue", "1")
        self.call("claim", "build", "--issue", "1", ok=False)
        self.call("release", "issue:1", ok=False)
        self.call("release", "build")
        self.call("release", "issue:1")

    def test_issue_claim_records_missing_task_as_queued(self):
        self.call("init")
        self.call("claim", "worker:x", "--issue", "999", ok=False)
        self.call("claim", "build", "--issue", "999", ok=False)
        self.assertEqual(self.call("show")["tasks"], [])
        state = self.call("claim", "issue:999")
        self.assertEqual(
            state["tasks"], [{"issue": 999, "status": "queued", "data": {}}]
        )
        self.assertTrue(state["events"][-1]["data"]["created_task"])
        self.call("release", "issue:999")
        # The worker claim still needs the issue claim, task or no task.
        self.call("claim", "worker:x", "--issue", "999", ok=False)
        # A claim refused by the cap leaves no task behind.
        self.call("claim", "issue:999")
        self.call("claim", "issue:1000", ok=False)
        self.assertEqual([t["issue"] for t in self.call("show")["tasks"]], [999])

    def test_show_brief_lists_claims_and_live_task_lines_only(self):
        self.prepare(1, 2)
        self.call("claim", "worker:impl-1", "--issue", "1")
        blob = "x" * 5000
        self.task(
            1,
            "reviewing",
            {
                "packet": {"scope": blob},
                "pr": {"url": "https://github.com/ianepreston/nixos/pull/11"},
                "children": {
                    "impl-1": {"state": "done", "log": blob},
                    "review-1": {"state": "running"},
                    "legacy": "plain string",
                },
            },
        )
        self.task(2, "implementing", {"packet": {"scope": blob}})
        self.task(3, "merged", {"packet": {"scope": blob}})
        brief = self.call("show", "--brief")
        self.assertEqual(
            brief["supervisor"],
            {"owner": "supervisor-a", "max_active": 2, "max_workers": 2},
        )
        self.assertEqual(
            brief["claims"],
            [
                {"resource": "issue:1", "issue": 1},
                {"resource": "issue:2", "issue": 2},
                {"resource": "worker:impl-1", "issue": 1},
            ],
        )
        self.assertEqual(
            brief["tasks"],
            [
                (
                    "1 reviewing https://github.com/ianepreston/nixos/pull/11 "
                    "impl-1=done,review-1=running,legacy=unstructured"
                ),
                "2 implementing - -",
            ],
        )
        self.assertEqual(len(brief["events"]), 5)
        self.assertEqual(brief["events"][-1]["issue"], 3)
        self.assertEqual(brief["events"][-1]["status"], "merged")
        text = json.dumps(brief)
        self.assertNotIn(blob, text)
        self.assertNotIn('"data"', text)
        # The default snapshot keeps every task with its metadata.
        full = self.call("show")
        self.assertEqual(len(full["tasks"]), 3)
        self.assertIn(blob, json.dumps(full))
        # Mutations take the same flag.
        echoed = self.call("release", "worker:impl-1", "--brief")
        self.assertNotIn(blob, json.dumps(echoed))
        self.assertEqual(len(echoed["claims"]), 2)

    def test_validation_is_exclusive_even_across_supervisor_restart(self):
        self.prepare(1, 2)
        self.call("claim", "validation", "--issue", "1")
        self.call("claim", "validation", "--issue", "1", ok=False)
        self.call("claim", "validation", "--issue", "2", ok=False)
        state = self.call("show")
        self.assertIn({"resource": "validation", "issue": 1}, state["claims"])
        self.call("release", "validation")
        self.call("claim", "validation", "--issue", "2")

    def test_concurrent_claims_have_one_winner(self):
        self.prepare(1, 2)

        def reserve(issue):
            return subprocess.run(
                [
                    sys.executable,
                    str(CLI),
                    "--repo",
                    str(self.repo),
                    "--owner",
                    "supervisor-a",
                    "claim",
                    "validation",
                    "--issue",
                    str(issue),
                ],
                check=False,
                capture_output=True,
            ).returncode

        with ThreadPoolExecutor(max_workers=2) as pool:
            self.assertEqual(sorted(pool.map(reserve, (1, 2))), [0, 1])
        self.assertEqual(
            sum(c["resource"] == "validation" for c in self.call("show")["claims"]),
            1,
        )

    def test_task_metadata_and_waiting_condition_survive_updates(self):
        self.prepare(1)
        data = self.root / "packet.json"
        data.write_text(json.dumps({"packet": {"scope": "fixture"}}))
        self.call("task", "1", "--status", "implementing", "--data-file", str(data))
        data.write_text(json.dumps({"waiting": {"resume": "operator confirms login"}}))
        state = self.call(
            "task", "1", "--status", "awaiting_manual", "--data-file", str(data)
        )
        task = state["tasks"][0]
        self.assertEqual(task["data"]["packet"]["scope"], "fixture")
        self.assertEqual(task["data"]["waiting"]["resume"], "operator confirms login")
        self.assertEqual(len(state["events"]), 5)
        data.write_text("[]")
        self.call("task", "1", "--data-file", str(data), ok=False)
        self.assertEqual(self.call("show")["tasks"][0], task)

    def test_batch_order_and_authority_survive_takeover(self):
        self.call("init")
        plan = self.root / "plan.json"
        plan.write_text(json.dumps({"issues": [2, 1], "authority": "no host changes"}))
        self.call("plan", "--data-file", str(plan))
        state = self.call("takeover", "--previous-owner", "supervisor-a", owner="new")
        self.assertEqual(state["supervisor"]["data"]["issues"], [2, 1])
        self.assertEqual(state["supervisor"]["data"]["authority"], "no host changes")

    def test_incompatible_schema_fails_clearly_and_preserves_state(self):
        path = Path(self.call("show")["database"])
        path.parent.mkdir(parents=True)
        with sqlite3.connect(path) as db:
            db.execute("CREATE TABLE supervisor (owner TEXT)")
            db.execute("INSERT INTO supervisor VALUES ('old-owner')")
        error = self.call("show", ok=False)
        self.assertIn("unsupported state schema", error)
        self.assertNotIn("Traceback", error)
        self.call("init", ok=False)
        with sqlite3.connect(path) as db:
            self.assertEqual(
                db.execute("SELECT * FROM supervisor").fetchall(), [("old-owner",)]
            )

    def test_linked_worktree_shares_database_and_caps(self):
        self.commit(self.repo)
        worktree = self.root / "linked worktree"
        subprocess.run(
            ["git", "-C", str(self.repo), "worktree", "add", "--detach", str(worktree)],
            check=True,
            capture_output=True,
        )
        self.prepare(1, active=1)
        state = self.call("show", repo=worktree)
        self.assertEqual(state["database"], self.call("show")["database"])
        self.call("task", "2", repo=worktree)
        self.call("claim", "issue:2", repo=worktree, ok=False)

    def test_show_runs_only_git_rev_parse(self):
        git = self.root / "bin" / "git"
        git.write_text(f"#!{sys.executable}\n{GIT_STUB}")
        git.chmod(0o755)
        self.call("show")
        self.prepare(1)
        self.log.unlink()
        self.call("show")
        calls = self.calls()
        self.assertTrue(calls)
        for argv in calls:
            self.assertEqual(argv[:2], ["git", "-C"], argv)
            self.assertEqual(argv[3], "rev-parse", argv)

    def merged_fixture(self):
        """The six ready_to_merge tasks whose PRs merged without reconciliation."""
        self.call("init", "--max-active", "2")
        # issue: (PR, branch, recorded head, final head, children)
        recorded = {
            778: (1135, "feat/778-radar", "a", "b", {"implement-778-a": "running"}),
            1120: (1125, "fix/1120-reboot", "c", "c", {"implement-1120-a": "running"}),
            1122: (1126, "fix/1122-recovery", None, "d", {}),
            1130: (
                1134,
                "feat/1130-options",
                "e",
                "e",
                {"implement-1130-a": "running"},
            ),
        }
        prs = {"view": {}, "list": {}}
        for issue, (number, branch, head, final, children) in recorded.items():
            merged = pull(number, "MERGED", branch, final)
            prs["view"][merged["url"]] = merged
            pr = {"url": merged["url"]}
            if head:
                pr["head"] = head * 40
            self.task(
                issue,
                "ready_to_merge",
                {
                    "packet": {"branch": branch},
                    "pr": pr,
                    "children": {
                        name: {"session": name, "state": state}
                        for name, state in children.items()
                    },
                },
            )
        # No pr.url recorded: found through packet.branch.
        for issue, number, branch, child in (
            (1164, 1172, "chore/1164-ruff-defaults", "review-1164-a"),
            (1170, 1171, "fix/1170-darwin-channel", "review-1170-a"),
        ):
            prs["list"][branch] = [pull(number, "MERGED", branch, "f")]
            self.task(
                issue,
                "ready_to_merge",
                {
                    "packet": {"branch": branch},
                    "children": {child: {"state": "done", "outcome": "APPROVE"}},
                },
            )
            self.call("claim", f"issue:{issue}")
        self.prs.write_text(json.dumps(prs))

    def test_reconcile_dry_run_changes_nothing(self):
        self.merged_fixture()
        before = self.database_bytes()
        report = self.call("reconcile", owner=None)
        self.assertEqual(self.database_bytes(), before)
        self.assertFalse(report["apply"])
        self.assertEqual(
            {task["issue"]: task["action"] for task in report["tasks"]},
            dict.fromkeys((778, 1120, 1122, 1130, 1164, 1170), "merged"),
        )
        self.assertEqual(len(report["claims"]), 2)
        self.assertTrue(any(argv[:2] == ["gh", "pr"] for argv in self.calls()))

    def test_reconcile_apply_settles_issue_table_fixture(self):
        self.merged_fixture()
        self.call("reconcile", "--apply", owner="intruder", ok=False)
        report = self.call("reconcile", "--apply")
        by_issue = {task["issue"]: task for task in report["tasks"]}
        self.assertEqual(report["claims"], [])
        self.assertEqual(
            by_issue[778]["head_changed"], {"recorded": "a" * 40, "final": "b" * 40}
        )
        self.assertNotIn("head_changed", by_issue[1120])
        self.assertNotIn("head_changed", by_issue[1122])
        self.assertEqual(by_issue[1164]["source"], "packet.branch")
        self.assertEqual(by_issue[1164]["release"], ["issue:1164"])
        self.assertEqual(by_issue[1170]["release"], ["issue:1170"])
        self.assertEqual(by_issue[1170]["unresolved"], [])
        state = self.call("show")
        tasks = {task["issue"]: task for task in state["tasks"]}
        self.assertEqual({task["status"] for task in tasks.values()}, {"merged"})
        self.assertEqual(state["claims"], [])
        self.assertEqual(
            tasks[1164]["data"]["pr"]["url"],
            "https://github.com/ianepreston/nixos/pull/1172",
        )
        self.assertEqual(tasks[1164]["data"]["pr"]["merged_at"], "2026-12-01T00:00:00Z")
        self.assertEqual(tasks[778]["data"]["pr"]["head"], "a" * 40)
        self.assertEqual(tasks[778]["data"]["pr"]["final_head"], "b" * 40)
        child = tasks[778]["data"]["children"]["implement-778-a"]
        self.assertEqual(child["state"], "stopped-unverified")
        self.assertEqual(child["state_before_reconcile"], "running")
        self.assertEqual(
            tasks[1164]["data"]["children"]["review-1164-a"]["state"], "done"
        )
        self.assertEqual(state["events"][-1]["command"], "reconcile")
        # A second pass finds nothing left to settle.
        before = self.database_bytes()
        self.assertEqual(self.call("reconcile", owner=None)["tasks"], [])
        self.assertEqual(self.database_bytes(), before)

    def test_reconcile_leaves_open_work_and_obsoletes_closed_unmerged(self):
        self.prepare(1, 2)
        self.call("claim", "worker:impl-1", "--issue", "1")
        self.call("claim", "worker:impl-2", "--issue", "2")
        self.call("task", "3", "--status", "queued")
        self.call("task", "4", "--status", "reviewing")
        self.call("task", "5", "--status", "reviewing")
        open_pr = pull(11, "OPEN", "feat/1-open", "1")
        self.task(1, "reviewing", {"pr": {"url": open_pr["url"]}})
        self.task(2, "reviewing", {"packet": {"branch": "fix/2-closed"}})
        self.task(4, "reviewing", {"packet": {"branch": "fix/4-retry"}})
        self.task(5, "reviewing", {"pr": {"url": pull(15, "OPEN", "x", "5")["url"]}})
        self.prs.write_text(
            json.dumps(
                {
                    "view": {open_pr["url"]: open_pr},
                    "list": {
                        "fix/2-closed": [pull(12, "CLOSED", "fix/2-closed", "2")],
                        "fix/4-retry": [
                            pull(13, "CLOSED", "fix/4-retry", "3"),
                            pull(14, "OPEN", "fix/4-retry", "4"),
                        ],
                    },
                }
            )
        )
        before = self.call("show")
        report = self.call("reconcile", "--apply")
        by_issue = {task["issue"]: task for task in report["tasks"]}
        self.assertIsNone(by_issue[1]["action"])
        self.assertEqual(by_issue[2]["action"], "obsolete")
        self.assertIn("no pr.url or packet.branch", by_issue[3]["reason"])
        self.assertIsNone(by_issue[4]["action"])
        self.assertEqual(by_issue[4]["pr"]["number"], 14)
        self.assertIn("no pull request", by_issue[5]["error"])
        after = self.call("show")
        old = {task["issue"]: task for task in before["tasks"]}
        new = {task["issue"]: task for task in after["tasks"]}
        for issue in (1, 3, 4, 5):
            self.assertEqual(new[issue], old[issue])
        self.assertEqual(new[2]["status"], "obsolete")
        self.assertEqual(new[2]["data"]["pr"]["state"], "CLOSED")
        self.assertEqual(by_issue[2]["release"], [])
        self.assertEqual(by_issue[2]["unresolved"], ["worker:impl-2"])
        self.assertEqual(
            {claim["resource"] for claim in after["claims"]},
            {"issue:1", "worker:impl-1", "issue:2", "worker:impl-2"},
        )
        # One lookup each for issues 1, 2, 4 and 5; none for issue 3.
        self.assertEqual(sum(argv[0] == "gh" for argv in self.calls()), 4)

    def test_reconcile_refuses_ambiguous_branch(self):
        self.call("init")
        self.task(6, "ready_to_merge", {"packet": {"branch": "fix/6"}})
        self.prs.write_text(
            json.dumps(
                {
                    "view": {},
                    "list": {
                        "fix/6": [
                            pull(16, "CLOSED", "fix/6", "1"),
                            pull(17, "MERGED", "fix/6", "2"),
                        ]
                    },
                }
            )
        )
        report = self.call("reconcile", "--apply")
        self.assertIsNone(report["tasks"][0]["action"])
        self.assertIn("record pr.url", report["tasks"][0]["reason"])
        self.assertEqual(self.call("show")["tasks"][0]["status"], "ready_to_merge")

    def test_reconcile_reports_merged_worktree_without_removing_it(self):
        self.commit(self.repo)
        worktree = self.root / "feature worktree"
        subprocess.run(
            [
                "git",
                "-C",
                str(self.repo),
                "worktree",
                "add",
                "-b",
                "feat/7-done",
                str(worktree),
            ],
            check=True,
            capture_output=True,
        )
        (worktree / "left-behind.txt").write_text("unpublished")
        self.call("init")
        self.task(7, "ready_to_merge", {"packet": {"branch": "feat/7-done"}})
        self.call("claim", "issue:7")
        self.prs.write_text(
            json.dumps(
                {
                    "view": {},
                    "list": {"feat/7-done": [pull(18, "MERGED", "feat/7-done", "7")]},
                }
            )
        )
        dry = self.call("reconcile", owner=None)
        report = self.call("reconcile", "--apply")
        for result in (dry, report):
            self.assertEqual(len(result["worktrees"]), 1)
            listed = result["worktrees"][0]
            self.assertEqual(listed["issue"], 7)
            self.assertEqual(listed["branch"], "feat/7-done")
            self.assertEqual(listed["changed_paths"], 1)
            self.assertEqual(Path(listed["path"]).resolve(), worktree.resolve())
        self.assertTrue((worktree / "left-behind.txt").exists())
        listing = subprocess.run(
            ["git", "-C", str(self.repo), "worktree", "list"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
        self.assertIn("feat/7-done", listing)
        # Already-terminal tasks keep reporting their worktree on later runs.
        self.assertEqual(len(self.call("reconcile", owner=None)["worktrees"]), 1)

    def merged_task(self, issue, *dependents):
        branch = f"feat/{issue}-done"
        self.call("init")
        self.task(
            issue,
            "ready_to_merge",
            {
                "packet": {"branch": branch},
                "children": {"impl": {"state": "running"}},
            },
        )
        self.call("claim", f"issue:{issue}")
        for resource in dependents:
            self.call("claim", resource, "--issue", str(issue))
        self.prs.write_text(
            json.dumps(
                {"view": {}, "list": {branch: [pull(20, "MERGED", branch, "9")]}}
            )
        )

    def test_reconcile_keeps_unresolved_reservations_of_merged_task(self):
        dependents = ("build", "validation", "worker:impl")
        self.merged_task(9, *dependents)
        report = self.call("reconcile", "--apply")
        task = report["tasks"][0]
        self.assertTrue(task["applied"])
        self.assertEqual(task["release"], [])
        self.assertEqual(task["unresolved"], list(dependents))
        self.assertEqual(
            report["claims"],
            [
                {"resource": r, "issue": 9}
                for r in ("build", "issue:9", "validation", "worker:impl")
            ],
        )
        state = self.call("show")
        self.assertEqual(state["tasks"][0]["status"], "merged")
        self.assertEqual(
            state["tasks"][0]["data"]["children"]["impl"]["state"],
            "stopped-unverified",
        )
        self.assertEqual(
            state["events"][-1]["data"]["applied"][0]["unresolved"], list(dependents)
        )
        # The supervisor releases each after confirming it, then the issue.
        for resource in (*dependents, "issue:9"):
            self.call("release", resource)
        self.assertEqual(self.call("show")["claims"], [])

    def test_reconcile_releases_lone_issue_claim_of_merged_task(self):
        self.merged_task(9)
        report = self.call("reconcile", "--apply")
        self.assertEqual(report["tasks"][0]["release"], ["issue:9"])
        self.assertEqual(report["tasks"][0]["unresolved"], [])
        self.assertEqual(report["claims"], [])

    def test_reconcile_skips_task_whose_claims_changed_between_passes(self):
        self.merged_task(9)
        before = self.call("show")["tasks"]
        worktree_report = factory.worktree_report

        def claim_between_passes(args, tasks):
            # Runs after the read-only pass closes and before the write pass.
            self.call("claim", "build", "--issue", "9")
            return worktree_report(args, tasks)

        args = factory.parser().parse_args(
            [
                "--repo",
                str(self.repo),
                "--owner",
                "supervisor-a",
                "reconcile",
                "--apply",
            ]
        )
        with (
            mock.patch.dict(os.environ, self.env),
            mock.patch.object(factory, "worktree_report", claim_between_passes),
        ):
            report = factory.run(args)
        self.assertIn("claims changed", report["tasks"][0]["skipped"])
        self.assertNotIn("applied", report["tasks"][0])
        state = self.call("show")
        self.assertEqual(state["tasks"], before)
        self.assertEqual(
            {claim["resource"] for claim in state["claims"]}, {"build", "issue:9"}
        )


if __name__ == "__main__":
    unittest.main()
