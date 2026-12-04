#!/usr/bin/env python3
"""Unit tests for scripts/llm-agent-eval.py (#613).

Synthetic tasks and a fake pi only: the real tasks are private, and no model
is called. The fake reads a one-word instruction from the prompt, so each test
controls what the "agent" does.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    "llm_agent_eval", Path(__file__).with_name("llm-agent-eval.py")
)
lae = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(lae)

FAKE_PI = textwrap.dedent(
    """\
    import json, os, sys, time
    if sys.argv[1:] == ["--version"]:
        print("9.9.9-fake"); sys.exit(0)
    argv = sys.argv[1:]
    model = argv[argv.index("--model") + 1]
    prompt = argv[argv.index("--") + 1].strip()
    def emit(ev):
        print(json.dumps(ev), flush=True)
    emit({"type": "session", "version": 3, "id": "x", "cwd": os.getcwd()})
    if prompt == "BROKEN":
        print("connection refused", file=sys.stderr); sys.exit(1)
    if prompt == "UNREACHABLE":
        # What pi 1.6 does when the endpoint is down: retries, error replies, exit 0.
        for _ in range(3):
            err = {"role": "assistant", "stopReason": "error", "errorMessage": "Connection error."}
            emit({"type": "message_end", "message": err})
        sys.exit(0)
    emit({"type": "message_update", "assistantMessageEvent": {"type": "text_delta"}})
    emit({"type": "tool_execution_end", "toolName": "bash", "isError": False})
    if prompt.startswith("WRITE "):
        # WRITE <file>=<text>, where {model} becomes the model name
        name, text = prompt[6:].split("=", 1)
        os.makedirs(os.path.dirname(name) or ".", exist_ok=True)
        open(name, "w").write(text.replace("{model}", model) + "\\n")
    elif prompt == "COMMIT":
        import subprocess
        open("done.txt", "w").write("x\\n")
        g = ["git", "-c", "user.name=a", "-c", "user.email=a@b"]
        subprocess.run(g + ["add", "-A"], check=True)
        subprocess.run(g + ["commit", "-qm", "agent"], check=True)
    elif prompt == "SLEEP":
        open("started", "w").write("")
        time.sleep(60)
    elif prompt == "ENV":
        agent = os.environ["PI_CODING_AGENT_DIR"]
        key = os.path.join(agent, "api-key")
        seen = {
            "env": dict(os.environ),
            "models": json.load(open(os.path.join(agent, "models.json"))),
            "key": open(key).read(),
            "key_mode": os.stat(key).st_mode & 0o777,
        }
        open("env.json", "w").write(json.dumps(seen))
    usage = {"input": 100, "output": 7}
    emit({"type": "message_end", "message": {"role": "assistant", "usage": usage, "stopReason": "stop"}})
    emit({"type": "turn_end"})
    """
)

TARGETS = json.dumps(
    {"targets": {"code": {"contextTokens": 4096}, "text": {"contextTokens": 8192}}}
)


def write_task(fixtures: Path, tid: str, commit: str, prompt: str, test: str, **meta):
    d = fixtures / "coding" / tid
    d.mkdir(parents=True, exist_ok=True)
    fields = {"aliases": ["code"], "difficulty": "trivial", **meta}
    toml = "".join(f"{k} = {json.dumps(v)}\n" for k, v in fields.items())
    (d / "meta.toml").write_text(f'{toml}\n[seed]\ncommit = "{commit}"\n')
    (d / "prompt.md").write_text(prompt + "\n")
    (d / "test.sh").write_text(test + "\n")
    return d


class AgentEvalTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.repo = self.tmp / "repo"
        self.repo.mkdir()
        (self.repo / "README").write_text("base\n")
        lae.git(self.repo, "init", "-q", "-b", "main")
        lae.git(self.repo, "add", "-A")
        lae.git(self.repo, "commit", "-q", "-m", "seed")
        self.commit = lae.git(self.repo, "rev-parse", "HEAD", text=True).stdout.strip()
        # A later commit the agent must never see.
        (self.repo / "FUTURE").write_text("the answer\n")
        lae.git(self.repo, "add", "-A")
        lae.git(self.repo, "commit", "-q", "-m", "future")
        self.fixtures = self.tmp / "fixtures"
        self.pi = self.tmp / "pi"
        self.pi.write_text(f"#!{sys.executable}\n" + FAKE_PI)
        self.pi.chmod(0o755)
        self.work = self.tmp / "work"
        self.resolved = {"code": "org/coder:Q4", "code-next": "org/next:Q4"}
        self._orig = lae.resolve_model
        lae.resolve_model = lambda endpoint, key, model: self.resolved.get(model)

    def tearDown(self):
        lae.resolve_model = self._orig
        subprocess.run(["rm", "-rf", str(self.tmp)], check=False)

    def run_eval(self, *extra: str) -> tuple[int, str]:
        argv = [
            "run", "--fixtures", str(self.fixtures), "--repo", str(self.repo),
            "--alias", "code", "--pi", str(self.pi), "--work", str(self.work),
            "--endpoint", "http://127.0.0.1:1", "--host", "terra", *extra,
        ]  # fmt: skip
        if "--resume" not in extra:
            argv += ["--targets", TARGETS]
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            rc = lae.main(argv)
        return rc, out.getvalue()

    def only_run(self) -> Path:
        (run,) = (self.fixtures / "results" / "agent").iterdir()
        return run

    def test_grader_decides_and_cells_are_isolated(self):
        write_task(
            self.fixtures, "answer", self.commit, "WRITE out/answer.txt={model}",
            '[ "$(cat out/answer.txt)" = code-next ] && [ ! -e FUTURE ]',
        )  # fmt: skip
        rc, _ = self.run_eval(
            "--model", "code-next", "--model", "code", "--trials", "2"
        )
        self.assertEqual(rc, 0)
        run = self.only_run()
        res = lae.read_results(run)
        self.assertEqual(len(res), 4)
        status = {k: v["status"] for k, v in res.items()}
        self.assertEqual(status["answer/code-next/t1"], "pass")
        self.assertEqual(status["answer/code/t2"], "fail")
        rec = res["answer/code-next/t1"]
        self.assertEqual(
            (rec["turns"], rec["tool_calls"], rec["output_tokens"]), (1, 1, 7)
        )
        self.assertEqual((rec["files_changed"], rec["lines_added"]), (1, 1))
        cell = run / "cells" / "answer" / "code-next" / "t1"
        # A new file is in the saved patch, and per-token deltas are not in the trace.
        self.assertIn("out/answer.txt", (cell / "diff.patch").read_text())
        self.assertNotIn("message_update", (cell / "trace.jsonl").read_text())
        meta = json.loads((run / "run.json").read_text())
        self.assertEqual(meta["resolved"], self.resolved)
        self.assertEqual(meta["pi_version"], "9.9.9-fake")
        self.assertEqual(meta["context_tokens"], 4096)
        self.assertIn("finished", meta)
        # Workspaces are scratch: gone once the run ends.
        self.assertFalse(Path(meta["work_dir"]).exists())
        report = (run / "report.md").read_text()
        self.assertIn("| answer | trivial | 2/2 | 0/2 |", report)

    def test_agent_environment_is_scrubbed(self):
        write_task(self.fixtures, "env", self.commit, "ENV", "true")
        os.environ["GH_TOKEN"] = "gh-secret"
        os.environ["LLAMA_API_KEY"] = "llama-secret"
        try:
            self.run_eval("--keep-workspaces")
        finally:
            del os.environ["GH_TOKEN"], os.environ["LLAMA_API_KEY"]
        meta = json.loads((self.only_run() / "run.json").read_text())
        work = Path(meta["work_dir"])
        seen = json.loads((work / "env" / "code" / "t1" / "env.json").read_text())
        self.assertNotIn("GH_TOKEN", seen["env"])
        self.assertNotIn("LLAMA_API_KEY", seen["env"])
        provider = seen["models"]["providers"][lae.PROVIDER]
        self.assertTrue(provider["apiKey"].startswith("!cat "))
        self.assertEqual(provider["models"][0]["contextWindow"], 4096)
        self.assertEqual((seen["key"], seen["key_mode"]), ("llama-secret", 0o600))
        # The kept workspace stays; the key does not outlive the run.
        self.assertTrue((work / "env" / "code" / "t1").is_dir())
        self.assertFalse((work / "pi-agent").exists())

    def test_timeout_kills_the_agent_and_still_grades(self):
        write_task(
            self.fixtures, "slow", self.commit, "SLEEP", "[ -e started ]", timeout=2
        )
        self.run_eval()
        (rec,) = lae.read_results(self.only_run()).values()
        self.assertTrue(rec["timed_out"])
        self.assertLess(rec["agent_s"], 30)
        # Work done before the deadline counts: the grader saw `started`.
        self.assertEqual(rec["status"], "pass")

    def test_harness_failure_is_an_error_not_a_fail(self):
        write_task(self.fixtures, "broken", self.commit, "BROKEN", "false")
        write_task(self.fixtures, "down", self.commit, "UNREACHABLE", "false")
        self.run_eval()
        res = lae.read_results(self.only_run())
        self.assertEqual(res["broken/code/t1"]["status"], "error")
        down = res["down/code/t1"]
        self.assertEqual((down["status"], down["agent_exit"]), ("error", 0))
        self.assertEqual(down["provider_error"], "Connection error.")
        report = (self.only_run() / "report.md").read_text()
        self.assertIn("| broken | trivial | 0/0 (1 err) |", report)

    def test_resume_runs_only_unfinished_cells(self):
        write_task(self.fixtures, "a", self.commit, "WRITE x=1", "true")
        write_task(self.fixtures, "b", self.commit, "WRITE x=1", "true")
        self.run_eval("--trials", "2")
        run = self.only_run()
        lines = (run / "results.jsonl").read_text().splitlines()
        # Simulate an interrupt after the first cell, with an error cell too.
        first = json.loads(lines[0])
        err = json.loads(lines[1]) | {"status": "error"}
        (run / "results.jsonl").write_text(
            json.dumps(first) + "\n" + json.dumps(err) + "\n"
        )
        rc, out = self.run_eval("--resume", str(run))
        self.assertEqual(rc, 0)
        self.assertIn("1/4 cells done", out)
        res = lae.read_results(run)
        self.assertEqual(len(res), 4)
        self.assertTrue(all(r["status"] == "pass" for r in res.values()))
        # The first cell was not re-run; the error cell was.
        rows = (run / "results.jsonl").read_text().splitlines()
        self.assertEqual(len(rows), 5)

    def test_resume_refuses_a_changed_task_or_moved_alias(self):
        d = write_task(self.fixtures, "a", self.commit, "WRITE x=1", "true")
        self.run_eval()
        run = self.only_run()
        (d / "test.sh").write_text("false\n")
        with self.assertRaisesRegex(SystemExit, "changed since this run started"):
            self.run_eval("--resume", str(run))
        (d / "test.sh").write_text("true\n")
        self.resolved["code"] = "org/other:Q8"
        with self.assertRaisesRegex(SystemExit, "now resolves to"):
            self.run_eval("--resume", str(run))

    def test_task_selection(self):
        write_task(self.fixtures, "code-only", self.commit, "x", "true")
        write_task(
            self.fixtures, "text-only", self.commit, "x", "true", aliases=["text"]
        )
        write_task(self.fixtures, "old", self.commit, "x", "true", retired="2026-01-01")
        ids = [t["id"] for t in lae.load_tasks(self.fixtures, "code", [])]
        self.assertEqual(ids, ["code-only"])
        # Naming a task runs it whatever its alias or retirement.
        ids = [
            t["id"] for t in lae.load_tasks(self.fixtures, "code", ["old", "text-only"])
        ]
        self.assertEqual(ids, ["old", "text-only"])
        with self.assertRaisesRegex(SystemExit, "unknown"):
            lae.load_tasks(self.fixtures, "code", ["nope"])

    def test_unroutable_model_stops_before_any_cell(self):
        write_task(self.fixtures, "a", self.commit, "WRITE x=1", "true")
        with self.assertRaisesRegex(SystemExit, "not routable"):
            self.run_eval("--model", "missing")
        self.assertFalse((self.fixtures / "results").exists())

    def test_committed_work_is_still_in_the_patch(self):
        write_task(self.fixtures, "c", self.commit, "COMMIT", "[ -e done.txt ]")
        self.run_eval()
        (rec,) = lae.read_results(self.only_run()).values()
        self.assertEqual((rec["status"], rec["files_changed"]), ("pass", 1))
        patch = (
            self.only_run() / "cells" / "c" / "code" / "t1" / "diff.patch"
        ).read_text()
        self.assertIn("done.txt", patch)

    def test_validate_wants_seed_fail_and_reference_pass(self):
        reference = lae.git(self.repo, "rev-parse", "HEAD", text=True).stdout.strip()
        good = "[ -e FUTURE ]"
        write_task(self.fixtures, "good", self.commit, "x", good)
        write_task(self.fixtures, "free", self.commit, "x", "true")
        write_task(self.fixtures, "nope", self.commit, "x", "false")
        write_task(self.fixtures, "unpinned", self.commit, "x", good)
        for tid in ("good", "free", "nope"):
            meta = self.fixtures / "coding" / tid / "meta.toml"
            meta.write_text(meta.read_text() + f'reference = "{reference}"\n')
        argv = ["validate", "--fixtures", str(self.fixtures), "--repo", str(self.repo),
                "--work", str(self.work)]  # fmt: skip
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(lae.main(argv + ["--task", "good"]), 0)
            self.assertEqual(lae.main(argv), 1)
        lines = out.getvalue()
        self.assertIn("good: seed fail, reference pass", lines)
        self.assertIn("free: seed pass (want fail", lines)
        self.assertIn("nope: seed fail, reference fail (want pass", lines)
        self.assertIn("unpinned: no seed.reference", lines)


class RenderTest(unittest.TestCase):
    def test_side_by_side_runs_and_differing_task_sets(self):
        def run(started, tasks, models):
            return {
                "host": "terra", "alias": "code", "started": started, "trials": 1,
                "models": models, "resolved": {m: m for m in models},
                "tasks": [{"id": t, "difficulty": "easy"} for t in tasks],
            }  # fmt: skip

        def rec(task, model, status):
            return {
                "task": task, "model": model, "trial": 1, "status": status,
                "agent_s": 60, "timed_out": False, "turns": 3, "output_tokens": 10,
            }  # fmt: skip

        a = (
            run("A", ["t1", "t2"], ["code"]),
            {"t1/code/t1": rec("t1", "code", "pass")},
        )
        b = (run("B", ["t1"], ["code"]), {"t1/code/t1": rec("t1", "code", "fail")})
        out = lae.render([a, b])
        self.assertIn("Task sets differ", out)
        self.assertIn("| t1 | easy | 1/1 | 0/1 |", out)
        self.assertIn("| t2 | easy | 0/0 (1 not run) | — |", out)
        self.assertIn("| `code` A | 1.0 min | 0 | 3 | 10 |", out)


if __name__ == "__main__":
    unittest.main()
