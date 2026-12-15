#!/usr/bin/env python3
"""Local, worktree-shared task records and reservations.

Only `reconcile` reads GitHub (through `gh`) and the worktree list; every other
command runs nothing but `git rev-parse` to locate the database.
"""

import argparse
import json
import os
import re
import sqlite3
import subprocess
import sys
from contextlib import closing
from pathlib import Path

STATUSES = (
    "queued",
    "ready",
    "implementing",
    "reviewing",
    "awaiting_validation",
    "validating",
    "awaiting_decision",
    "awaiting_manual",
    "blocked",
    "ready_to_merge",
    "merged",
    "rolled_out",
    "obsolete",
)
TERMINAL = {"merged", "rolled_out", "obsolete"}
PR_FIELDS = (
    "number,url,state,mergedAt,closedAt,headRefOid,headRefName,isCrossRepository"
)
SCHEMA = """
CREATE TABLE IF NOT EXISTS supervisor (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    owner TEXT NOT NULL,
    max_active INTEGER NOT NULL,
    max_workers INTEGER NOT NULL,
    data TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS tasks (
    issue INTEGER PRIMARY KEY,
    status TEXT NOT NULL,
    data TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS claims (
    resource TEXT PRIMARY KEY,
    issue INTEGER NOT NULL REFERENCES tasks(issue)
);
CREATE TABLE IF NOT EXISTS events (
    id INTEGER PRIMARY KEY,
    at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    owner TEXT NOT NULL,
    command TEXT NOT NULL,
    data TEXT NOT NULL
);
"""


def positive(value):
    number = int(value)
    if number < 1:
        raise argparse.ArgumentTypeError("issue must be a positive integer")
    return number


def database_path(repo):
    common = subprocess.check_output(
        [
            "git",
            "-C",
            str(repo),
            "rev-parse",
            "--path-format=absolute",
            "--git-common-dir",
        ],
        text=True,
        stderr=subprocess.PIPE,
    ).strip()
    return Path(common) / "software-factory" / "state.sqlite3"


def snapshot(db):
    supervisor = db.execute("SELECT * FROM supervisor").fetchone()
    return {
        "supervisor": (
            {**dict(supervisor), "data": json.loads(supervisor["data"])}
            if supervisor
            else None
        ),
        "tasks": [
            {
                "issue": row["issue"],
                "status": row["status"],
                "data": json.loads(row["data"]),
            }
            for row in db.execute("SELECT * FROM tasks ORDER BY issue")
        ],
        "claims": [
            dict(row) for row in db.execute("SELECT * FROM claims ORDER BY resource")
        ],
        "events": [
            {**dict(row), "data": json.loads(row["data"])}
            for row in db.execute("SELECT * FROM events ORDER BY id DESC LIMIT 20")
        ][::-1],
    }


def brief_task(row):
    """One line per task: issue, status, PR URL and each child's state."""
    data = json.loads(row["data"])
    children = [
        f"{name}={child.get('state', '?')}"
        if isinstance(child, dict)
        else f"{name}=unstructured"
        for name, child in section(data, "children").items()
    ]
    url = section(data, "pr").get("url") or "-"
    return f"{row['issue']} {row['status']} {url} {','.join(children) or '-'}"


def brief_snapshot(db):
    """Snapshot without metadata blobs: supervisor limits, every claim,
    non-terminal tasks and the last 5 events' identifying fields."""
    supervisor = db.execute(
        "SELECT owner, max_active, max_workers FROM supervisor"
    ).fetchone()
    events = []
    for row in db.execute("SELECT * FROM events ORDER BY id DESC LIMIT 5"):
        data = json.loads(row["data"])
        event = {key: row[key] for key in ("id", "at", "owner", "command")}
        if isinstance(data, dict):
            event.update(
                {
                    key: data[key]
                    for key in ("issue", "status", "resource", "created_task")
                    if key in data
                }
            )
        events.append(event)
    return {
        "supervisor": dict(supervisor) if supervisor else None,
        "claims": [
            dict(row) for row in db.execute("SELECT * FROM claims ORDER BY resource")
        ],
        "tasks": [
            brief_task(row)
            for row in db.execute("SELECT * FROM tasks ORDER BY issue")
            if row["status"] not in TERMINAL
        ],
        "events": events[::-1],
    }


def count_claims(db, prefix):
    return db.execute(
        "SELECT count(*) FROM claims WHERE resource LIKE ?", (prefix + ":%",)
    ).fetchone()[0]


def check_limits(db, max_active, max_workers):
    if count_claims(db, "issue") > max_active:
        raise ValueError("active issue claims exceed the requested limit")
    if count_claims(db, "worker") > max_workers:
        raise ValueError("worker claims exceed the requested limit")


def claim(db, args, supervisor):
    resource = args.resource
    issue_match = re.fullmatch(r"issue:([1-9][0-9]*)", resource)
    worker_match = re.fullmatch(r"worker:[A-Za-z0-9_.-]+", resource)
    if not (issue_match or worker_match or resource in {"validation", "build"}):
        raise ValueError(
            "resource must be issue:<number>, worker:<token>, build or validation"
        )
    issue = int(issue_match[1]) if issue_match else args.issue
    if issue is None or (args.issue is not None and args.issue != issue):
        raise ValueError("claim needs a matching --issue")
    created = False
    if not db.execute("SELECT 1 FROM tasks WHERE issue = ?", (issue,)).fetchone():
        if not issue_match:
            raise ValueError("claim the issue before its workers/build/validation")
        # A failed claim rolls the whole transaction back, task included.
        db.execute("INSERT INTO tasks VALUES (?, 'queued', '{}')", (issue,))
        created = True
    existing = db.execute(
        "SELECT issue FROM claims WHERE resource = ?", (resource,)
    ).fetchone()
    if existing:
        raise ValueError(f"{resource} is already reserved for issue {existing[0]}")
    if (
        not issue_match
        and not db.execute(
            "SELECT 1 FROM claims WHERE resource = ?", (f"issue:{issue}",)
        ).fetchone()
    ):
        raise ValueError("claim the issue before its workers/build/validation")
    db.execute("INSERT INTO claims VALUES (?, ?)", (resource, issue))
    check_limits(db, supervisor["max_active"], supervisor["max_workers"])
    result = {"resource": resource, "issue": issue}
    if created:
        result["created_task"] = True
    return result


def release(db, resource):
    existing = db.execute(
        "SELECT issue FROM claims WHERE resource = ?", (resource,)
    ).fetchone()
    if not existing:
        raise ValueError("resource is not reserved")
    if (
        resource.startswith("issue:")
        and db.execute(
            "SELECT 1 FROM claims WHERE issue = ? AND resource != ?",
            (existing[0], resource),
        ).fetchone()
    ):
        raise ValueError("issue still has worker/build/validation claims")
    db.execute("DELETE FROM claims WHERE resource = ?", (resource,))
    return {"resource": resource, "issue": existing[0]}


def mutate(db, args):
    if not args.owner or not args.owner.strip():
        raise ValueError(
            "mutations require --owner with a unique supervisor/session ID"
        )
    supervisor = db.execute("SELECT * FROM supervisor").fetchone()
    if args.command == "init":
        if supervisor:
            if (
                supervisor["owner"],
                supervisor["max_active"],
                supervisor["max_workers"],
            ) != (
                args.owner,
                args.max_active,
                args.max_workers,
            ):
                raise ValueError(
                    "already initialized; inspect state before takeover or limits"
                )
        else:
            db.execute(
                "INSERT INTO supervisor VALUES (1, ?, ?, ?, '{}')",
                (args.owner, args.max_active, args.max_workers),
            )
        return {"initialized": True}
    if not supervisor:
        raise ValueError("initialize the supervisor first")
    if args.command == "takeover":
        if supervisor["owner"] != args.previous_owner:
            raise ValueError("previous owner no longer matches; reread state")
        db.execute("UPDATE supervisor SET owner = ? WHERE id = 1", (args.owner,))
        return {"previous_owner": args.previous_owner, "owner": args.owner}
    if supervisor["owner"] != args.owner:
        raise ValueError("not the recorded supervisor; inspect state before takeover")
    if args.command == "limits":
        check_limits(db, args.max_active, args.max_workers)
        db.execute(
            "UPDATE supervisor SET max_active = ?, max_workers = ? WHERE id = 1",
            (args.max_active, args.max_workers),
        )
        return {"max_active": args.max_active, "max_workers": args.max_workers}
    if args.command in {"plan", "task"}:
        incoming = json.loads(args.data_file.read_text()) if args.data_file else {}
        if not isinstance(incoming, dict):
            raise ValueError("data must be a JSON object")
        if args.command == "plan":
            data = json.loads(supervisor["data"])
            data.update(incoming)
            db.execute(
                "UPDATE supervisor SET data = ? WHERE id = 1", (json.dumps(data),)
            )
            return incoming
        existing = db.execute(
            "SELECT * FROM tasks WHERE issue = ?", (args.issue,)
        ).fetchone()
        data = json.loads(existing["data"]) if existing else {}
        data.update(incoming)
        status = args.status or (existing["status"] if existing else "queued")
        db.execute(
            "INSERT INTO tasks VALUES (?, ?, ?) ON CONFLICT(issue) DO UPDATE SET "
            "status = excluded.status, data = excluded.data",
            (args.issue, status, json.dumps(data)),
        )
        return {"issue": args.issue, "status": status, "data": incoming}
    if args.command == "claim":
        return claim(db, args, supervisor)
    if args.command == "release":
        return release(db, args.resource)
    raise ValueError("unknown command")


def require_schema(db):
    version = db.execute("PRAGMA user_version").fetchone()[0]
    if version != 1:
        raise ValueError(
            f"unsupported state schema {version}; preserve the database and "
            "reconcile with its originating helper before continuing"
        )


def require_owner(db, owner):
    if not owner or not owner.strip():
        raise ValueError(
            "mutations require --owner with a unique supervisor/session ID"
        )
    supervisor = db.execute("SELECT owner FROM supervisor").fetchone()
    if not supervisor:
        raise ValueError("initialize the supervisor first")
    if supervisor[0] != owner:
        raise ValueError("not the recorded supervisor; inspect state before takeover")


def command(argv, cwd):
    return subprocess.run(
        argv, cwd=cwd, check=True, capture_output=True, text=True
    ).stdout


def gh(args, *argv):
    repo = ("--repo", f"github.com/{args.github_repo}")
    return json.loads(
        command(["gh", "pr", *argv, *repo, "--json", PR_FIELDS], args.repo) or "null"
    )


def section(data, key):
    value = data.get(key)
    return value if isinstance(value, dict) else {}


def find_pr(args, data):
    """Return (source, pr, reason); pr is None when nothing decides the task."""
    url = section(data, "pr").get("url")
    if url:
        return "pr.url", gh(args, "view", url), None
    branch = section(data, "packet").get("branch")
    if not branch:
        return None, None, "no pr.url or packet.branch recorded"
    prs = [
        pr
        for pr in gh(args, "list", "--head", branch, "--state", "all") or []
        if not pr.get("isCrossRepository") and pr.get("headRefName") == branch
    ]
    # Any open PR on the branch keeps the task live, even beside older closed ones.
    open_prs = [pr for pr in prs if pr["state"] == "OPEN"]
    if open_prs:
        return "packet.branch", open_prs[0], None
    if len(prs) == 1:
        return "packet.branch", prs[0], None
    if prs:
        found = ", ".join(f"{pr['url']} ({pr['state'].lower()})" for pr in prs)
        return (
            "packet.branch",
            None,
            f"several PRs for {branch}; record pr.url: {found}",
        )
    return "packet.branch", None, f"no PR for branch {branch}"


def recorded_head_differs(data, pr):
    match = re.match(r"[0-9a-f]{7,40}\b", str(section(data, "pr").get("head", "")))
    if match and not pr["headRefOid"].startswith(match[0]):
        return {"recorded": match[0], "final": pr["headRefOid"]}
    return None


def unfinished_children(data):
    stop, unstructured = [], []
    for name, child in section(data, "children").items():
        if not isinstance(child, dict):
            unstructured.append(name)
        elif not str(child.get("state", "")).startswith(("done", "stopped-unverified")):
            stop.append(name)
    return stop, unstructured


def task_claims(db, issue):
    return [
        row[0]
        for row in db.execute(
            "SELECT resource FROM claims WHERE issue = ? ORDER BY resource", (issue,)
        )
    ]


def claim_plan(claims):
    """Split a settled task's claims into (releasable, unresolved).

    A merged or closed PR proves neither that a child stopped, that a build
    finished, nor that the validation host is safe, so worker/build/validation
    claims stay for the supervisor to `release` after confirming them. The
    issue claim goes only once nothing depends on it, as `release` requires.
    """
    unresolved = [resource for resource in claims if not resource.startswith("issue:")]
    releasable = [] if unresolved else [r for r in claims if r.startswith("issue:")]
    return releasable, unresolved


def observe(args, db, row):
    data = json.loads(row["data"])
    claims = task_claims(db, row["issue"])
    entry = {"issue": row["issue"], "status": row["status"], "action": None}
    try:
        source, pr, reason = find_pr(args, data)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        detail = getattr(error, "stderr", None) or str(error)
        entry["error"] = (
            detail.strip().splitlines()[-1] if detail.strip() else "gh failed"
        )
        return entry, data, claims
    if source:
        entry["source"] = source
    if reason:
        entry["reason"] = reason
    if not pr:
        return entry, data, claims
    found = {
        "number": pr["number"],
        "url": pr["url"],
        "state": pr["state"],
        "merged_at": pr.get("mergedAt"),
        "closed_at": pr.get("closedAt") if pr["state"] == "CLOSED" else None,
        "final_head": pr["headRefOid"],
    }
    entry["pr"] = {key: value for key, value in found.items() if value is not None}
    changed = recorded_head_differs(data, pr)
    if changed:
        entry["head_changed"] = changed
    if pr["state"] == "OPEN":
        entry["reason"] = "PR is open; task and claims untouched"
        return entry, data, claims
    entry["action"] = "merged" if pr["state"] == "MERGED" else "obsolete"
    stop, unstructured = unfinished_children(data)
    entry["children_to_mark"] = stop
    if unstructured:
        entry["children_unstructured"] = unstructured
    entry["release"], entry["unresolved"] = claim_plan(claims)
    return entry, data, claims


def worktrees(args):
    entries, current = [], {}
    for line in command(
        ["git", "-C", str(args.repo), "worktree", "list", "--porcelain"], None
    ).splitlines():
        key, _, value = line.partition(" ")
        if key == "worktree":
            current = {"path": value}
            entries.append(current)
        elif key in {"branch", "prunable"}:
            current[key] = value or True
    # The first entry is the main checkout, which teardown never removes.
    return entries[1:]


def worktree_report(args, tasks):
    """Registered worktrees of terminal tasks; reported, never removed."""
    report = []
    for registered in worktrees(args):
        for issue, data in tasks:
            packet = section(data, "packet")
            branch = packet.get("branch")
            if registered["path"] != packet.get("worktree") and (
                not branch or registered.get("branch") != f"refs/heads/{branch}"
            ):
                continue
            entry = {
                "issue": issue,
                "path": registered["path"],
                "branch": registered.get("branch", "(detached)").removeprefix(
                    "refs/heads/"
                ),
            }
            if registered.get("prunable"):
                entry["prunable"] = True
            else:
                status = command(
                    [
                        "git",
                        "--no-optional-locks",
                        "-C",
                        registered["path"],
                        "status",
                        "--porcelain",
                        "--untracked-files=all",
                    ],
                    None,
                )
                entry["changed_paths"] = len(status.splitlines())
            report.append(entry)
            break
    return report


def apply_reconcile(db, entry, observed):
    row = db.execute(
        "SELECT status, data FROM tasks WHERE issue = ?", (entry["issue"],)
    ).fetchone()
    current = (row["status"], json.loads(row["data"])) if row else None
    if current is None or (*current, task_claims(db, entry["issue"])) != observed:
        entry["skipped"] = "task or its claims changed since read; rerun reconcile"
        return
    data = json.loads(row["data"])
    pr = data.get("pr")
    pr = dict(pr) if isinstance(pr, dict) else ({"note": pr} if pr else {})
    pr.update(entry["pr"])
    data["pr"] = pr
    for name in entry["children_to_mark"]:
        child = data["children"][name]
        child["state_before_reconcile"] = child.get("state")
        child["state"] = "stopped-unverified"
    db.execute(
        "UPDATE tasks SET status = ?, data = ? WHERE issue = ?",
        (entry["action"], json.dumps(data), entry["issue"]),
    )
    for resource in entry["release"]:
        release(db, resource)
    entry["applied"] = True


def reconcile(args, path):
    report = {"database": str(path), "apply": args.apply, "tasks": []}
    if not path.exists():
        if args.apply:
            raise ValueError("initialize the supervisor first")
        return {**report, "worktrees": [], "claims": []}
    # Read-only connection: a dry run must leave the database bytes unchanged,
    # and no write lock is held while gh runs.
    with closing(
        sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=5)
    ) as db:
        db.row_factory = sqlite3.Row
        require_schema(db)
        if args.apply:
            require_owner(db, args.owner)
        rows = db.execute("SELECT * FROM tasks ORDER BY issue").fetchall()
        observed, terminal = [], []
        for row in rows:
            if row["status"] in TERMINAL:
                terminal.append((row["issue"], json.loads(row["data"])))
                continue
            entry, data, held = observe(args, db, row)
            report["tasks"].append(entry)
            observed.append((entry, (row["status"], data, held)))
            if entry["action"]:
                terminal.append((row["issue"], data))
        claims = [
            dict(row) for row in db.execute("SELECT * FROM claims ORDER BY resource")
        ]
    report["worktrees"] = worktree_report(args, terminal)
    if not args.apply:
        return {**report, "claims": claims}
    with sqlite3.connect(path, timeout=5, isolation_level=None) as db:
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys = ON")
        db.execute("BEGIN IMMEDIATE")
        try:
            require_schema(db)
            require_owner(db, args.owner)
            for entry, seen in observed:
                if entry["action"]:
                    apply_reconcile(db, entry, seen)
            fields = (
                "issue",
                "action",
                "pr",
                "release",
                "unresolved",
                "children_to_mark",
            )
            applied = [
                {key: entry.get(key) for key in fields}
                for entry, _ in observed
                if entry.get("applied")
            ]
            db.execute(
                "INSERT INTO events (owner, command, data) VALUES (?, ?, ?)",
                (args.owner, "reconcile", json.dumps({"applied": applied})),
            )
            claims = [
                dict(row)
                for row in db.execute("SELECT * FROM claims ORDER BY resource")
            ]
            db.execute("COMMIT")
        except BaseException:
            db.execute("ROLLBACK")
            raise
    return {**report, "claims": claims}


def parser():
    result = argparse.ArgumentParser(description=__doc__)
    result.add_argument("--repo", type=Path, default=Path.cwd())
    result.add_argument("--owner")
    commands = result.add_subparsers(dest="command", required=True)
    output = argparse.ArgumentParser(add_help=False)
    output.add_argument(
        "--brief",
        action="store_true",
        help="print limits, claims, non-terminal task lines and the last 5 events",
    )
    commands.add_parser(
        "show", parents=[output], help="read a consistent snapshot; no initialization"
    )
    for name in ("init", "limits"):
        command = commands.add_parser(name, parents=[output])
        command.add_argument("--max-active", type=int, choices=(1, 2), default=1)
        command.add_argument("--max-workers", type=int, choices=(1, 2), default=2)
    takeover = commands.add_parser(
        "takeover", parents=[output], help="preserve claims; first reconcile runtime"
    )
    takeover.add_argument("--previous-owner", required=True)
    commands.add_parser("plan", parents=[output]).add_argument(
        "--data-file", type=Path, required=True
    )
    task = commands.add_parser("task", parents=[output])
    task.add_argument("issue", type=positive)
    task.add_argument("--status", choices=STATUSES)
    task.add_argument("--data-file", type=Path)
    acquire = commands.add_parser(
        "claim", parents=[output], help="issue:<n> records a queued task if none"
    )
    acquire.add_argument("resource")
    acquire.add_argument("--issue", type=positive)
    commands.add_parser("release", parents=[output]).add_argument("resource")
    settle = commands.add_parser(
        "reconcile",
        help="settle tasks whose PR merged or closed; dry run unless --apply",
    )
    settle.add_argument("--apply", action="store_true")
    settle.add_argument("--github-repo", default="ianepreston/nixos", help="OWNER/NAME")
    return result


def run(args):
    path = database_path(args.repo)
    if args.command == "reconcile":
        return reconcile(args, path)
    if args.command == "show" and not path.exists():
        return {
            "database": str(path),
            "supervisor": None,
            "tasks": [],
            "claims": [],
            "events": [],
        }
    if args.command != "init" and not path.exists():
        raise ValueError("initialize the supervisor first")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with sqlite3.connect(path, timeout=5, isolation_level=None) as db:
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys = ON")
        db.execute("BEGIN IMMEDIATE" if args.command != "show" else "BEGIN")
        try:
            version = db.execute("PRAGMA user_version").fetchone()[0]
            has_tables = db.execute(
                "SELECT 1 FROM sqlite_master WHERE type = 'table'"
            ).fetchone()
            if version == 0 and not has_tables and args.command == "init":
                for statement in SCHEMA.split(";"):
                    if statement.strip():
                        db.execute(statement)
                db.execute("PRAGMA user_version = 1")
            elif version != 1:
                raise ValueError(
                    f"unsupported state schema {version}; preserve the database and "
                    "reconcile with its originating helper before continuing"
                )
            if args.command != "show":
                event = mutate(db, args)
                db.execute(
                    "INSERT INTO events (owner, command, data) VALUES (?, ?, ?)",
                    (args.owner, args.command, json.dumps(event)),
                )
            view = brief_snapshot if args.brief else snapshot
            state = {"database": str(path), **view(db)}
            db.execute("COMMIT")
            return state
        except BaseException:
            db.execute("ROLLBACK")
            raise


def main():
    args = parser().parse_args()
    os.umask(0o077)
    try:
        print(json.dumps(run(args), indent=2))
    except (ValueError, OSError, sqlite3.Error, subprocess.CalledProcessError) as error:
        print(f"factory: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
