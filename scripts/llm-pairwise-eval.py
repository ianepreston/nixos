#!/usr/bin/env python3
"""Tier-3 blinded pairwise review: a person compares challenger and incumbent (#614).

Tier 3 covers what neither a key (tier 1) nor a grader (tier 2) can score:
conversation quality, summary and tagging prose, and how well a response
keeps to a schema. A person judges, not a model: the runner generates both
models' responses to the same synthetic prompt, hides which is which, and
shows every pair twice with the positions swapped. A rubric check counts for
a model only when the person picks it in both showings. Any disagreement
between the two showings is a tie, so position bias can't create a win.

Cases live in the private fixtures checkout under
`pairwise/<category>/<case>/`, with one versioned rubric per category at
`pairwise/<category>/rubric.toml`; the fixtures README is the authority on
the layout. The prompts are synthetic, but they stay private so they don't
end up in a training corpus. Run output goes to the fixtures repo's
`results/pairwise/`; only `report` output (case IDs, check IDs, counts) is
meant for public issues.

Subcommands:
  run     call both models on every case and write a blinded run dir:
          responses under neutral names (r1/r2), the presentation order, and
          the response-to-model mapping in its own file
  review  interactive, for a person at a terminal: show each presentation
          and record A, B or tie per rubric check. Resumable; refuses once
          the mapping has been revealed
  report  once every presentation has a decision: reveal the mapping, score
          each check across the swapped pair and print the win/tie counts
"""

from __future__ import annotations

import argparse
import datetime as dt
import getpass
import hashlib
import json
import os
import random
import re
import subprocess
import sys
import time
import tomllib
import urllib.error
import urllib.request
from pathlib import Path

ROLES = ("challenger", "incumbent")
SLOTS = ("r1", "r2")
VERDICTS = {"a": "A", "b": "B", "t": "tie", "tie": "tie"}
# Blinding needs randomness the reviewer can't reproduce; nothing records a
# seed. Tests replace this with a seeded generator.
RNG: random.Random = random.SystemRandom()


# --------------------------------------------------------------------------
# Fixtures
# --------------------------------------------------------------------------


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def load_rubric(path: Path) -> dict:
    """A category's rubric: an integer version and discrete, uniquely named checks."""
    if not path.exists():
        raise SystemExit(f"{path}: missing; every category needs a rubric")
    data = tomllib.loads(path.read_text())
    version = data.get("version")
    checks = data.get("check") or []
    if not isinstance(version, int) or isinstance(version, bool):
        raise SystemExit(f"{path}: `version` must be an integer")
    if not checks:
        raise SystemExit(f"{path}: needs at least one [[check]]")
    ids = [c.get("id") for c in checks]
    if not all(isinstance(i, str) and re.fullmatch(r"[a-z0-9-]+", i) for i in ids):
        raise SystemExit(f"{path}: every check needs an `id` of [a-z0-9-]")
    if len(set(ids)) != len(ids):
        raise SystemExit(f"{path}: check ids must be unique")
    if not all(isinstance(c.get("question"), str) and c["question"] for c in checks):
        raise SystemExit(f"{path}: every check needs a `question`")
    return {
        "version": version,
        "sha256": sha256(path),
        "checks": [{"id": c["id"], "question": c["question"]} for c in checks],
    }


def load_cases(
    root: Path, alias: str, categories: list[str], only: list[str]
) -> tuple[list[dict], dict[str, dict]]:
    cases, rubrics = [], {}
    for request in sorted(root.glob("*/*/request.json")):
        case_dir = request.parent
        category = case_dir.parent.name
        cid = f"{category}/{case_dir.name}"
        if categories and category not in categories:
            continue
        if only and cid not in only and case_dir.name not in only:
            continue
        meta_path = case_dir / "meta.toml"
        meta = tomllib.loads(meta_path.read_text()) if meta_path.exists() else {}
        if meta.get("retired"):
            continue
        if meta.get("alias") != alias:
            if not meta.get("alias"):
                print(f"skip {cid}: no alias in meta.toml", file=sys.stderr)
            continue
        if category not in rubrics:
            rubrics[category] = load_rubric(root / category / "rubric.toml")
        cases.append(
            {
                "id": cid,
                "category": category,
                "request": json.loads(request.read_bytes()),
                "request_sha256": sha256(request),
            }
        )
    return cases, rubrics


# --------------------------------------------------------------------------
# Generating
# --------------------------------------------------------------------------


def http_json(url: str, key: str | None, body: dict | None = None, timeout: int = 900):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method="POST" if data else "GET")
    req.add_header("Content-Type", "application/json")
    if key:
        req.add_header("Authorization", f"Bearer {key}")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read())


def resolve_model(endpoint: str, key: str | None, model: str) -> str | None:
    """The GGUF a router name points at, so a result outlives alias moves."""
    try:
        listing = http_json(f"{endpoint}/v1/models", key, timeout=30)
    except (urllib.error.URLError, OSError):
        return None
    for entry in listing.get("data", []):
        if model == entry.get("id") or model in (entry.get("aliases") or []):
            return entry.get("id")
    return None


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


def response_path(run_dir: Path, cid: str, slot: str) -> Path:
    return run_dir / "responses" / f"{cid.replace('/', '--')}--{slot}.json"


def presentation_order(case_ids: list[str]) -> list[dict]:
    """Every case twice, swapped: two shuffled passes, so a pair is never adjacent."""
    first = list(case_ids)
    RNG.shuffle(first)
    flip = {cid: RNG.random() < 0.5 for cid in first}
    second = list(first)
    RNG.shuffle(second)
    if len(second) > 1 and second[0] == first[-1]:
        second = second[1:] + second[:1]
    out = []
    for cid, swapped in [(c, flip[c]) for c in first] + [
        (c, not flip[c]) for c in second
    ]:
        left, right = ("r2", "r1") if swapped else ("r1", "r2")
        out.append(
            {"id": f"p{len(out) + 1:02d}", "case": cid, "left": left, "right": right}
        )
    return out


def call(endpoint: str, key: str | None, body: dict) -> tuple[dict, dict]:
    started = time.monotonic()
    try:
        response, error = http_json(f"{endpoint}/v1/chat/completions", key, body), None
    except urllib.error.HTTPError as exc:
        response, error = {}, f"HTTP {exc.code}"
    except (urllib.error.URLError, OSError) as exc:
        response, error = {}, f"{type(exc).__name__}: {exc}"
    choice = (response.get("choices") or [{}])[0]
    stats = {
        "wall_s": round(time.monotonic() - started, 2),
        "error": error,
        "finish_reason": choice.get("finish_reason"),
        "completion_tokens": (response.get("usage") or {}).get("completion_tokens"),
    }
    return (response if error is None else {"error": error}), stats


def cmd_run(ns: argparse.Namespace) -> int:
    fixtures = Path(ns.fixtures).resolve()
    root = fixtures / "pairwise"
    if not root.is_dir():
        print(f"warning: no pairwise cases under {fixtures}; skipping", file=sys.stderr)
        return 0
    cases, rubrics = load_cases(root, ns.alias, ns.category or [], ns.case or [])
    if not cases:
        print(f"no pairwise cases target alias {ns.alias!r}", file=sys.stderr)
        return 1

    key = os.environ.get("LLAMA_API_KEY") or None
    endpoint = ns.endpoint.rstrip("/")
    models = {"challenger": ns.model, "incumbent": ns.incumbent or ns.alias}
    resolved = {}
    for role, model in models.items():
        resolved[role] = resolve_model(endpoint, key, model)
        if resolved[role] is None:
            print(f"model {model!r} is not routable at {endpoint}", file=sys.stderr)
            return 1
    if resolved["challenger"] == resolved["incumbent"]:
        print(
            f"challenger and incumbent are both {resolved['challenger']}; "
            "nothing to compare",
            file=sys.stderr,
        )
        return 1

    stamp = dt.datetime.now(dt.UTC).strftime("%Y-%m-%dT%H%MZ")
    run_dir = (
        root.parent
        / "results"
        / "pairwise"
        / f"{stamp}-{slug(ns.host)}-{slug(ns.alias)}"
    )
    (run_dir / "responses").mkdir(parents=True)

    # Which slot holds which model, per case. Only `report` reads this file.
    mapping = {}
    for case in cases:
        roles = list(ROLES)
        RNG.shuffle(roles)
        mapping[case["id"]] = {"slots": dict(zip(SLOTS, roles)), "stats": {}}

    # One model at a time: the router holds one resident model, and
    # alternating would reload weights on every request. Which goes first is
    # random, so timing order says nothing about the slots.
    order = list(ROLES)
    RNG.shuffle(order)
    for role in order:
        for case in cases:
            slot = next(s for s, r in mapping[case["id"]]["slots"].items() if r == role)
            # cache_prompt off: the second model gets the same prompt, and a
            # cache hit is not what production sees.
            body = dict(
                case["request"], model=models[role], stream=False, cache_prompt=False
            )
            response, stats = call(endpoint, key, body)
            response_path(run_dir, case["id"], slot).write_text(
                json.dumps(response, indent=2) + "\n"
            )
            mapping[case["id"]]["stats"][slot] = stats
            # Role and case only, never the slot: the operator watching this
            # may be the reviewer.
            print(
                f"{role:<10} {case['id']}: {stats['wall_s']}s"
                + (f" ({stats['error']})" if stats["error"] else "")
            )

    presentations = presentation_order([c["id"] for c in cases])
    run = {
        "tier": 3,
        "host": ns.host,
        "alias": ns.alias,
        "models": models,
        "resolved": resolved,
        "started": stamp,
        "fixtures_commit": git_head(fixtures),
        "harness_commit": git_head(Path(__file__).resolve().parent),
        "rubrics": rubrics,
        "cases": [
            {k: c[k] for k in ("id", "category", "request_sha256")} for c in cases
        ],
    }
    (run_dir / "run.json").write_text(json.dumps(run, indent=2) + "\n")
    (run_dir / "presentations.json").write_text(
        json.dumps(presentations, indent=2) + "\n"
    )
    (run_dir / "mapping.json").write_text(json.dumps(mapping, indent=2) + "\n")
    print(
        f"\nwrote {run_dir}\n{len(presentations)} presentations to review; "
        "don't open mapping.json before the report"
    )
    return 0


# --------------------------------------------------------------------------
# Reviewing
# --------------------------------------------------------------------------


def text_of(content: object) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for part in content:
            if isinstance(part, dict) and part.get("type") == "text":
                parts.append(part.get("text", ""))
            elif isinstance(part, dict):
                parts.append(f"[{part.get('type', 'part')}]")
        return "\n".join(parts)
    return "" if content is None else json.dumps(content)


def render_request(request: dict) -> str:
    out = []
    for msg in request.get("messages", []):
        out.append(f"--- {msg.get('role', '?')} ---")
        out.append(text_of(msg.get("content")))
        for tc in msg.get("tool_calls") or []:
            fn = tc.get("function") or {}
            out.append(f"→ {fn.get('name')}({fn.get('arguments', '')})")
    tools = request.get("tools") or []
    if tools:
        out.append("--- tools offered ---")
        for tool in tools:
            fn = tool.get("function") or {}
            out.append(f"- {fn.get('name')}: {fn.get('description', '')}".rstrip(": "))
    fmt = request.get("response_format")
    if fmt:
        out.append("--- response_format ---")
        out.append(json.dumps(fmt, indent=2))
    return "\n".join(out)


def render_response(response: dict) -> str:
    """What the app would act on. Reasoning is left out: users never see it."""
    if "error" in response and "choices" not in response:
        return f"[no response: {response['error']}]"
    choice = (response.get("choices") or [{}])[0]
    msg = choice.get("message") or {}
    out = []
    content = text_of(msg.get("content")).strip()
    if content:
        out.append(content)
    for tc in msg.get("tool_calls") or []:
        fn = tc.get("function") or {}
        args = fn.get("arguments", "")
        try:
            args = json.dumps(json.loads(args), indent=2)
        except (TypeError, ValueError):
            pass
        out.append(f"→ tool call {fn.get('name')}({args})")
    if not out:
        out.append("[empty reply]")
    if choice.get("finish_reason") == "length":
        out.append("[cut off: ran out of tokens]")
    return "\n".join(out)


def render_presentation(
    pres: dict, position: str, request: dict, left: dict, right: dict, rubric: dict
) -> str:
    rule = "=" * 72
    checks = "\n".join(f"- {c['id']}: {c['question']}" for c in rubric["checks"])
    return "\n".join(
        [
            rule,
            f"{pres['id']} ({position}) · case {pres['case']} · rubric v{rubric['version']}",
            rule,
            render_request(request),
            "",
            "#" * 30 + " Response A " + "#" * 30,
            render_response(left),
            "",
            "#" * 30 + " Response B " + "#" * 30,
            render_response(right),
            "",
            "Checks:",
            checks,
            "",
        ]
    )


def read_decisions(run_dir: Path) -> dict[str, dict]:
    """Latest line per presentation: a redo supersedes the earlier decision."""
    latest = {}
    path = run_dir / "decisions.jsonl"
    if path.exists():
        for line in path.read_text().splitlines():
            if line.strip():
                rec = json.loads(line)
                latest[rec["presentation"]] = rec
    return latest


def append_decision(run_dir: Path, rec: dict) -> None:
    with (run_dir / "decisions.jsonl").open("a") as f:
        f.write(json.dumps(rec, sort_keys=True) + "\n")
        f.flush()
        os.fsync(f.fileno())


def load_for_review(run_dir: Path, fixtures: Path) -> tuple[dict, dict[str, dict]]:
    """The run plus each case's request, refusing if a request or rubric changed."""
    run = json.loads((run_dir / "run.json").read_text())
    root = fixtures / "pairwise"
    for category, rubric in run["rubrics"].items():
        path = root / category / "rubric.toml"
        if not path.exists() or sha256(path) != rubric["sha256"]:
            raise SystemExit(
                f"rubric {category} changed since this run was generated; "
                "a changed rubric invalidates the run, so start a new one"
            )
    requests = {}
    for case in run["cases"]:
        path = root / case["id"] / "request.json"
        if not path.exists() or sha256(path) != case["request_sha256"]:
            raise SystemExit(f"case {case['id']} changed since this run was generated")
        requests[case["id"]] = json.loads(path.read_text())
    return run, requests


def review(
    run_dir: Path,
    fixtures: Path,
    reviewer: str,
    ask=input,
    show=print,
    redo: list[str] | None = None,
) -> int:
    if (run_dir / "revealed.json").exists():
        raise SystemExit(
            "the mapping for this run has been revealed; a review now isn't blind"
        )
    run, requests = load_for_review(run_dir, fixtures)
    category = {c["id"]: c["category"] for c in run["cases"]}
    presentations = json.loads((run_dir / "presentations.json").read_text())
    decided = read_decisions(run_dir)
    if redo:
        unknown = set(redo) - {p["id"] for p in presentations}
        if unknown:
            raise SystemExit(f"no such presentation: {', '.join(sorted(unknown))}")
        todo = [p for p in presentations if p["id"] in redo]
    else:
        todo = [p for p in presentations if p["id"] not in decided]
    if not todo:
        show(f"all {len(presentations)} presentations are decided; run the report")
        return 0
    position = {p["id"]: i for i, p in enumerate(presentations, start=1)}
    for pres in todo:
        rubric = run["rubrics"][category[pres["case"]]]
        left, right = (
            json.loads(response_path(run_dir, pres["case"], pres[side]).read_text())
            for side in ("left", "right")
        )
        text = render_presentation(
            pres,
            f"{position[pres['id']]}/{len(presentations)}",
            requests[pres["case"]],
            left,
            right,
            rubric,
        )
        while True:
            show(text)
            verdicts = {}
            for check in rubric["checks"]:
                while check["id"] not in verdicts:
                    answer = (
                        ask(
                            f"[{check['id']}] {check['question']}\n"
                            "  a / b / t(ie), v(iew again), q(uit): "
                        )
                        .strip()
                        .lower()
                    )
                    if answer in VERDICTS:
                        verdicts[check["id"]] = VERDICTS[answer]
                    elif answer == "v":
                        show(text)
                    elif answer == "q":
                        show(f"stopped; {pres['id']} not saved")
                        return 0
            summary = ", ".join(f"{k}={v}" for k, v in verdicts.items())
            answer = ask(f"{pres['id']}: {summary}\n  save (enter), r(edo), q(uit): ")
            answer = answer.strip().lower()
            if answer == "q":
                show(f"stopped; {pres['id']} not saved")
                return 0
            if answer != "r":
                break
        append_decision(
            run_dir,
            {
                "presentation": pres["id"],
                "verdicts": verdicts,
                "reviewer": reviewer,
                "at": dt.datetime.now(dt.UTC).isoformat(timespec="seconds"),
            },
        )
    remaining = len(presentations) - len(read_decisions(run_dir))
    show(
        f"{remaining} presentation(s) left"
        if remaining
        else "every presentation is decided; run the report"
    )
    return 0


def cmd_review(ns: argparse.Namespace) -> int:
    if not (sys.stdin.isatty() and sys.stdout.isatty()):
        print(
            "review takes a person's decisions at a terminal; it won't read piped input",
            file=sys.stderr,
        )
        return 1
    return review(
        Path(ns.run),
        Path(ns.fixtures).resolve(),
        ns.reviewer or getpass.getuser(),
        redo=ns.redo,
    )


# --------------------------------------------------------------------------
# Reporting
# --------------------------------------------------------------------------


def missing_decisions(run: dict, presentations: list[dict], decided: dict) -> list[str]:
    category = {c["id"]: c["category"] for c in run["cases"]}
    missing = []
    for pres in presentations:
        checks = [c["id"] for c in run["rubrics"][category[pres["case"]]]["checks"]]
        got = (decided.get(pres["id"]) or {}).get("verdicts") or {}
        if any(got.get(c) not in ("A", "B", "tie") for c in checks):
            missing.append(pres["id"])
    return missing


def score(run: dict, presentations: list[dict], decided: dict, mapping: dict) -> dict:
    """Per case and check: the role both showings picked, else tie or split."""
    category = {c["id"]: c["category"] for c in run["cases"]}
    picks: dict[str, dict[str, list]] = {}
    for pres in presentations:
        slots = mapping[pres["case"]]["slots"]
        side = {"A": slots[pres["left"]], "B": slots[pres["right"]], "tie": None}
        for check, verdict in decided[pres["id"]]["verdicts"].items():
            picks.setdefault(pres["case"], {}).setdefault(check, []).append(
                side[verdict]
            )
    cases = {}
    for case in run["cases"]:
        cid = case["id"]
        checks = {}
        for check in run["rubrics"][category[cid]]["checks"]:
            first, second = picks[cid][check["id"]]
            if first == second:
                checks[check["id"]] = first or "tie"
            else:
                checks[check["id"]] = "split"
        wins = {role: sum(v == role for v in checks.values()) for role in ROLES}
        if wins["challenger"] > wins["incumbent"]:
            result = "challenger"
        elif wins["incumbent"] > wins["challenger"]:
            result = "incumbent"
        else:
            result = "tie"
        cases[cid] = {"category": category[cid], "checks": checks, "result": result}
    totals = {k: sum(c["result"] == k for c in cases.values()) for k in (*ROLES, "tie")}
    return {"cases": cases, "totals": totals}


def render(run: dict, scored: dict, mapping: dict, reviewers: list[str]) -> str:
    """Public by construction: case IDs, rubric check IDs and counts only."""
    m, r = run["models"], run["resolved"]

    def model(role: str) -> str:
        return f"`{m[role]}`" if m[role] == r[role] else f"`{m[role]}` ({r[role]})"

    rubrics = ", ".join(f"`{k}` v{v['version']}" for k, v in run["rubrics"].items())
    out = [
        f"## Tier 3 (blinded pairwise review): {run['host']} `{run['alias']}`",
        "",
        (
            f"- run {run['started']}: challenger {model('challenger')}, incumbent "
            f"{model('incumbent')}; fixtures `{run.get('fixtures_commit')}`, harness "
            f"`{run.get('harness_commit')}`"
        ),
        f"- reviewed by {', '.join(f'`{x}`' for x in reviewers)}; rubrics {rubrics}",
        (
            "- each case was shown twice with the responses swapped; a check counts "
            "for a model only when both showings picked it. A disagreement is a tie, "
            "counted as `split`"
        ),
    ]
    errors = {
        role: sum(
            1
            for entry in mapping.values()
            for slot, stats in entry["stats"].items()
            if entry["slots"][slot] == role and stats.get("error")
        )
        for role in ROLES
    }
    if any(errors.values()):
        out.append(
            f"- responses that failed and were reviewed as such: challenger "
            f"{errors['challenger']}, incumbent {errors['incumbent']}"
        )
    out += [
        "",
        "| case | challenger checks | incumbent checks | ties (split) | result |",
        "| --- | --- | --- | --- | --- |",
    ]
    for cid, case in scored["cases"].items():
        vals = list(case["checks"].values())
        split = vals.count("split")
        ties = vals.count("tie") + split
        out.append(
            f"| {cid} | {vals.count('challenger')} | {vals.count('incumbent')} | "
            f"{ties} ({split}) | {case['result']} |"
        )
    t = scored["totals"]
    n = len(scored["cases"])
    out += [
        "",
        (
            f"**Challenger wins {t['challenger']} of {n} cases "
            f"({100 * t['challenger'] / n:.0f}%); incumbent wins {t['incumbent']}; "
            f"{t['tie']} tied.**"
        ),
        "",
        "| check | challenger | incumbent | tie | split |",
        "| --- | --- | --- | --- | --- |",
    ]
    for category, rubric in run["rubrics"].items():
        for check in rubric["checks"]:
            vals = [
                c["checks"][check["id"]]
                for c in scored["cases"].values()
                if c["category"] == category
            ]
            out.append(
                f"| {category}/{check['id']} | {vals.count('challenger')} | "
                f"{vals.count('incumbent')} | {vals.count('tie')} | "
                f"{vals.count('split')} |"
            )
    out.append("")
    return "\n".join(out)


def cmd_report(ns: argparse.Namespace) -> int:
    rc = 0
    for d in ns.runs:
        run_dir = Path(d)
        run = json.loads((run_dir / "run.json").read_text())
        presentations = json.loads((run_dir / "presentations.json").read_text())
        decided = read_decisions(run_dir)
        missing = missing_decisions(run, presentations, decided)
        if missing:
            print(
                f"{run_dir}: {len(missing)} presentation(s) still need a decision "
                f"({', '.join(missing)}); the mapping stays hidden until then",
                file=sys.stderr,
            )
            rc = 1
            continue
        revealed = run_dir / "revealed.json"
        if not revealed.exists():
            revealed.write_text(
                json.dumps(
                    {"at": dt.datetime.now(dt.UTC).isoformat(timespec="seconds")}
                )
                + "\n"
            )
        mapping = json.loads((run_dir / "mapping.json").read_text())
        scored = score(run, presentations, decided, mapping)
        reviewers = sorted({d["reviewer"] for d in decided.values()})
        text = render(run, scored, mapping, reviewers)
        (run_dir / "report.md").write_text(text)
        (run_dir / "report.json").write_text(
            json.dumps({**scored, "reviewers": reviewers}, indent=2) + "\n"
        )
        print(text)
    return rc


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    run = sub.add_parser("run")
    run.add_argument("--fixtures", required=True)
    run.add_argument("--alias", required=True, help="cases whose meta.toml targets it")
    run.add_argument("--model", required=True, help="the challenger's router name")
    run.add_argument("--incumbent", help="router name (default: the alias)")
    run.add_argument("--category", action="append", help="limit to a category")
    run.add_argument("--case", action="append", help="limit to a case id")
    run.add_argument("--endpoint", required=True, help="llama-server base URL, no /v1")
    run.add_argument("--host", required=True, help="label for the results")
    rev = sub.add_parser("review")
    rev.add_argument("--fixtures", required=True)
    rev.add_argument("--reviewer", help="handle to record (default: $USER)")
    rev.add_argument(
        "--redo", action="append", help="review a decided presentation again"
    )
    rev.add_argument("run", help="run dir under results/pairwise")
    rep = sub.add_parser("report")
    rep.add_argument("runs", nargs="+", help="run dirs under results/pairwise")
    ns = parser.parse_args(argv)
    return {"run": cmd_run, "review": cmd_review, "report": cmd_report}[ns.cmd](ns)


if __name__ == "__main__":
    sys.exit(main())
