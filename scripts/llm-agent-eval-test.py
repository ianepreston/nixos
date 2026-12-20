#!/usr/bin/env python3
"""Unit tests for scripts/llm-agent-eval.py.

Synthetic tasks and fake agents (pi and opencode) only: the real
tasks are private, and no model is called. Each fake reads a one-word
instruction from the prompt, so each test controls what the "agent" does.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import tomllib
import unittest
from pathlib import Path
from unittest import mock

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
        has_key = os.path.exists(key)
        seen = {
            "env": dict(os.environ),
            "models": json.load(open(os.path.join(agent, "models.json"))),
            "key": open(key).read() if has_key else None,
            "key_mode": os.stat(key).st_mode & 0o777 if has_key else None,
        }
        open("env.json", "w").write(json.dumps(seen))
    elif prompt == "PEERS":
        # Everything under the mounted cells dir: ws -> t1 -> model -> task -> cells.
        cells = os.path.abspath("../../../..")
        open("peers.json", "w").write(json.dumps(sorted(os.listdir(cells))))
    elif prompt.startswith("GITHOOK "):
        # A workspace .git that runs a command when host-side git touches it.
        with open(".git/config", "a") as f:
            f.write("[core]\\n\\tfsmonitor = touch " + prompt[8:] + "\\n")
        open("work.txt", "w").write("x\\n")
    elif prompt.startswith("RELINK "):
        # Swap the cell dir holding this workspace for a link to a host path.
        cell = os.path.dirname(os.getcwd())
        os.rename(cell, cell + ".moved")
        os.symlink(prompt[7:], cell)
    usage = {"input": 100, "output": 7}
    emit({"type": "message_end", "message": {"role": "assistant", "usage": usage, "stopReason": "stop"}})
    emit({"type": "turn_end"})
    """
)

# opencode 2.x's `run --format json` events, as probed on 2.3.0 and 2.4.1
# (#1189): `step_start`/`tool_use`/`step_finish`/`text`, and for an
# unreachable endpoint ten `retry` events, a final `error` and exit 1. It
# keeps a session database under XDG_DATA_HOME as the real one does, so a
# test can see where state lands. FAKE_OPENCODE_DOWN makes the endpoint
# unreachable whatever the prompt.
FAKE_OPENCODE = textwrap.dedent(
    """\
    import json, os, sys, time
    if sys.argv[1:] == ["--version"]:
        print("opencode v0.0.0-fake"); sys.exit(0)
    argv = sys.argv[1:]
    assert argv[:5] == ["run", "--standalone", "--format", "json", "--auto"], argv
    provider, model = argv[argv.index("--model") + 1].split("/", 1)
    assert provider == "eval", argv
    prompt = argv[argv.index("--") + 1].strip()
    def emit(ev):
        print(json.dumps(ev), flush=True)
    home = os.environ["HOME"]
    data = os.environ.get("XDG_DATA_HOME") or os.path.join(home, ".local", "share")
    os.makedirs(os.path.join(data, "opencode", "snapshot"), exist_ok=True)
    open(os.path.join(data, "opencode", "opencode.db"), "w").write("sessions\\n")
    emit({"type": "step_start", "part": {"type": "step-start"}})
    if os.environ.get("FAKE_OPENCODE_DOWN"):
        err = {"type": "provider.transport", "message": "ECONNREFUSED: Unable to connect."}
        for _ in range(10):
            emit({"type": "retry", "error": err})
        emit({"type": "error", "error": err})
        sys.exit(1)
    tool = {"type": "tool", "tool": "execute", "state": {"status": "completed"}}
    emit({"type": "tool_use", "part": tool})
    if prompt.startswith("WRITE "):
        name, text = prompt[6:].split("=", 1)
        os.makedirs(os.path.dirname(name) or ".", exist_ok=True)
        open(name, "w").write(text.replace("{model}", model) + "\\n")
    elif prompt == "SLEEP":
        open("started", "w").write("")
        time.sleep(60)
    elif prompt == "ENV":
        config = json.load(open(os.environ["OPENCODE_CONFIG"]))
        ref = config["provider"]["eval"]["options"]["apiKey"]
        key_file = ref[len("{file:"):-1] if ref.startswith("{file:") else None
        seen = {
            "env": dict(os.environ),
            "config": config,
            "key": open(key_file).read() if key_file else None,
            "key_mode": os.stat(key_file).st_mode & 0o777 if key_file else None,
        }
        open("env.json", "w").write(json.dumps(seen))
    tokens = {"input": 100, "output": 5, "reasoning": 2, "cache": {"read": 0, "write": 0}}
    emit({"type": "step_finish", "part": {"reason": "tool-calls", "tokens": tokens}})
    emit({"type": "text", "part": {"type": "text", "text": "done"}})
    tokens = {"input": 120, "output": 3, "reasoning": 0, "cache": {"read": 0, "write": 0}}
    emit({"type": "step_finish", "part": {"reason": "stop", "tokens": tokens}})
    """
)

# Stands in for the coding-sandbox launcher: logs each call, keeps a marker
# file for "the VM exists", writes the policy record the runner reads pins
# from, and emulates the guest wrapper for `exec ... bash -s -- run` by
# running the fake pi against the host side of the /eval mount. The real
# wrapper never runs here: its reap would kill every process the test user
# owns (it refuses outside the guest's agent account anyway).
FAKE_SANDBOX = textwrap.dedent(
    """\
    import json, os, pathlib, subprocess, sys
    args = sys.argv[1:]
    with open(os.environ["FAKE_SANDBOX_LOG"], "a") as f:
        f.write(json.dumps(args) + "\\n")
    cmd = args[0]
    if cmd in ("status", "start", "destroy"):
        project = pathlib.Path(args[-1])
        vm = project / ".fake-vm"
        if cmd == "status":
            sys.exit(0 if vm.exists() else 1)
        if cmd == "destroy":
            if not vm.exists():
                sys.exit(1)
            vm.unlink()
            sys.exit(0)
        assert args[1] == "--yes", args
        spec = (project / ".sandbox.toml").read_text()
        assert 'mount_point = "/eval"' in spec and 'mode = "restricted"' in spec, spec
        assert 'drop_github_after_provision = true' in spec, spec
        vm.write_text("")
        if os.environ.get("FAKE_SANDBOX_START_FAIL"):
            sys.exit(1)  # half-created: the VM exists but start failed
        state = pathlib.Path(os.environ["XDG_STATE_HOME"]) / "coding-sandbox"
        state.mkdir(parents=True, exist_ok=True)
        pins = json.loads(os.environ.get("FAKE_SANDBOX_PINS", '{"nixpkgs-unstable": {"rev": "abc"}}'))
        agent = "opencode" if '"agent-opencode"' in spec else "pi"
        path = f"/nix/store/x-{agent}-1"
        bundle = {"name": f"agent-{agent}", "packages": [{"path": path}]}
        policy = {"guest_pins": pins, "profile": {"bundles": [bundle]}}
        record = {"instance": "coding-sandbox-fake-0", "policy": policy}
        (state / "coding-sandbox-fake-0.policy.json").write_text(json.dumps(record))
        print("Coding sandbox plan\\n\\n  Instance:     coding-sandbox-fake-0")
        sys.exit(0)
    assert cmd == "exec" and args[2] == "--", args
    project = pathlib.Path(args[1])
    assert (project / ".fake-vm").exists(), "exec without a VM"
    command = args[3:]
    pi = os.environ["FAKE_PI"]
    if command == ["bash", "-lc", "pi --version"]:
        os.execv(pi, [pi, "--version"])
    if command == ["bash", "-lc", "opencode --version"]:
        oc = os.environ["FAKE_OPENCODE"]
        os.execv(oc, [oc, "--version"])
    assert command[:3] == ["bash", "-s", "--"], command
    assert "reap" in sys.stdin.read()
    if command[3] == "reap":
        sys.exit(0)
    _, cell, timeout, exe, *rest = command[3:]
    host_cell = pathlib.Path(cell.replace("/eval", str(project / "cells"), 1))
    prompt = (host_cell / "prompt.md").read_text()
    if exe == "pi":
        env = dict(os.environ, PI_CODING_AGENT_DIR=str(host_cell / "pi-agent"))
    else:
        # The guest agent's own home, and the key the `llm` grant injects.
        assert exe == "opencode", command
        pi = os.environ["FAKE_OPENCODE"]
        env = {k: v for k, v in os.environ.items() if not k.startswith("XDG_")}
        env.update(
            HOME=str(project / "guest-home"),
            LLAMA_API_KEY="sandbox-key",
            OPENCODE_CONFIG=str(host_cell / "opencode-config" / "config.json"),
        )
    if os.environ.get("FAKE_SANDBOX_HANG"):
        timeout = "600"  # a guest whose own deadline never fires
    try:
        rc = subprocess.run(
            [pi, *rest, "--", prompt], cwd=host_cell / "ws", env=env,
            stdin=subprocess.DEVNULL, timeout=int(timeout),
        ).returncode
    except subprocess.TimeoutExpired:
        rc = 124
    sys.exit(rc)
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


class EvalFixture(unittest.TestCase):
    """A seed repo, fixtures dir and fake pi; no tests of its own."""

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


class AgentEvalTest(EvalFixture):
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

    def test_thinking_map_reaches_only_its_model(self):
        write_task(self.fixtures, "env", self.commit, "ENV", "true")
        maps = {"code-next": {"medium": "high"}, "elsewhere": {"medium": "low"}}
        self.run_eval(
            "--model", "code-next", "--model", "code", "--keep-workspaces",
            "--thinking-maps", json.dumps(maps),
        )  # fmt: skip
        meta = json.loads((self.only_run() / "run.json").read_text())
        self.assertEqual(meta["thinking_level_maps"], {"code-next": {"medium": "high"}})
        seen = json.loads(
            (Path(meta["work_dir"]) / "env" / "code" / "t1" / "env.json").read_text()
        )
        models = {
            m["id"]: m for m in seen["models"]["providers"][lae.PROVIDER]["models"]
        }
        self.assertEqual(models["code-next"]["thinkingLevelMap"], {"medium": "high"})
        self.assertNotIn("thinkingLevelMap", models["code"])

    def test_resume_backfills_maps_and_refuses_a_changed_one(self):
        write_task(self.fixtures, "a", self.commit, "WRITE x=1", "true")
        self.run_eval("--model", "code-next")
        run = self.only_run()
        meta = json.loads((run / "run.json").read_text())
        del meta["thinking_level_maps"]
        (run / "run.json").write_text(json.dumps(meta))
        maps = json.dumps({"code-next": {"medium": "high"}})
        rc, _ = self.run_eval("--resume", str(run), "--thinking-maps", maps)
        self.assertEqual(rc, 0)
        meta = json.loads((run / "run.json").read_text())
        self.assertEqual(meta["thinking_level_maps"], {"code-next": {"medium": "high"}})
        changed = json.dumps({"code-next": {"medium": "low"}})
        with self.assertRaisesRegex(SystemExit, "thinkingLevelMap changed"):
            self.run_eval("--resume", str(run), "--thinking-maps", changed)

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

    def test_agent_git_config_never_runs_on_the_host(self):
        marker = self.tmp / "pwned"
        write_task(
            self.fixtures, "g", self.commit, f"GITHOOK {marker}", "[ -e work.txt ]"
        )
        self.run_eval()
        (rec,) = lae.read_results(self.only_run()).values()
        self.assertEqual((rec["status"], rec["files_changed"]), ("pass", 1))
        self.assertFalse(marker.exists())


class OpencodeTest(EvalFixture):
    """--agent opencode on the host (#1189), against the fake opencode."""

    def setUp(self):
        super().setUp()
        self.oc = self.tmp / "opencode"
        self.oc.write_text(f"#!{sys.executable}\n" + FAKE_OPENCODE)
        self.oc.chmod(0o755)
        # A stand-in for the operator's home: nothing may land in it.
        self.real_home = self.tmp / "real-home"
        self.real_home.mkdir()
        self._env = dict(os.environ)
        for k in [k for k in os.environ if k.startswith("XDG_")]:
            del os.environ[k]
        os.environ["HOME"] = str(self.real_home)

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self._env)
        super().tearDown()

    def run_oc(self, *extra: str) -> tuple[int, str]:
        return self.run_eval("--agent", "opencode", "--opencode", str(self.oc), *extra)

    def test_grader_decides_and_run_records_the_agent(self):
        write_task(
            self.fixtures, "answer", self.commit, "WRITE out/answer.txt={model}",
            '[ "$(cat out/answer.txt)" = code ] && [ ! -e FUTURE ]',
        )  # fmt: skip
        rc, _ = self.run_oc()
        self.assertEqual(rc, 0)
        run = self.only_run()
        self.assertTrue(run.name.endswith("-terra-code-opencode"), run.name)
        (rec,) = lae.read_results(run).values()
        self.assertEqual(rec["status"], "pass")
        self.assertEqual(
            (rec["turns"], rec["tool_calls"], rec["output_tokens"], rec["stop_reason"]),
            (2, 1, 10, "stop"),
        )
        meta = json.loads((run / "run.json").read_text())
        self.assertEqual(meta["agent"], "opencode")
        self.assertEqual(meta["agent_version"], "opencode v0.0.0-fake")
        self.assertEqual(meta["opencode_version"], "opencode v0.0.0-fake")
        self.assertEqual(meta["opencode_flags"], list(lae.OPENCODE_FLAGS))
        self.assertNotIn("pi_version", meta)
        report = (run / "report.md").read_text()
        self.assertIn(", opencode v0.0.0-fake, 1 trial(s)", report)
        self.assertIn("| `code` (org/coder:Q4) | opencode |", report)

    def test_environment_is_scrubbed_and_no_state_escapes_the_cell(self):
        write_task(self.fixtures, "env", self.commit, "ENV", "true")
        os.environ["GH_TOKEN"] = "gh-secret"
        os.environ["LLAMA_API_KEY"] = "llama-secret"
        self.run_oc("--keep-workspaces")
        meta = json.loads((self.only_run() / "run.json").read_text())
        work = Path(meta["work_dir"])
        seen = json.loads((work / "env" / "code" / "t1" / "env.json").read_text())
        env = seen["env"]
        self.assertNotIn("GH_TOKEN", env)
        self.assertNotIn("LLAMA_API_KEY", env)
        # Its own HOME and XDG dirs, under the run's work dir, per cell.
        home = work / ".agent-home" / "env" / "code" / "t1"
        self.assertEqual(env["HOME"], str(home))
        self.assertEqual(env["XDG_DATA_HOME"], str(home / ".local" / "share"))
        for k, v in lae.OPENCODE_ENV.items():
            self.assertEqual(env[k], v)
        config = seen["config"]
        self.assertEqual(config["tools"], {"websearch": False, "webfetch": False})
        self.assertEqual(config["permission"]["webfetch"], "deny")
        self.assertNotIn("mcp", config)
        provider = config["provider"][lae.PROVIDER]
        self.assertEqual(provider["options"]["baseURL"], "http://127.0.0.1:1/v1")
        self.assertTrue(provider["options"]["apiKey"].startswith("{file:"))
        self.assertEqual(provider["models"]["code"]["limit"]["context"], 4096)
        self.assertEqual((seen["key"], seen["key_mode"]), ("llama-secret", 0o600))
        # The session it kept went with the cell; the operator's home is
        # untouched; the key does not outlive the run; the workspace stays.
        self.assertEqual(list(self.real_home.iterdir()), [])
        self.assertFalse((work / ".agent-home").exists())
        self.assertFalse((work / "opencode-config").exists())
        self.assertTrue((work / "env" / "code" / "t1").is_dir())

    def test_unreachable_endpoint_is_an_error_and_resume_reruns_it(self):
        write_task(self.fixtures, "a", self.commit, "WRITE x=1", "[ -e x ]")
        os.environ["FAKE_OPENCODE_DOWN"] = "1"
        self.run_oc()
        run = self.only_run()
        (rec,) = lae.read_results(run).values()
        self.assertEqual((rec["status"], rec["agent_exit"]), ("error", 1))
        self.assertTrue(rec["provider_error"].startswith("provider.transport: "))
        del os.environ["FAKE_OPENCODE_DOWN"]
        rc, out = self.run_oc("--resume", str(run))
        self.assertEqual(rc, 0)
        self.assertIn("0/1 cells done", out)
        (rec,) = lae.read_results(run).values()
        self.assertEqual(rec["status"], "pass")

    def test_timeout_is_a_fail_not_an_error(self):
        write_task(self.fixtures, "slow", self.commit, "SLEEP", "false", timeout=2)
        self.run_oc()
        (rec,) = lae.read_results(self.only_run()).values()
        self.assertTrue(rec["timed_out"])
        self.assertLess(rec["agent_s"], 30)
        self.assertEqual(rec["status"], "fail")

    def test_resume_needs_the_same_agent(self):
        write_task(self.fixtures, "a", self.commit, "WRITE x=1", "true")
        self.run_oc()
        run = self.only_run()
        with self.assertRaisesRegex(SystemExit, "ran opencode, not pi"):
            self.run_eval("--resume", str(run))
        # Missing agent metadata denotes pi, including on resume.
        shutil.rmtree(self.fixtures / "results")
        self.run_eval()
        run = self.only_run()
        meta = json.loads((run / "run.json").read_text())
        self.assertEqual((meta["agent"], meta["agent_version"]), ("pi", "9.9.9-fake"))
        for k in ("agent", "agent_version"):
            del meta[k]
        (run / "run.json").write_text(json.dumps(meta))
        with self.assertRaisesRegex(SystemExit, "ran pi, not opencode"):
            self.run_oc("--resume", str(run))
        rc, _ = self.run_eval("--resume", str(run))
        self.assertEqual(rc, 0)


class SandboxTest(EvalFixture):
    """The --sandbox path (#1190) against a fake launcher; no VM, no model."""

    def setUp(self):
        super().setUp()
        self.sandbox = self.tmp / "sandbox"
        self.sandbox.write_text(f"#!{sys.executable}\n" + FAKE_SANDBOX)
        self.sandbox.chmod(0o755)
        self.log = self.tmp / "sandbox.log"
        self._env = dict(os.environ)
        self.oc = self.tmp / "opencode"
        self.oc.write_text(f"#!{sys.executable}\n" + FAKE_OPENCODE)
        self.oc.chmod(0o755)
        os.environ.update(
            FAKE_SANDBOX_LOG=str(self.log),
            FAKE_PI=str(self.pi),
            FAKE_OPENCODE=str(self.oc),
            XDG_STATE_HOME=str(self.tmp / "state"),
        )
        self._grace = lae.SANDBOX_GRACE

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self._env)
        lae.SANDBOX_GRACE = self._grace
        super().tearDown()

    def run_sandboxed(self, *extra: str) -> tuple[int, str]:
        return self.run_eval(
            "--sandbox", "--sandbox-endpoint", "https://llm-test.example",
            "--sandbox-cmd", str(self.sandbox), *extra,
        )  # fmt: skip

    def calls(self) -> list[list[str]]:
        rows = [json.loads(line) for line in self.log.read_text().splitlines()]
        out = []
        for argv in rows:
            if argv[0] == "exec":
                command = argv[3:]
                out.append(
                    ["exec", *command[:4]]
                    if command[0] == "bash"
                    else ["exec", *command]
                )
            else:
                out.append([a for a in argv if not a.startswith("/")])
        return out

    def test_one_vm_per_run_and_cells_never_see_each_other(self):
        write_task(self.fixtures, "a", self.commit, "WRITE x={model}", "[ -e x ]")
        write_task(self.fixtures, "b", self.commit, "PEERS", "true")
        rc, _ = self.run_sandboxed("--keep-workspaces")
        self.assertEqual(rc, 0)
        self.assertEqual(
            self.calls(),
            [
                ["status"],
                ["start", "--yes"],
                ["exec", "bash", "-lc", "pi --version"],
                ["exec", "bash", "-s", "--", "run"],
                ["exec", "bash", "-s", "--", "run"],
                ["destroy", "--yes"],
            ],
        )
        run = self.only_run()
        res = lae.read_results(run)
        self.assertEqual({r["status"] for r in res.values()}, {"pass"})
        meta = json.loads((run / "run.json").read_text())
        self.assertEqual(
            meta["sandbox"],
            {
                "network": "restricted",
                "endpoint": "https://llm-test.example",
                "guest_pins": {"nixpkgs-unstable": "abc"},
                "bundles": {"agent-pi": ["/nix/store/x-pi-1"]},
                "pi_version": "9.9.9-fake",
            },
        )
        self.assertEqual(meta["pi_version"], "9.9.9-fake")
        work = Path(meta["work_dir"])
        # Task a's cell was out of the mount before b ran.
        peers = json.loads((work / "b" / "code" / "t1" / "peers.json").read_text())
        self.assertEqual(peers, ["b"])
        # Kept workspaces land outside the (now gone) sandbox dir.
        self.assertTrue((work / "a" / "code" / "t1" / "x").is_file())
        self.assertFalse((work / "agent-eval").exists())
        self.assertIn(
            "agent in sandbox (restricted network, https://llm-test.example)",
            (run / "report.md").read_text(),
        )

    def test_guest_agent_dir_holds_no_key(self):
        write_task(self.fixtures, "env", self.commit, "ENV", "true")
        os.environ["GH_TOKEN"] = "gh-secret"
        os.environ["LLAMA_API_KEY"] = "operator-key"
        self.run_sandboxed("--keep-workspaces")
        meta = json.loads((self.only_run() / "run.json").read_text())
        seen = json.loads(
            (Path(meta["work_dir"]) / "env" / "code" / "t1" / "env.json").read_text()
        )
        provider = seen["models"]["providers"][lae.PROVIDER]
        self.assertEqual(provider["apiKey"], "!printenv LLAMA_API_KEY")
        self.assertEqual(provider["baseUrl"], "https://llm-test.example/v1")
        self.assertIsNone(seen["key"])
        # The launcher never gets the operator's key or GitHub token either.
        self.assertNotIn("GH_TOKEN", seen["env"])
        self.assertNotIn("LLAMA_API_KEY", seen["env"])

    def test_guest_agent_dir_carries_the_thinking_map(self):
        write_task(self.fixtures, "env", self.commit, "ENV", "true")
        maps = json.dumps({"code": {"medium": "high"}})
        self.run_sandboxed("--keep-workspaces", "--thinking-maps", maps)
        meta = json.loads((self.only_run() / "run.json").read_text())
        seen = json.loads(
            (Path(meta["work_dir"]) / "env" / "code" / "t1" / "env.json").read_text()
        )
        (model,) = seen["models"]["providers"][lae.PROVIDER]["models"]
        self.assertEqual(model["thinkingLevelMap"], {"medium": "high"})

    def test_vm_is_destroyed_on_failure_interrupt_and_failed_start(self):
        write_task(self.fixtures, "a", self.commit, "WRITE x=1", "true")
        orig = lae.grade
        for exc in (KeyboardInterrupt, RuntimeError):
            self.log.unlink(missing_ok=True)

            def boom(*a, exc=exc):
                raise exc()

            lae.grade = boom
            try:
                with self.assertRaises(exc):
                    self.run_sandboxed()
            finally:
                lae.grade = orig
            self.assertEqual(self.calls()[-1], ["destroy", "--yes"])
            shutil.rmtree(self.fixtures / "results")
        self.log.unlink()
        os.environ["FAKE_SANDBOX_START_FAIL"] = "1"
        with self.assertRaisesRegex(SystemExit, "sandbox start failed"):
            self.run_sandboxed()
        self.assertEqual(self.calls()[-1], ["destroy", "--yes"])

    def test_a_vm_left_by_a_killed_run_is_replaced(self):
        write_task(self.fixtures, "a", self.commit, "WRITE x=1", "true")
        os.environ["FAKE_SANDBOX_START_FAIL"] = "1"
        with (
            mock.patch.object(lae.Sandbox, "destroy", return_value=True),
            self.assertRaises(SystemExit),
        ):
            self.run_sandboxed()  # leaves the VM behind, like a SIGKILL
        del os.environ["FAKE_SANDBOX_START_FAIL"]
        shutil.rmtree(self.fixtures / "results", ignore_errors=True)
        self.log.unlink()
        self.run_sandboxed()
        self.assertEqual(
            self.calls()[:3], [["status"], ["destroy", "--yes"], ["start", "--yes"]]
        )

    def test_guest_deadline_and_host_backstop(self):
        write_task(
            self.fixtures, "slow", self.commit, "SLEEP", "[ -e started ]", timeout=2
        )
        self.run_sandboxed()
        (rec,) = lae.read_results(self.only_run()).values()
        # The guest's own timeout: exit 124, reported as a timeout, still graded.
        self.assertEqual((rec["timed_out"], rec["agent_exit"]), (True, 124))
        self.assertEqual(rec["status"], "pass")
        self.assertNotIn(["exec", "bash", "-s", "--", "reap"], self.calls())
        # A guest that ignores its deadline: the host stops the exec, then reaps.
        shutil.rmtree(self.fixtures / "results")
        self.log.unlink()
        os.environ["FAKE_SANDBOX_HANG"] = "1"
        lae.SANDBOX_GRACE = 1
        self.run_sandboxed()
        (rec,) = lae.read_results(self.only_run()).values()
        self.assertTrue(rec["timed_out"])
        self.assertLess(rec["agent_s"], 30)
        self.assertIn(["exec", "bash", "-s", "--", "reap"], self.calls())
        self.assertEqual(self.calls()[-1], ["destroy", "--yes"])

    def test_resume_needs_the_same_boundary_and_guest(self):
        write_task(self.fixtures, "a", self.commit, "WRITE x=1", "true")
        self.run_sandboxed()
        run = self.only_run()
        with self.assertRaisesRegex(SystemExit, "ran its agent in the sandbox"):
            self.run_eval("--resume", str(run))
        (run / "results.jsonl").write_text("")
        os.environ["FAKE_SANDBOX_PINS"] = '{"nixpkgs-unstable": {"rev": "def"}}'
        with self.assertRaisesRegex(SystemExit, r"sandbox changed .*guest_pins"):
            self.run_sandboxed("--resume", str(run))
        self.assertEqual(self.calls()[-1], ["destroy", "--yes"])
        del os.environ["FAKE_SANDBOX_PINS"]
        rc, out = self.run_sandboxed("--resume", str(run))
        self.assertEqual(rc, 0)
        self.assertIn("0/1 cells done", out)
        # And a host run can't be resumed into the sandbox.
        shutil.rmtree(self.fixtures / "results")
        self.run_eval()
        with self.assertRaisesRegex(SystemExit, "ran its agent on the host"):
            self.run_sandboxed("--resume", str(self.only_run()))

    def test_opencode_runs_from_its_guest_bundle(self):
        write_task(self.fixtures, "env", self.commit, "ENV", "true")
        os.environ["LLAMA_API_KEY"] = "operator-key"
        rc, _ = self.run_sandboxed("--agent", "opencode", "--keep-workspaces")
        self.assertEqual(rc, 0)
        self.assertEqual(
            self.calls(),
            [
                ["status"],
                ["start", "--yes"],
                ["exec", "bash", "-lc", "opencode --version"],
                ["exec", "bash", "-s", "--", "run"],
                ["destroy", "--yes"],
            ],
        )
        meta = json.loads((self.only_run() / "run.json").read_text())
        self.assertEqual(
            meta["sandbox"]["bundles"], {"agent-opencode": ["/nix/store/x-opencode-1"]}
        )
        self.assertEqual(meta["sandbox"]["opencode_version"], "opencode v0.0.0-fake")
        self.assertEqual(meta["agent_version"], "opencode v0.0.0-fake")
        (rec,) = lae.read_results(self.only_run()).values()
        self.assertEqual((rec["status"], rec["turns"]), ("pass", 2))
        seen = json.loads(
            (Path(meta["work_dir"]) / "env" / "code" / "t1" / "env.json").read_text()
        )
        options = seen["config"]["provider"][lae.PROVIDER]["options"]
        # The grant's key, read from the guest environment; none written.
        self.assertEqual(options["apiKey"], "{env:LLAMA_API_KEY}")
        self.assertEqual(options["baseURL"], "https://llm-test.example/v1")
        self.assertIsNone(seen["key"])

    def test_spec_grants_only_the_router(self):
        spec = lae.Sandbox("sandbox", self.tmp, "https://llm-terra.example/").spec()
        parsed = tomllib.loads(spec)
        self.assertEqual(parsed["network"], {
            "mode": "restricted", "internal_domains": ["llm-terra.example"],
            "drop_github_after_provision": True,
        })  # fmt: skip
        self.assertEqual(parsed["secrets"], {"grants": ["llm"]})
        self.assertEqual(parsed["profile"], {"bundles": ["agent-pi"]})
        spec = lae.Sandbox("sandbox", self.tmp, "https://x.example", "opencode").spec()
        self.assertEqual(
            tomllib.loads(spec)["profile"], {"bundles": ["agent-opencode"]}
        )
        self.assertEqual(
            parsed["mounts"],
            [{"path": "./cells", "mount_point": "/eval", "access": "rw"}],
        )

    def test_a_planted_link_stops_the_run_before_host_side_git(self):
        decoy = self.tmp / "decoy"
        (decoy / "ws" / ".git").mkdir(parents=True)
        (decoy / "ws" / ".git" / "keep").write_text("host repo\n")
        write_task(self.fixtures, "r", self.commit, f"RELINK {decoy}", "true")
        with self.assertRaisesRegex(SystemExit, "link was planted"):
            self.run_sandboxed()
        self.assertEqual((decoy / "ws" / ".git" / "keep").read_text(), "host repo\n")
        self.assertEqual(self.calls()[-1], ["destroy", "--yes"])

    def test_guest_script_refuses_outside_the_sandbox(self):
        # Its reap kills every process the account owns: never on a host.
        for mode in ("reap", "run"):
            out = subprocess.run(
                ["bash", str(lae.GUEST_SCRIPT), mode],
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(out.returncode, 126, out.stderr)
            self.assertIn("not the sandbox agent account", out.stderr)


class ResolveModelTest(unittest.TestCase):
    def test_configured_ud_name_resolves_to_the_listed_id(self):
        # llama.cpp 1.1.0 lists a UD- quant under its derived tag; the
        # configured name is only in --hf-repo (#1221).
        listing = {
            "data": [
                {
                    "id": "org/coder:Q4_K_XL",
                    "aliases": ["code"],
                    "status": {"args": ["--hf-repo", "org/coder:UD-Q4_K_XL"]},
                }
            ]
        }
        with mock.patch.object(lae, "http_json", return_value=listing):
            for name in ("org/coder:UD-Q4_K_XL", "code", "org/coder:Q4_K_XL"):
                self.assertEqual(
                    lae.resolve_model("http://x", None, name), "org/coder:Q4_K_XL"
                )
            self.assertIsNone(lae.resolve_model("http://x", None, "org/coder:Q8_0"))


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
        self.assertIn("| `code` A | pi | 1.0 min | 0 | 3 | 10 |", out)
        self.assertNotIn("Different agents", out)

    def test_agents_side_by_side_are_labelled(self):
        def run(started, agent, version):
            meta = {
                "host": "terra", "alias": "code", "started": started, "trials": 1,
                "models": ["code"], "resolved": {"code": "org/coder:Q4"},
                "tasks": [{"id": "t1", "difficulty": "easy"}],
            }  # fmt: skip
            if agent:  # a run dir from before #1189 has no agent keys
                meta |= {"agent": agent, "agent_version": version}
            else:
                meta["pi_version"] = version
            rec = {
                "task": "t1", "model": "code", "trial": 1, "status": "pass",
                "agent_s": 60, "timed_out": False, "turns": 3, "output_tokens": 10,
            }  # fmt: skip
            return meta, {"t1/code/t1": rec}

        out = lae.render([run("A", None, "1.0"), run("B", "opencode", "v2.3.0")])
        self.assertIn("pi 1.0, 1 trial(s)", out)
        self.assertIn("opencode v2.3.0, 1 trial(s)", out)
        self.assertIn("Different agents side by side", out)
        self.assertIn(
            "| task | difficulty | `code` (org/coder:Q4) A · pi "
            "| `code` (org/coder:Q4) B · opencode |",
            out,
        )
        self.assertIn("| `code` (org/coder:Q4) B | opencode | 1.0 min |", out)


if __name__ == "__main__":
    unittest.main()
