#!/usr/bin/env python3
"""Tier-2 agentic coding eval: a coding agent attempts private tasks, hidden graders decide (#613).

Each task is a change this repo already made: a merged PR's base commit, a
prompt written like the issue that asked for it, and a hidden `test.sh` that
passes only once the change is in. The agent (pi, the harness the fleet ships,
held fixed) works in a scratch copy of the base commit with no git history,
then the grader runs against what it left behind. Pass/fail per cell, no judge.

Tasks live in the private fixtures checkout under `coding/<task-id>/`; the
fixtures README is the authority on their layout. Nothing here prints task
content. Run output goes to the fixtures repo's `results/agent/`, which is
private for the same reason the tasks are; only `report` output (task IDs,
pass counts, timings) is meant for public issues.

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
import urllib.error
import urllib.request
from pathlib import Path

PROVIDER = "eval"
TASK_FILES = ("meta.toml", "prompt.md", "test.sh")
DEFAULT_TIMEOUT = 1800
DEFAULT_GRADER_TIMEOUT = 900
DEFAULT_MAX_TOKENS = 16384
# The agent gets the operator's environment (nix, ssh, the flake cache), less
# anything that lets it reach outside the task: GitHub credentials would let it
# read the merged PR it is re-deriving, and the API key is the runner's.
SCRUBBED_ENV = ("GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "LLAMA_API_KEY")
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
        req.add_header("Authorization", f"Bearer {key}")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read())


def resolve_model(endpoint: str, key: str | None, model: str) -> str | None:
    """The GGUF a router name points at, so a result outlives alias moves."""
    try:
        listing = http_json(f"{endpoint}/v1/models", key)
    except (urllib.error.URLError, OSError):
        return None
    for entry in listing.get("data", []):
        if model == entry.get("id") or model in (entry.get("aliases") or []):
            return entry.get("id")
    return None


def write_agent_dir(
    agent_dir: Path, endpoint: str, key: str | None, models: list[str], ctx: int
) -> None:
    """A pi agent dir holding one provider: the router, every model under test.

    The key goes in a 0600 file next to it and models.json reads it with
    `!cat`, the fleet's own pattern, so it is never in the agent's environment.
    """
    agent_dir.mkdir(parents=True, exist_ok=True)
    key_file = agent_dir / "api-key"
    key_file.touch(mode=0o600)
    key_file.chmod(0o600)
    key_file.write_text(key or "none")
    provider = {
        "baseUrl": f"{endpoint}/v1",
        "api": "openai-completions",
        "apiKey": f"!cat {key_file}",
        "models": [
            {
                "id": m,
                "name": m,
                "reasoning": True,
                "contextWindow": ctx,
                "maxTokens": DEFAULT_MAX_TOKENS,
            }
            for m in models
        ],
    }
    (agent_dir / "models.json").write_text(
        json.dumps({"providers": {PROVIDER: provider}}, indent=2) + "\n"
    )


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


def pump(stream, path: Path) -> None:
    """Save pi's JSONL events, less the per-token deltas: `message_end` is authoritative."""
    with path.open("wb") as out:
        for line in stream:
            try:
                if json.loads(line).get("type") == "message_update":
                    continue
            except (json.JSONDecodeError, AttributeError):
                pass
            out.write(line)


def run_agent(
    pi: str,
    agent_dir: Path,
    model: str,
    prompt: str,
    ws: Path,
    cell: Path,
    timeout: int,
) -> dict:
    env = {k: v for k, v in os.environ.items() if k not in SCRUBBED_ENV}
    env.update(PI_CODING_AGENT_DIR=str(agent_dir), PI_OFFLINE="1", PI_TELEMETRY="0")
    argv = [pi, *PI_FLAGS, "--provider", PROVIDER, "--model", model, "--", prompt]
    started = time.monotonic()
    with (cell / "agent.stderr").open("wb") as err:
        proc = subprocess.Popen(
            argv,
            cwd=ws,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=err,
            start_new_session=True,
        )
        reader = threading.Thread(target=pump, args=(proc.stdout, cell / "trace.jsonl"))
        reader.start()
        timed_out = False
        try:
            rc = proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            rc = stop(proc)
        except BaseException:
            stop(proc)  # Ctrl-C: pi is in its own session and would carry on
            raise
        reader.join()
    return {
        "agent_exit": rc,
        "timed_out": timed_out,
        "agent_s": round(time.monotonic() - started, 1),
    }


def stop(proc: subprocess.Popen) -> int:
    """End pi and everything its bash tool started (its own process group)."""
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


def run_cell(ns, run: dict, task: dict, model: str, trial: int, run_dir: Path) -> dict:
    cid = cell_id(task["id"], model, trial)
    cell = run_dir / "cells" / cid
    if cell.exists():
        shutil.rmtree(cell)  # an interrupted attempt: start the cell over
    cell.mkdir(parents=True)
    ws = Path(run["work_dir"]) / cid
    started = dt.datetime.now(dt.UTC).isoformat(timespec="seconds")
    base = seed_workspace(Path(ns.repo), task["commit"], ws)
    prompt = (task["dir"] / "prompt.md").read_text()
    agent = run_agent(
        ns.pi, Path(run["work_dir"]) / "pi-agent", model, prompt, ws, cell,
        task["timeout"],
    )  # fmt: skip
    stats = trace_stats(cell / "trace.jsonl")
    diff = capture_diff(ws, base, cell)
    graded = grade(task, ws, cell)
    # The model never got a word in: pi failed before any reply, or every
    # reply was a provider error (pi exits 0 after retrying an unreachable
    # endpoint, with `stopReason: error` messages). The endpoint or harness
    # broke, not the model, so the cell counts toward neither pass nor fail
    # and a resume runs it again.
    infra = (
        not agent["timed_out"]
        and stats["tool_calls"] == 0
        and stats["assistant_errors"] == stats["assistant_messages"]
        and (agent["agent_exit"] != 0 or stats["assistant_errors"] > 0)
    )
    if graded["grader_status"] == "pass":
        status = "pass"
    elif infra:
        status = "error"
    else:
        status = "fail"
    if not ns.keep_workspaces:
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


def pi_version(pi: str) -> str | None:
    try:
        out = subprocess.run(
            [pi, "--version"], check=False, capture_output=True, text=True, timeout=30
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    return out.stdout.strip() or None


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
    run_dir = fixtures / "results" / "agent" / name
    run = {
        "tier": 2,
        "host": ns.host,
        "alias": ns.alias,
        "models": models,
        "resolved": {},
        "context_tokens": target["contextTokens"],
        "trials": ns.trials,
        "tasks": [
            {k: t[k] for k in ("id", "commit", "difficulty", "sha256")} for t in tasks
        ],
        "started": stamp,
        "fixtures_commit": git_head(fixtures),
        "harness_commit": git_head(Path(__file__).resolve().parent),
        "pi_version": pi_version(ns.pi),
        "pi_flags": list(PI_FLAGS),
        "work_dir": str(Path(ns.work).resolve() / name),
    }
    return run_dir, run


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
        print(
            f"resuming {run_dir.name}: models, tasks and trials come from its run.json",
            file=sys.stderr,
        )
    else:
        run_dir, run = new_run(ns, fixtures)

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
    run_dir.mkdir(parents=True, exist_ok=True)
    (run_dir / "run.json").write_text(json.dumps(run, indent=2) + "\n")
    write_agent_dir(
        Path(run["work_dir"]) / "pi-agent", endpoint, key, run["models"],
        run["context_tokens"],
    )  # fmt: skip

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
        rec = run_cell(ns, run, task, model, trial, run_dir)
        append_result(run_dir, rec)
        print(
            f"{rec['status']} (agent {rec['agent_s']}s"
            + (", timed out" if rec["timed_out"] else "")
            + f", {rec['turns']} turns, grader {rec['grader_status']})",
            flush=True,
        )

    run["finished"] = dt.datetime.now(dt.UTC).strftime("%Y-%m-%dT%H%MZ")
    (run_dir / "run.json").write_text(json.dumps(run, indent=2) + "\n")
    (run_dir / "report.md").write_text(render([(run, read_results(run_dir))]))
    # The agent dir holds the API key: always gone at the end. An interrupted
    # run leaves it for --resume, under the operator's 0700 cache dir.
    work = Path(run["work_dir"])
    shutil.rmtree(
        work if not ns.keep_workspaces else work / "pi-agent", ignore_errors=True
    )
    print(f"\nwrote {run_dir}")
    return 0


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


def column(run: dict, model: str, multi: bool) -> str:
    resolved = run["resolved"].get(model, "?")
    label = f"`{model}`" if model == resolved else f"`{model}` ({resolved})"
    return f"{label} {run['started']}" if multi else label


def render(runs: list[tuple[dict, dict[str, dict]]]) -> str:
    """Public by construction: task IDs, pass counts, timings, metadata only."""
    multi = len(runs) > 1
    cols = [(run, res, m) for run, res in runs for m in run["models"]]
    first = runs[0][0]
    out = [f"## Tier 2 (agentic coding): {first['host']} `{first['alias']}`", ""]
    for run, _ in runs:
        out.append(
            f"- run {run['started']}: fixtures `{run.get('fixtures_commit')}`, "
            f"harness `{run.get('harness_commit')}`, pi {run.get('pi_version')}, "
            f"{run['trials']} trial(s)"
        )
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
        + " | ".join(column(r, m, multi) for r, _, m in cols)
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
        "| model | median agent time | timeouts | median turns | median output tokens |",
        "| --- | --- | --- | --- | --- |",
    ]
    for run, res, model in cols:
        recs = [
            r for r in res.values() if r["model"] == model and r["status"] != "error"
        ]
        if not recs:
            out.append(f"| {column(run, model, multi)} | — | — | — | — |")
            continue
        agent, turns, tokens = (
            statistics.median(r[key] for r in recs)
            for key in ("agent_s", "turns", "output_tokens")
        )
        out.append(
            f"| {column(run, model, multi)} | {agent / 60:.1f} min | "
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
    run.add_argument("--targets", help="the host's myLlamaCpp.evalTargets JSON")
    run.add_argument(
        "--model", action="append", help="router name; repeat for a matrix"
    )
    run.add_argument("--task", action="append", help="limit to a task id; repeatable")
    run.add_argument("--trials", type=int, default=1)
    run.add_argument("--pi", default="pi")
    run.add_argument("--work", required=True, help="scratch root for workspaces")
    run.add_argument("--resume", help="an interrupted run dir to finish")
    run.add_argument("--keep-workspaces", action="store_true")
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
    return {"run": cmd_run, "report": cmd_report, "validate": cmd_validate}[ns.cmd](ns)


if __name__ == "__main__":
    sys.exit(main())
