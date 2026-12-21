#!/usr/bin/env python3
"""Tier-2 agentic coding eval: an agent attempts private tasks, hidden graders decide.

Each task is a change this repo already made: a merged PR's base commit, a
prompt written like the issue that asked for it, and a hidden `test.sh` that
passes only once the change is in. The agent (a harness the fleet ships, held
fixed for the run) works in a scratch copy of the base commit with no git
history, then the grader runs against what it left behind. Pass/fail per cell,
no judge.

--agent picks the harness: pi (the default) or opencode. A run holds one
harness; comparing them is two runs side by side in `report`. Tasks and graders
never see which harness ran, so a pi run and an opencode run of the same tasks
measure the same thing through different agents.

Tasks live in the private fixtures checkout under `coding/<task-id>/`; the
fixtures README is the authority on their layout. Nothing here prints task
content. Run output goes to the fixtures repo's `results/agent/`, which is
private for the same reason the tasks are; only `report` output (task IDs,
pass counts, timings) is meant for public issues.

With --sandbox the agent runs inside a coding-sandbox VM
(docs/coding-sandbox.md), one per run: restricted network, no host home, credentials or SSH agent, and
the router reached through its caddy route with the sandbox's own key. The
host still seeds each workspace and grades it; only the cell directory
crosses into the guest. Without it the agent runs on the host as the operator,
with only a scrubbed environment between it and everything the operator can
reach.

Subcommands:
  run     the (model, task, trial) matrix against --endpoint, one isolated
          workspace per cell, one JSONL line per finished cell. --resume
          finishes an interrupted run dir instead of starting a new one.
  report  render a run dir (or several, side by side) as markdown
  validate  no model: each task's grader must fail on its seed commit and
          pass on its reference commit (the merged change)
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import shutil
import signal
import statistics
import subprocess
import sys
import threading
import time
import tomllib
import typing
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable
from pathlib import Path

import llm_router

PROVIDER = "eval"
TASK_FILES = ("meta.toml", "prompt.md", "test.sh")
DEFAULT_TIMEOUT = 1800
DEFAULT_GRADER_TIMEOUT = 900
DEFAULT_MAX_TOKENS = 16384
# The agent gets the operator's environment (nix, ssh, the flake cache), less
# anything that lets it reach outside the task: GitHub credentials would let it
# read the merged PR it is re-deriving, the LLM gateway key is the runner's,
# and an OpenCode Go key would let the agent switch to a paid hosted model.
SCRUBBED_ENV = (
    "GH_TOKEN",
    "GITHUB_TOKEN",
    "GH_ENTERPRISE_TOKEN",
    "LLAMA_API_KEY",
    "OPENCODE_API_KEY",
)
# pi flags that make every cell see the same harness: no extensions, skills,
# templates, MCP servers or project-local pi config, no startup network.
# AGENTS.md discovery stays on: reading the repo's guidance is part of the work.
PI_FLAGS = (
    "--mode",
    "json",
    "--no-session",
    "--no-extensions",
    "--no-skills",
    "--no-prompt-templates",
    "--no-mcp",
    "--no-themes",
    "--no-approve",
    "--offline",
)
# opencode's equivalent (#1189): one headless run, JSON events on stdout, a
# private server rather than a shared background one, and every permission
# not denied in the config auto-approved (pi's --no-approve).
OPENCODE_FLAGS = ("run", "--standalone", "--format", "json", "--auto")
# No project-local config: besides the workspace's own, opencode merges an
# opencode.json from any *parent* of the workspace over OPENCODE_CONFIG
# (seen on 2.3.0 and 2.4.1), so this is what keeps the harness the one the
# runner wrote. AGENTS.md discovery is separate and stays on. No models.dev
# fetch at startup and no self-update, as pi's --offline. The guest wrapper
# (llm-agent-eval-guest.sh) sets the same three.
OPENCODE_ENV = {
    "OPENCODE_DISABLE_PROJECT_CONFIG": "1",
    "OPENCODE_DISABLE_MODELS_FETCH": "1",
    "OPENCODE_DISABLE_AUTOUPDATE": "true",
}
# The sandbox path (#1190). The guest sees only the run's cells dir, at
# SANDBOX_MOUNT; the in-guest wrapper applies each cell's timeout itself, and
# the host gives `sandbox exec` SANDBOX_GRACE more before it gives up on it.
SANDBOX_MOUNT = "/eval"
SANDBOX_GRACE = 60
GUEST_SCRIPT = Path(__file__).with_name("llm-agent-eval-guest.sh")


# --------------------------------------------------------------------------
# Tasks
# --------------------------------------------------------------------------


def load_tasks(fixtures: Path, alias: str | None, only: list[str]) -> list[dict]:
    tasks = []
    for meta_path in sorted((fixtures / "coding").glob("*/meta.toml")):
        task_dir = meta_path.parent
        tid = task_dir.name
        if only and tid not in only:
            continue
        missing = [f for f in TASK_FILES if not (task_dir / f).is_file()]
        if missing:
            print(f"skip {tid}: missing {', '.join(missing)}", file=sys.stderr)
            continue
        meta = tomllib.loads(meta_path.read_text())
        if meta.get("retired") and tid not in only:
            continue
        if alias and alias not in meta.get("aliases", []) and tid not in only:
            continue
        commit = (meta.get("seed") or {}).get("commit")
        if not commit:
            print(f"skip {tid}: no seed.commit in meta.toml", file=sys.stderr)
            continue
        tasks.append(
            {
                "id": tid,
                "dir": task_dir,
                "commit": commit,
                "reference": meta["seed"].get("reference"),
                "difficulty": meta.get("difficulty", ""),
                "timeout": int(meta.get("timeout", DEFAULT_TIMEOUT)),
                "grader_timeout": int(
                    meta.get("grader_timeout", DEFAULT_GRADER_TIMEOUT)
                ),
                "sha256": task_digest(task_dir),
            }
        )
    unknown = set(only) - {t["id"] for t in tasks}
    if unknown:
        raise SystemExit(f"unknown or incomplete task(s): {', '.join(sorted(unknown))}")
    return tasks


def task_digest(task_dir: Path) -> str:
    """One hash over everything that defines a task, so a resume can't mix graders."""
    h = hashlib.sha256()
    for path in sorted(p for p in task_dir.rglob("*") if p.is_file()):
        h.update(str(path.relative_to(task_dir)).encode() + b"\0")
        h.update(path.read_bytes() + b"\0")
    return h.hexdigest()


# --------------------------------------------------------------------------
# Router
# --------------------------------------------------------------------------


def http_json(url: str, key: str | None, timeout: int = 30):
    req = urllib.request.Request(url)
    if key:
        req.add_header("Authorization", llm_router.bearer(key))
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read())


def resolve_model(endpoint: str, key: str | None, model: str) -> str | None:
    """The GGUF a router name points at, so a result outlives alias moves."""
    try:
        listing = http_json(f"{endpoint}/v1/models", key)
    except (urllib.error.URLError, OSError):
        return None
    return (llm_router.find_entry(listing, model) or {}).get("id")


def write_agent_dir(
    agent_dir: Path,
    endpoint: str,
    key: str | None,
    models: list[str],
    ctx: int,
    key_command: str | None = None,
    thinking_maps: dict | None = None,
) -> None:
    """A pi agent dir holding one provider: the router, every model under test.

    On the host the key goes in a 0600 file next to it and models.json reads
    it with `!cat`, the fleet's own pattern, so it is never in the agent's
    environment. In the sandbox the session grant already put the sandbox
    key in the agent's environment, so `key_command` reads it from there and
    no key is written at all.
    """
    agent_dir.mkdir(parents=True, exist_ok=True)
    if key_command is None:
        key_file = agent_dir / "api-key"
        key_file.touch(mode=0o600)
        key_file.chmod(0o600)
        key_file.write_text(key or "none")
        key_command = f"!cat {key_file}"
    provider = {
        "baseUrl": f"{endpoint}/v1",
        "api": "openai-completions",
        "apiKey": key_command,
        "models": [
            {
                "id": m,
                "name": m,
                "reasoning": True,
                "contextWindow": ctx,
                "maxTokens": DEFAULT_MAX_TOKENS,
                # The model's myLlamaCpp thinkingLevelMap, where its template
                # rejects pi's default efforts (#1197).
                **(
                    {"thinkingLevelMap": thinking_maps[m]}
                    if (thinking_maps or {}).get(m)
                    else {}
                ),
            }
            for m in models
        ],
    }
    (agent_dir / "models.json").write_text(
        json.dumps({"providers": {PROVIDER: provider}}, indent=2) + "\n"
    )


def write_opencode_config(
    config_dir: Path,
    endpoint: str,
    key: str | None,
    models: list[str],
    ctx: int,
    key_ref: str | None = None,
    thinking_maps: dict | None = None,  # pi's, not applied; cmd_run warns
) -> None:
    """opencode's config: one provider, the router, every model under test.

    The key is handled as in write_agent_dir: a 0600 file read with
    `{file:...}` on the host, `{env:LLAMA_API_KEY}` from the session grant
    in the sandbox. `@ai-sdk/openai-compatible` is bundled in the binary, so
    nothing is fetched (vibes.nix). Web search and fetch are off and no MCP
    server is configured, as pi runs `--offline --no-mcp`: a fetch could
    read the merged PR a task re-derives.
    """
    config_dir.mkdir(parents=True, exist_ok=True)
    if key_ref is None:
        key_file = config_dir / "api-key"
        key_file.touch(mode=0o600)
        key_file.chmod(0o600)
        key_file.write_text(key or "none")
        key_ref = f"{{file:{key_file}}}"
    config = {
        "$schema": "https://opencode.ai/config.json",
        "autoupdate": False,
        "share": "disabled",
        "tools": {"websearch": False, "webfetch": False},
        "permission": {"websearch": "deny", "webfetch": "deny"},
        "provider": {
            PROVIDER: {
                "npm": "@ai-sdk/openai-compatible",
                "name": PROVIDER,
                "options": {"baseURL": f"{endpoint}/v1", "apiKey": key_ref},
                "models": {
                    m: {
                        "name": m,
                        "tool_call": True,
                        "reasoning": True,
                        "limit": {"context": ctx, "output": DEFAULT_MAX_TOKENS},
                        "cost": {"input": 0, "output": 0},
                    }
                    for m in models
                },
            }
        },
    }
    (config_dir / "config.json").write_text(json.dumps(config, indent=2) + "\n")


# --------------------------------------------------------------------------
# One cell
# --------------------------------------------------------------------------


def git(cwd: Path, *args: str, **kw) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", "-c", "user.name=eval", "-c", "user.email=eval@localhost", *args],
        cwd=cwd,
        check=True,
        capture_output=True,
        **kw,
    )


def seed_workspace(repo: Path, commit: str, ws: Path) -> str:
    """The base commit's tree as a fresh one-commit repo: no history to peek at.

    A repo rather than a bare tree so the flake sees the files and the runner
    can diff what the agent changed.
    """
    if ws.exists():
        shutil.rmtree(ws)
    ws.mkdir(parents=True)
    archive = subprocess.run(
        ["git", "-C", str(repo), "archive", "--format=tar", commit],
        check=True,
        capture_output=True,
    ).stdout
    subprocess.run(["tar", "-x", "-C", str(ws)], input=archive, check=True)
    git(ws, "init", "-q", "-b", "main")
    git(ws, "add", "-A")
    git(ws, "commit", "-q", "--no-verify", "-m", "base")
    return git(ws, "rev-parse", "HEAD", text=True).stdout.strip()


def restore_git(ws: Path, saved: Path) -> None:
    """Put the runner's copy of the seed repo back under what the agent left.

    The agent controls its workspace's `.git`: a `core.fsmonitor` or filter
    command, or a `gitdir:` pointer at a real checkout, would run or act on
    the host the moment host-side git (staging, the diff) or the grader's
    flake evaluation touches it. Only the tree matters to grading (the patch
    is the tree against the base), so the agent's commits and config are
    thrown away and the copy taken at seeding replaces them.
    """
    dot_git = ws / ".git"
    if dot_git.is_symlink() or dot_git.is_file():
        dot_git.unlink()
    elif dot_git.exists():
        shutil.rmtree(dot_git)
    shutil.copytree(saved, dot_git, symlinks=True)


def pump(stream, path: Path, skip: frozenset = frozenset({"message_update"})) -> None:
    """Save the agent's JSONL events, less `skip`.

    For pi that is the per-token deltas: `message_end` is authoritative.
    """
    with path.open("wb") as out:
        for line in stream:
            try:
                if json.loads(line).get("type") in skip:
                    continue
            except (json.JSONDecodeError, AttributeError):
                pass
            out.write(line)


def pi_argv(pi: str, model: str) -> list[str]:
    """pi's command line, less the trailing `-- <prompt>`."""
    return [pi, *PI_FLAGS, "--provider", PROVIDER, "--model", model]


def opencode_argv(opencode: str, model: str) -> list[str]:
    """opencode's command line, less the trailing `-- <prompt>`."""
    return [opencode, *OPENCODE_FLAGS, "--model", f"{PROVIDER}/{model}"]


def run_agent(
    argv: list[str],
    cwd: Path,
    env: dict,
    cell: Path,
    timeout: int,
    stdin: bytes | None = None,
    skip: frozenset = frozenset({"message_update"}),
) -> dict:
    """Run one agent process, saving its events; `timed_out` if the host had to stop it.

    On the host `argv` is the agent itself. In the sandbox it is `sandbox exec`
    running the guest wrapper, fed on stdin, and the wrapper's own deadline
    reports itself as exit 124 (see Sandbox.run_agent).
    """
    started = time.monotonic()
    with (cell / "agent.stderr").open("wb") as err:
        proc = subprocess.Popen(
            argv,
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL if stdin is None else subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=err,
            start_new_session=True,
        )
        reader = threading.Thread(
            target=pump, args=(proc.stdout, cell / "trace.jsonl", skip)
        )
        reader.start()
        timed_out = False
        try:
            if stdin is not None:
                try:
                    proc.stdin.write(stdin)
                    proc.stdin.close()
                except BrokenPipeError:
                    pass  # it already exited; its status says why
            rc = proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            rc = stop(proc)
        except BaseException:
            stop(proc)  # Ctrl-C: the agent is in its own session and would carry on
            raise
        reader.join()
    return {
        "agent_exit": rc,
        "timed_out": timed_out,
        "agent_s": round(time.monotonic() - started, 1),
    }


def agent_env(**extra: str) -> dict:
    env = {k: v for k, v in os.environ.items() if k not in SCRUBBED_ENV}
    env.update(extra)
    return env


def stop(proc: subprocess.Popen) -> int:
    """End the agent and everything its tools started (its own process group)."""
    for sig, grace in ((signal.SIGTERM, 10), (signal.SIGKILL, 10)):
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            break
        try:
            return proc.wait(timeout=grace)
        except subprocess.TimeoutExpired:
            continue
    return proc.wait()


def trace_stats(path: Path) -> dict:
    """Turns, tool calls and tokens from a saved pi event stream."""
    stats = {
        "turns": 0,
        "tool_calls": 0,
        "tool_errors": 0,
        "input_tokens": 0,
        "output_tokens": 0,
        "compactions": 0,
        "stop_reason": None,
        "provider_error": None,
        "assistant_messages": 0,
        "assistant_errors": 0,
    }
    if not path.exists():
        return stats
    for line in path.read_bytes().splitlines():
        try:
            ev = json.loads(line)
        except json.JSONDecodeError:
            continue
        kind = ev.get("type")
        if kind == "turn_end":
            stats["turns"] += 1
        elif kind == "tool_execution_end":
            stats["tool_calls"] += 1
            stats["tool_errors"] += bool(ev.get("isError"))
        elif kind == "compaction_end":
            stats["compactions"] += 1
        elif kind == "message_end":
            msg = ev.get("message") or {}
            if msg.get("role") != "assistant":
                continue
            stats["assistant_messages"] += 1
            stats["assistant_errors"] += msg.get("stopReason") == "error"
            usage = msg.get("usage") or {}
            stats["input_tokens"] += int(usage.get("input") or 0)
            stats["output_tokens"] += int(usage.get("output") or 0)
            stats["stop_reason"] = msg.get("stopReason")
            if msg.get("errorMessage"):
                stats["provider_error"] = str(msg["errorMessage"])[:300]
    return stats


def pi_no_reply(stats: dict, agent: dict) -> bool:
    """pi failed before any reply, or every reply was a provider error.

    pi exits 0 after retrying an unreachable endpoint, with `stopReason:
    error` messages, so its exit status alone can't say.
    """
    return (
        not agent["timed_out"]
        and stats["tool_calls"] == 0
        and stats["assistant_errors"] == stats["assistant_messages"]
        and (agent["agent_exit"] != 0 or stats["assistant_errors"] > 0)
    )


def opencode_trace_stats(path: Path) -> dict:
    """The same fields as trace_stats, from a saved opencode event stream.

    A turn is a completed step (`step_finish`, one model call). Tool calls
    are `tool_use` events, which don't compare with pi's: from 2.4.1 the
    model drives its tools through one `execute` snippet, so one event can
    be many reads and edits (2.3.0 still calls them one by one). Output
    tokens include `reasoning`, which opencode reports apart from `output`
    (pi's usage counts them together). Compactions aren't tracked.
    """
    stats = {
        "turns": 0,
        "tool_calls": 0,
        "tool_errors": 0,
        "input_tokens": 0,
        "output_tokens": 0,
        "compactions": 0,
        "stop_reason": None,
        "provider_error": None,
        "assistant_messages": 0,
        "assistant_errors": 0,
    }
    if not path.exists():
        return stats
    for line in path.read_bytes().splitlines():
        try:
            ev = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(ev, dict):
            continue
        kind = ev.get("type")
        part = ev.get("part") or {}
        if kind == "step_finish":
            stats["turns"] += 1
            stats["assistant_messages"] += 1
            tokens = part.get("tokens") or {}
            stats["input_tokens"] += int(tokens.get("input") or 0)
            stats["output_tokens"] += int(tokens.get("output") or 0) + int(
                tokens.get("reasoning") or 0
            )
            stats["stop_reason"] = part.get("reason")
        elif kind == "tool_use":
            stats["tool_calls"] += 1
            stats["tool_errors"] += (part.get("state") or {}).get("status") == "error"
        elif kind == "error":
            stats["assistant_errors"] += 1
            err = ev.get("error") or {}
            stats["provider_error"] = (
                f"{err.get('type', 'error')}: {err.get('message', '')}"[:300]
            )
    return stats


def opencode_no_reply(stats: dict, agent: dict) -> bool:
    """opencode never completed a step: an `error` event, or a failed exit, before any reply.

    Unlike pi it exits 1 when the endpoint is unreachable, after ten `retry`
    events and a final `provider.transport` error.
    """
    return (
        not agent["timed_out"]
        and stats["turns"] == 0
        and stats["tool_calls"] == 0
        and (agent["agent_exit"] != 0 or stats["assistant_errors"] > 0)
    )


def pi_host_env(config_dir: Path, home: Path) -> dict:
    """pi on the host keeps the operator's HOME; its agent dir is the runner's."""
    return {
        "PI_CODING_AGENT_DIR": str(config_dir),
        "PI_OFFLINE": "1",
        "PI_TELEMETRY": "0",
    }


def opencode_host_env(config_dir: Path, home: Path) -> dict:
    """The cell's own HOME and XDG dirs: no user config is read, and the
    sessions and snapshots opencode keeps under XDG_DATA_HOME go with the cell."""
    xdg = {
        "XDG_CONFIG_HOME": home / ".config",
        "XDG_DATA_HOME": home / ".local" / "share",
        "XDG_CACHE_HOME": home / ".cache",
        "XDG_STATE_HOME": home / ".local" / "state",
    }
    for d in xdg.values():
        d.mkdir(parents=True, exist_ok=True)
    return {
        "HOME": str(home),
        **{k: str(v) for k, v in xdg.items()},
        "OPENCODE_CONFIG": str(config_dir / "config.json"),
        **OPENCODE_ENV,
    }


class Harness(typing.NamedTuple):
    """The agent-specific contract; workspace setup and grading are shared."""

    name: str
    flags: tuple[str, ...]
    # Per run on the host; per cell in the guest, beside the workspace.
    config_dir: str
    write_config: Callable[..., None]
    # How the guest's config reads the key the sandbox's `llm` grant injects.
    guest_key: str
    argv: Callable[[str, str], list[str]]
    host_env: Callable[[Path, Path], dict]
    skip_events: frozenset
    trace_stats: Callable[[Path], dict]
    no_reply: Callable[[dict, dict], bool]


HARNESSES = {
    "pi": Harness(
        name="pi",
        flags=PI_FLAGS,
        config_dir="pi-agent",
        write_config=write_agent_dir,
        guest_key="!printenv LLAMA_API_KEY",
        argv=pi_argv,
        host_env=pi_host_env,
        skip_events=frozenset({"message_update"}),
        trace_stats=trace_stats,
        no_reply=pi_no_reply,
    ),
    "opencode": Harness(
        name="opencode",
        flags=OPENCODE_FLAGS,
        config_dir="opencode-config",
        write_config=write_opencode_config,
        guest_key="{env:LLAMA_API_KEY}",
        argv=opencode_argv,
        host_env=opencode_host_env,
        skip_events=frozenset(),
        trace_stats=opencode_trace_stats,
        no_reply=opencode_no_reply,
    ),
}


def run_agent_name(run: dict) -> str:
    """Missing agent metadata denotes a pi run."""
    return run.get("agent") or "pi"


def capture_diff(ws: Path, base: str, cell: Path) -> dict:
    """Stage everything the agent left (new files too) and save it as a patch.

    Staging also matters to the grader: a flake only sees tracked files.
    """
    git(ws, "add", "-A")
    patch = git(ws, "diff", "--cached", "--binary", base).stdout
    (cell / "diff.patch").write_bytes(patch)
    numstat = git(ws, "diff", "--cached", "--numstat", base, text=True).stdout
    files = added = removed = 0
    for row in numstat.splitlines():
        a, r, _ = row.split("\t", 2)
        files += 1
        added += int(a) if a.isdigit() else 0
        removed += int(r) if r.isdigit() else 0
    return {"files_changed": files, "lines_added": added, "lines_removed": removed}


def grade(task: dict, ws: Path, cell: Path) -> dict:
    env = dict(os.environ, WORKSPACE=str(ws), TASK_DIR=str(task["dir"]))
    for k in SCRUBBED_ENV:
        env.pop(k, None)
    started = time.monotonic()
    with (cell / "grader.log").open("wb") as log:
        proc = subprocess.Popen(
            ["bash", str(task["dir"] / "test.sh")],
            cwd=ws,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        try:
            rc = proc.wait(timeout=task["grader_timeout"])
            status = "pass" if rc == 0 else "fail"
        except subprocess.TimeoutExpired:
            rc = stop(proc)
            status = "timeout"
        except BaseException:
            stop(proc)
            raise
    return {
        "grader_exit": rc,
        "grader_status": status,
        "grader_s": round(time.monotonic() - started, 1),
    }


# --------------------------------------------------------------------------
# Sandbox (#1190)
# --------------------------------------------------------------------------


class Sandbox:
    """The run's coding-sandbox VM: the agent runs in it, the host seeds and grades.

    One VM per invocation of `run`, from a `.sandbox.toml` the runner writes
    into the run's work dir, destroyed when the invocation ends however it
    ends; a resume gets a fresh one. `cells/` beside the spec is the only
    host path the guest sees (read-write, at SANDBOX_MOUNT), and it only
    ever holds the cell being run.
    """

    def __init__(self, cmd: str, work: Path, endpoint: str, agent: str = "pi"):
        self.cmd = cmd
        # The guest's own build of the agent, from its `agent-<name>` bundle.
        self.harness = HARNESSES[agent]
        # The launcher names the VM after this dir: coding-sandbox-agent-eval-<hash>.
        self.project = work / "agent-eval"
        self.cells = self.project / "cells"
        self.endpoint = endpoint.rstrip("/")
        self.log = self.project / "sandbox.log"
        self.created = False

    def spec(self) -> str:
        domain = urllib.parse.urlsplit(self.endpoint).hostname
        if not domain:
            raise SystemExit(f"--sandbox-endpoint {self.endpoint!r} has no hostname")
        bundles = json.dumps(f"agent-{self.harness.name}")
        return (
            "# Written by scripts/llm-agent-eval.py for one tier-2 run (#1190).\n"
            "version = 1\n\n"
            "[[mounts]]\n"
            'path = "./cells"\n'
            f'mount_point = "{SANDBOX_MOUNT}"\n'
            'access = "rw"\n\n'
            "[profile]\n"
            f"bundles = [{bundles}]\n\n"
            "[secrets]\n"
            'grants = ["llm"]\n\n'
            "[network]\n"
            'mode = "restricted"\n'
            "drop_github_after_provision = true\n"
            f"internal_domains = [{json.dumps(domain)}]\n"
        )

    def _sandbox(self, *args: str, timeout: int = 1800, check: bool = True) -> int:
        """A lifecycle command, its output appended to sandbox.log (it prints the plan)."""
        with self.log.open("ab") as log:
            rc = subprocess.run(
                [self.cmd, *args, str(self.project)],
                check=False,
                stdin=subprocess.DEVNULL,
                stdout=log,
                stderr=subprocess.STDOUT,
                env=agent_env(),
                timeout=timeout,
            ).returncode
        if check and rc != 0:
            raise SystemExit(f"sandbox {args[0]} failed (exit {rc}); see {self.log}")
        return rc

    def start(self) -> dict:
        """Create the VM and describe it for run.json: what a resume must match."""
        self.project.mkdir(parents=True, exist_ok=True)
        # An interrupted invocation's cells are stale: their records are
        # either in results.jsonl already or the cell runs again.
        shutil.rmtree(self.cells, ignore_errors=True)
        self.cells.mkdir()
        (self.project / ".sandbox.toml").write_text(self.spec())
        self.log.write_bytes(b"")
        # A VM left by a killed invocation is not fresh: destroy it first.
        if self._sandbox("status", check=False) == 0:
            self.created = True
            if not self.destroy():
                raise SystemExit("a previous run's sandbox VM is still there")
        self.created = True  # before start: a half-created VM still needs destroying
        print("starting the sandbox VM ...", end=" ", file=sys.stderr, flush=True)
        self._sandbox("start", "--yes")
        print("ready", file=sys.stderr, flush=True)
        return {
            "network": "restricted",
            "endpoint": self.endpoint,
            **self.recorded_policy(),
            f"{self.harness.name}_version": self.guest_agent_version(),
        }

    def recorded_policy(self) -> dict:
        """Guest pins and bundle store paths from the launcher's own policy record."""
        match = re.search(r"^\s*Instance:\s+(\S+)", self.log.read_text(), re.MULTILINE)
        if not match:
            raise SystemExit(f"no instance name in {self.log}")
        state = Path(
            os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state"
        )
        record = state / "coding-sandbox" / f"{match[1]}.policy.json"
        policy = json.loads(record.read_text())["policy"]
        return {
            "guest_pins": {
                name: pin.get("rev")
                for name, pin in (policy.get("guest_pins") or {}).items()
            },
            "bundles": {
                b["name"]: [p["path"] for p in b.get("packages", [])]
                for b in (policy.get("profile") or {}).get("bundles", [])
            },
        }

    def guest_agent_version(self) -> str | None:
        # A login shell: a bare `exec` has no agent profile, so no agent on PATH.
        out = subprocess.run(
            [
                self.cmd,
                "exec",
                str(self.project),
                "--",
                "bash",
                "-lc",
                f"{self.harness.name} --version",
            ],
            check=False,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            env=agent_env(),
            timeout=120,
        )
        return out.stdout.strip() or None

    def guest_cell(self, cid: str) -> str:
        return f"{SANDBOX_MOUNT}/{cid}"

    def run_agent(self, model: str, cid: str, cell: Path, timeout: int) -> dict:
        """One cell through `sandbox exec`; the guest wrapper owns the deadline.

        Killing `sandbox exec` only kills the local ssh client, never the agent, so
        the wrapper applies `timeout` in the guest and reports it as exit
        124. The host waits SANDBOX_GRACE longer; if it has to stop the exec
        itself, a separate session reaps whatever the agent left running.
        """
        argv = [
            self.cmd, "exec", str(self.project), "--", "bash", "-s", "--",
            "run", self.guest_cell(cid), str(timeout),
            *self.harness.argv(self.harness.name, model),
        ]  # fmt: skip
        result = run_agent(
            argv, self.project, agent_env(), cell, timeout + SANDBOX_GRACE,
            stdin=GUEST_SCRIPT.read_bytes(), skip=self.harness.skip_events,
        )  # fmt: skip
        if result["timed_out"]:
            self.reap()
        elif result["agent_exit"] == 124:
            result["timed_out"] = True
        return result

    def reap(self) -> None:
        """Kill everything the agent account runs in the guest, from a new session."""
        out = subprocess.run(
            [self.cmd, "exec", str(self.project), "--", "bash", "-s", "--", "reap"],
            check=False,
            input=GUEST_SCRIPT.read_bytes(),
            capture_output=True,
            env=agent_env(),
            timeout=300,
        )
        if out.returncode != 0:
            raise SystemExit(
                "a timed-out cell's processes may still be running in the sandbox; "
                f"stopping the run (reap exit {out.returncode})"
            )

    def destroy(self) -> bool:
        """Remove the VM. Ctrl-C can't interrupt this: an abandoned VM keeps the GPU busy."""
        if not self.created:
            return True
        previous = signal.signal(signal.SIGINT, signal.SIG_IGN)
        try:
            rc = self._sandbox("destroy", "--yes", timeout=600, check=False)
        finally:
            signal.signal(signal.SIGINT, previous)
        if rc != 0:
            print(
                f"warning: sandbox destroy failed (exit {rc}, see {self.log}); "
                "remove the VM with `sandbox list` and `sandbox delete`",
                file=sys.stderr,
            )
            return False
        self.created = False
        return True


def run_cell(
    ns,
    run: dict,
    task: dict,
    model: str,
    trial: int,
    run_dir: Path,
    sandbox: Sandbox | None = None,
) -> dict:
    harness = HARNESSES[run_agent_name(run)]
    cid = cell_id(task["id"], model, trial)
    cell = run_dir / "cells" / cid
    if cell.exists():
        shutil.rmtree(cell)  # an interrupted attempt: start the cell over
    cell.mkdir(parents=True)
    work = Path(run["work_dir"])
    kept = work / cid
    # In the sandbox the workspace sits in the one mounted dir, beside the
    # prompt and agent config the guest wrapper reads; on the host it is the
    # kept path itself.
    guest_dir = sandbox.cells / cid if sandbox else None
    ws = guest_dir / "ws" if sandbox else kept
    saved_git = work / "git" / cid  # never mounted in the guest
    started = dt.datetime.now(dt.UTC).isoformat(timespec="seconds")
    base = seed_workspace(Path(ns.repo), task["commit"], ws)
    shutil.rmtree(saved_git, ignore_errors=True)
    shutil.copytree(ws / ".git", saved_git, symlinks=True)
    prompt = (task["dir"] / "prompt.md").read_text()
    if sandbox:
        (guest_dir / "prompt.md").write_text(prompt)
        harness.write_config(
            guest_dir / harness.config_dir, sandbox.endpoint, None, run["models"],
            run["context_tokens"], harness.guest_key,
            thinking_maps=run.get("thinking_level_maps"),
        )  # fmt: skip
        agent = sandbox.run_agent(model, cid, cell, task["timeout"])
    else:
        # A HOME of the cell's own for an agent that keeps state there
        # (opencode); pi keeps the operator's and never creates it.
        home = work / ".agent-home" / cid
        env = agent_env(**harness.host_env(work / harness.config_dir, home))
        try:
            agent = run_agent(
                [*harness.argv(getattr(ns, harness.name), model), "--", prompt],
                ws, env, cell, task["timeout"], skip=harness.skip_events,
            )  # fmt: skip
        finally:
            shutil.rmtree(home, ignore_errors=True)
    stats = harness.trace_stats(cell / "trace.jsonl")
    if sandbox and ws.resolve() != sandbox.cells.resolve() / cid / "ws":
        # The guest owns everything under the mount and could swap a parent
        # of its workspace for a link to a host path, which restore_git and
        # the grader would then act on as the operator.
        raise SystemExit(
            f"cell {cid}: the workspace path no longer resolves inside the "
            "sandbox mount (a link was planted); stopping the run"
        )
    restore_git(ws, saved_git)
    shutil.rmtree(saved_git)
    diff = capture_diff(ws, base, cell)
    graded = grade(task, ws, cell)
    # The model never got a word in (each harness says how it shows that).
    # The endpoint or harness broke, not the model, so the cell counts
    # toward neither pass nor fail and a resume runs it again.
    infra = harness.no_reply(stats, agent)
    if graded["grader_status"] == "pass":
        status = "pass"
    elif infra:
        status = "error"
    else:
        status = "fail"
    if sandbox:
        # Out of the guest's reach before the next cell runs, kept or not:
        # a later cell must not read this one's attempt.
        if ns.keep_workspaces:
            kept.parent.mkdir(parents=True, exist_ok=True)
            shutil.move(ws, kept)
        shutil.rmtree(sandbox.cells / task["id"])
    elif not ns.keep_workspaces:
        shutil.rmtree(ws, ignore_errors=True)
    return {
        "task": task["id"],
        "model": model,
        "trial": trial,
        "status": status,
        "started": started,
        **agent,
        **graded,
        **diff,
        **stats,
    }


def cell_id(task: str, model: str, trial: int) -> str:
    return f"{task}/{slug(model)}/t{trial}"


# --------------------------------------------------------------------------
# Matrix
# --------------------------------------------------------------------------


def git_head(path: Path) -> str | None:
    try:
        return subprocess.check_output(
            ["git", "-C", str(path), "rev-parse", "--short", "HEAD"],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
    except (subprocess.CalledProcessError, FileNotFoundError):
        return None


def slug(text: str) -> str:
    return re.sub(r"[^A-Za-z0-9._-]+", "_", text).strip("_")


def read_results(run_dir: Path) -> dict[str, dict]:
    """Latest line per cell: a resumed error cell's retry supersedes it."""
    latest = {}
    path = run_dir / "results.jsonl"
    if path.exists():
        for line in path.read_text().splitlines():
            if line.strip():
                rec = json.loads(line)
                latest[cell_id(rec["task"], rec["model"], rec["trial"])] = rec
    return latest


def append_result(run_dir: Path, rec: dict) -> None:
    with (run_dir / "results.jsonl").open("a") as f:
        f.write(json.dumps(rec, sort_keys=True) + "\n")
        f.flush()
        os.fsync(f.fileno())


def agent_version(binary: str) -> str | None:
    try:
        out = subprocess.run(
            [binary, "--version"],
            check=False,
            capture_output=True,
            text=True,
            timeout=30,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    return out.stdout.strip() or None


def thinking_maps_for(ns, models: list[str]) -> dict:
    """The host's thinkingLevelMap for each model under test that has one."""
    maps = json.loads(ns.thinking_maps or "{}")
    return {m: maps[m] for m in models if maps.get(m)}


def new_run(ns, fixtures: Path) -> tuple[Path, dict]:
    targets = json.loads(ns.targets) if ns.targets else {}
    target = (targets.get("targets") or {}).get(ns.alias)
    if target is None:
        raise SystemExit(f"alias {ns.alias!r} is not in this host's evalTargets")
    models = ns.model or [ns.alias]
    tasks = load_tasks(fixtures, ns.alias, ns.task or [])
    if not tasks:
        raise SystemExit(f"no coding tasks target alias {ns.alias!r}")
    stamp = dt.datetime.now(dt.UTC).strftime("%Y-%m-%dT%H%MZ")
    name = f"{stamp}-{slug(ns.host)}-{slug(ns.alias)}"
    if ns.agent != "pi":
        name += f"-{ns.agent}"
    harness = HARNESSES[ns.agent]
    # A sandboxed run records the guest's build once its VM is up.
    version = None if ns.sandbox else agent_version(getattr(ns, ns.agent))
    run_dir = fixtures / "results" / "agent" / name
    run = {
        "tier": 2,
        "host": ns.host,
        "alias": ns.alias,
        "models": models,
        "resolved": {},
        "context_tokens": target["contextTokens"],
        "thinking_level_maps": thinking_maps_for(ns, models),
        "trials": ns.trials,
        "tasks": [
            {k: t[k] for k in ("id", "commit", "difficulty", "sha256")} for t in tasks
        ],
        "started": stamp,
        "fixtures_commit": git_head(fixtures),
        "harness_commit": git_head(Path(__file__).resolve().parent),
        f"{ns.agent}_version": version,
        f"{ns.agent}_flags": list(harness.flags),
        "work_dir": str(Path(ns.work).resolve() / name),
        "sandbox": None,
        "agent": ns.agent,
        "agent_version": version,
    }
    return run_dir, run


def check_sandbox_resume(run: dict, current: dict) -> None:
    """A resumed sandboxed run must get the same guest it started with."""
    previous = run.get("sandbox")
    if not previous:
        return
    changed = sorted(
        k for k in previous.keys() | current.keys() if previous.get(k) != current.get(k)
    )
    if changed:
        raise SystemExit(
            f"the sandbox changed since this run started ({', '.join(changed)}); "
            "start a new run"
        )


def terminate(signum, frame):
    raise SystemExit(128 + signum)  # so `finally` destroys the sandbox VM


def cmd_run(ns: argparse.Namespace) -> int:
    fixtures = Path(ns.fixtures).resolve()
    if not (fixtures / "coding").is_dir():
        print(f"warning: no coding tasks under {fixtures}; skipping", file=sys.stderr)
        return 0
    key = os.environ.get("LLAMA_API_KEY") or None
    endpoint = ns.endpoint.rstrip("/")

    if ns.resume:
        run_dir = Path(ns.resume).resolve()
        run = json.loads((run_dir / "run.json").read_text())
        if run["host"] != ns.host:
            raise SystemExit(f"{run_dir} ran against {run['host']}, not {ns.host}")
        recorded = run_agent_name(run)
        if recorded != ns.agent:
            raise SystemExit(
                f"{run_dir} ran {recorded}, not {ns.agent}; resume it with "
                f"--agent {recorded} (AGENT={recorded})"
            )
        run["agent"] = recorded
        if bool(run.get("sandbox")) != ns.sandbox:
            where = "in the sandbox" if run.get("sandbox") else "on the host"
            raise SystemExit(
                f"{run_dir} ran its agent {where}; resume it the same way "
                f"({'with' if run.get('sandbox') else 'without'} --sandbox, "
                f"SANDBOX={int(bool(run.get('sandbox')))})"
            )
        print(
            f"resuming {run_dir.name}: models, tasks and trials come from its run.json",
            file=sys.stderr,
        )
        current = thinking_maps_for(ns, run["models"])
        if "thinking_level_maps" not in run:
            # A run from before the maps were recorded ran every model with
            # pi's default efforts. A template that needs a map refused
            # them with a 400, so that model's cells are errors, which a
            # resume re-runs under the map.
            run["thinking_level_maps"] = current
        elif ns.thinking_maps is not None and run["thinking_level_maps"] != current:
            raise SystemExit(
                "the models' thinkingLevelMap changed since this run started; "
                "start a new run"
            )
    else:
        run_dir, run = new_run(ns, fixtures)
    if run["thinking_level_maps"] and ns.agent != "pi":
        print(
            f"warning: thinkingLevelMap is pi's and is not applied to {ns.agent} "
            f"for {', '.join(sorted(run['thinking_level_maps']))}",
            file=sys.stderr,
        )

    tasks = load_tasks(fixtures, None, [t["id"] for t in run["tasks"]])
    by_id = {t["id"]: t for t in tasks}
    for recorded in run["tasks"]:
        if by_id[recorded["id"]]["sha256"] != recorded["sha256"]:
            raise SystemExit(
                f"task {recorded['id']} changed since this run started; "
                "start a new run rather than mixing graders"
            )

    for model in run["models"]:
        resolved = resolve_model(endpoint, key, model)
        if resolved is None:
            raise SystemExit(f"model {model!r} is not routable at {endpoint}")
        previous = run["resolved"].get(model)
        if previous and previous != resolved:
            raise SystemExit(
                f"{model!r} now resolves to {resolved}, not {previous}; start a new run"
            )
        run["resolved"][model] = resolved

    harness = HARNESSES[ns.agent]
    sandbox = None
    if ns.sandbox:
        sandbox = Sandbox(
            ns.sandbox_cmd, Path(run["work_dir"]), ns.sandbox_endpoint, ns.agent
        )
    signal.signal(signal.SIGTERM, terminate)
    try:
        if sandbox:
            current = sandbox.start()
            check_sandbox_resume(run, current)
            run["sandbox"] = current
            version = current[f"{ns.agent}_version"]
            run[f"{ns.agent}_version"] = run["agent_version"] = version
        else:
            harness.write_config(
                Path(run["work_dir"]) / harness.config_dir, endpoint, key,
                run["models"], run["context_tokens"],
                thinking_maps=run.get("thinking_level_maps"),
            )  # fmt: skip
        run_dir.mkdir(parents=True, exist_ok=True)
        (run_dir / "run.json").write_text(json.dumps(run, indent=2) + "\n")
        run_matrix(ns, run, run_dir, by_id, sandbox)
    finally:
        if sandbox:
            sandbox.destroy()

    run["finished"] = dt.datetime.now(dt.UTC).strftime("%Y-%m-%dT%H%MZ")
    (run_dir / "run.json").write_text(json.dumps(run, indent=2) + "\n")
    (run_dir / "report.md").write_text(render([(run, read_results(run_dir))]))
    # The host agent config holds the API key: always gone at the end. An
    # interrupted run leaves it for --resume, under the operator's 0700
    # cache dir. A sandboxed run never wrote one.
    work = Path(run["work_dir"])
    shutil.rmtree(work / "agent-eval", ignore_errors=True)
    if ns.keep_workspaces:
        shutil.rmtree(work / harness.config_dir, ignore_errors=True)
        shutil.rmtree(work / ".agent-home", ignore_errors=True)
    else:
        shutil.rmtree(work, ignore_errors=True)
    print(f"\nwrote {run_dir}")
    return 0


def run_matrix(ns, run: dict, run_dir: Path, by_id: dict, sandbox) -> None:
    done = read_results(run_dir)
    # Trial-major, then task, then model: an interrupted sweep has covered
    # every model on the same tasks, so its partial results still compare.
    matrix = [
        (by_id[t["id"]], model, trial)
        for trial in range(1, run["trials"] + 1)
        for t in run["tasks"]
        for model in run["models"]
    ]
    todo = [
        c
        for c in matrix
        if done.get(cell_id(c[0]["id"], c[1], c[2]), {}).get("status")
        not in ("pass", "fail")
    ]
    print(f"{run_dir}: {len(matrix) - len(todo)}/{len(matrix)} cells done", flush=True)
    for n, (task, model, trial) in enumerate(todo, 1):
        print(
            f"[{n}/{len(todo)}] {task['id']} {model} t{trial} ...", end=" ", flush=True
        )
        rec = run_cell(ns, run, task, model, trial, run_dir, sandbox)
        append_result(run_dir, rec)
        print(
            f"{rec['status']} (agent {rec['agent_s']}s"
            + (", timed out" if rec["timed_out"] else "")
            + f", {rec['turns']} turns, grader {rec['grader_status']})",
            flush=True,
        )


def cmd_validate(ns: argparse.Namespace) -> int:
    """Each grader must fail on the seed commit and pass on the reference one.

    A grader that passes untouched is free points; one that fails the merged
    change is unsolvable for the wrong reason. No model is involved, so this
    is the check to run before a new task's first sweep.
    """
    fixtures = Path(ns.fixtures).resolve()
    bad = 0
    for task in load_tasks(fixtures, None, ns.task or []):
        if not task["reference"]:
            print(f"{task['id']}: no seed.reference to validate against")
            bad += 1
            continue
        verdict = []
        for label, commit, want in (
            ("seed", task["commit"], "fail"),
            ("reference", task["reference"], "pass"),
        ):
            ws = Path(ns.work).resolve() / "validate" / task["id"] / label
            log = ws.parent / f"{label}.log"
            seed_workspace(Path(ns.repo), commit, ws)
            git(ws, "add", "-A")
            got = grade(task, ws, ws.parent)
            (ws.parent / "grader.log").rename(log)
            ok = got["grader_status"] == want
            bad += not ok
            verdict.append(
                f"{label} {got['grader_status']}"
                + ("" if ok else f" (want {want}, see {log})")
            )
            if ok:
                shutil.rmtree(ws, ignore_errors=True)
        print(f"{task['id']}: {', '.join(verdict)}", flush=True)
    return 1 if bad else 0


# --------------------------------------------------------------------------
# Report
# --------------------------------------------------------------------------


def column(run: dict, model: str, multi: bool, by_agent: bool = False) -> str:
    resolved = run["resolved"].get(model, "?")
    label = f"`{model}`" if model == resolved else f"`{model}` ({resolved})"
    if multi:
        label += f" {run['started']}"
    return f"{label} · {run_agent_name(run)}" if by_agent else label


def render(runs: list[tuple[dict, dict[str, dict]]]) -> str:
    """Public by construction: task IDs, pass counts, timings, metadata only."""
    multi = len(runs) > 1
    by_agent = len({run_agent_name(run) for run, _ in runs}) > 1
    cols = [(run, res, m) for run, res in runs for m in run["models"]]
    first = runs[0][0]
    out = [f"## Tier 2 (agentic coding): {first['host']} `{first['alias']}`", ""]
    for run, _ in runs:
        sandbox = run.get("sandbox")
        # The sandbox reaches the router through caddy on a restricted
        # network; timings across the two aren't directly comparable.
        where = (
            f"agent in sandbox ({sandbox['network']} network, {sandbox['endpoint']})"
            if sandbox
            else "agent on host"
        )
        name = run_agent_name(run)
        version = run.get("agent_version") or run.get(f"{name}_version")
        # opencode prints "opencode v2.3.0"; pi prints a bare version.
        version = str(version).removeprefix(f"{name} ")
        out.append(
            f"- run {run['started']}: fixtures `{run.get('fixtures_commit')}`, "
            f"harness `{run.get('harness_commit')}`, {name} {version}, "
            f"{run['trials']} trial(s), {where}"
        )
    if len({bool(run.get("sandbox")) for run, _ in runs}) > 1:
        out += [
            "",
            "> Sandboxed and host runs side by side: compare pass counts, not timings.",
        ]
    if by_agent:
        out += [
            "",
            (
                "> Different agents side by side: turns and tokens come from each "
                "agent's own events and count differently; compare pass counts first."
            ),
        ]
    task_ids = list(dict.fromkeys(t["id"] for run, _ in runs for t in run["tasks"]))
    difficulty = {
        t["id"]: t.get("difficulty", "") for run, _ in runs for t in run["tasks"]
    }
    task_sets = {tuple(t["id"] for t in run["tasks"]) for run, _ in runs}
    if len(task_sets) > 1:
        out += ["", "> Task sets differ between runs; totals aren't comparable."]
    out += [
        "",
        "| task | difficulty | "
        + " | ".join(column(r, m, multi, by_agent) for r, _, m in cols)
        + " |",
        "| --- | --- |" + " --- |" * len(cols),
    ]
    totals = [[0, 0, 0] for _ in cols]
    for tid in task_ids:
        cells = []
        for i, (run, res, model) in enumerate(cols):
            recs = [
                res.get(cell_id(tid, model, k)) for k in range(1, run["trials"] + 1)
            ]
            if not any(t["id"] == tid for t in run["tasks"]):
                cells.append("—")
                continue
            passed = sum(1 for r in recs if r and r["status"] == "pass")
            graded = sum(1 for r in recs if r and r["status"] in ("pass", "fail"))
            errors = sum(1 for r in recs if r and r["status"] == "error")
            pending = run["trials"] - graded - errors
            totals[i][0] += passed
            totals[i][1] += graded
            totals[i][2] += errors
            note = []
            if errors:
                note.append(f"{errors} err")
            if pending:
                note.append(f"{pending} not run")
            cells.append(
                f"{passed}/{graded}" + (f" ({', '.join(note)})" if note else "")
            )
        out.append(f"| {tid} | {difficulty[tid]} | " + " | ".join(cells) + " |")
    out.append(
        "| **total** | | "
        + " | ".join(
            f"**{p}/{g}**" + (f" ({e} err)" if e else "") for p, g, e in totals
        )
        + " |"
    )

    out += [
        "",
        (
            "| model | agent | median agent time | timeouts | median turns "
            "| median output tokens |"
        ),
        "| --- | --- | --- | --- | --- | --- |",
    ]
    for run, res, model in cols:
        recs = [
            r for r in res.values() if r["model"] == model and r["status"] != "error"
        ]
        label = f"{column(run, model, multi)} | {run_agent_name(run)}"
        if not recs:
            out.append(f"| {label} | — | — | — | — |")
            continue
        agent, turns, tokens = (
            statistics.median(r[key] for r in recs)
            for key in ("agent_s", "turns", "output_tokens")
        )
        out.append(
            f"| {label} | {agent / 60:.1f} min | "
            f"{sum(r['timed_out'] for r in recs)} | {turns:g} | {tokens:g} |"
        )
    out.append("")
    return "\n".join(out)


def cmd_report(ns: argparse.Namespace) -> int:
    runs = []
    for d in ns.runs:
        run_dir = Path(d)
        runs.append(
            (json.loads((run_dir / "run.json").read_text()), read_results(run_dir))
        )
    aliases = {(r["host"], r["alias"]) for r, _ in runs}
    if len(aliases) > 1:
        print("warning: runs cover different host/alias targets", file=sys.stderr)
    print(render(runs))
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    run = sub.add_parser("run")
    run.add_argument("--fixtures", required=True)
    run.add_argument(
        "--repo", required=True, help="git repo the tasks' seed commits are in"
    )
    run.add_argument("--alias", required=True)
    run.add_argument(
        "--targets", help="the host's myInference.published.evalTargets JSON"
    )
    run.add_argument(
        "--thinking-maps",
        help="the host's myInference.published.operator.thinkingLevelMaps JSON (default none)",
    )
    run.add_argument(
        "--model", action="append", help="router name; repeat for a matrix"
    )
    run.add_argument("--task", action="append", help="limit to a task id; repeatable")
    run.add_argument("--trials", type=int, default=1)
    run.add_argument(
        "--agent",
        choices=sorted(HARNESSES),
        default="pi",
        help="the harness the run drives (#1189); a run holds one",
    )
    run.add_argument("--pi", default="pi")
    run.add_argument("--opencode", default="opencode")
    run.add_argument("--work", required=True, help="scratch root for workspaces")
    run.add_argument("--resume", help="an interrupted run dir to finish")
    run.add_argument("--keep-workspaces", action="store_true")
    run.add_argument(
        "--sandbox",
        action="store_true",
        help="run the agent inside a coding-sandbox VM (#1190); needs --sandbox-endpoint",
    )
    run.add_argument(
        "--sandbox-endpoint",
        help="the router's HTTPS route as the guest reaches it (no /v1)",
    )
    run.add_argument("--sandbox-cmd", default="sandbox", help=argparse.SUPPRESS)
    run.add_argument("--endpoint", required=True)
    run.add_argument("--host", required=True)
    rep = sub.add_parser("report")
    rep.add_argument("runs", nargs="+")
    val = sub.add_parser("validate")
    val.add_argument("--fixtures", required=True)
    val.add_argument("--repo", required=True)
    val.add_argument("--task", action="append")
    val.add_argument("--work", required=True)
    ns = parser.parse_args(argv)
    if ns.cmd == "run" and not ns.resume and not ns.targets:
        parser.error("run needs --targets unless it is --resume")
    if ns.cmd == "run" and ns.sandbox and not ns.sandbox_endpoint:
        parser.error("--sandbox needs --sandbox-endpoint")
    return {"run": cmd_run, "report": cmd_report, "validate": cmd_validate}[ns.cmd](ns)


if __name__ == "__main__":
    sys.exit(main())
