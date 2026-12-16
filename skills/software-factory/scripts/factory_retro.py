#!/usr/bin/env python3
"""Report factory event metrics and merged-task claims without external actions."""

import argparse
import json
import sqlite3
import sys
from collections import defaultdict
from contextlib import closing
from datetime import datetime
from pathlib import Path

from factory import STATUSES, require_schema, section


def open_database(path):
    db = sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)
    db.row_factory = sqlite3.Row
    return db


def timestamp(value):
    # Python 3.9 cannot parse the UTC Z suffix emitted by SQLite.
    normalized = value[:-1] + "+00:00" if value.endswith("Z") else value
    result = datetime.fromisoformat(normalized)
    if result.utcoffset() is None:
        raise ValueError(
            "timestamps need a timezone (for example 2026-12-01T00:00:00Z)"
        )
    return result


def metrics(db, until=None):
    result = {}

    def entry(issue):
        return result.setdefault(issue, {"changes": 0, "hours": defaultdict(float)})

    for row in db.execute("SELECT issue FROM tasks ORDER BY issue"):
        entry(row["issue"])
    previous = {}
    for row in db.execute("SELECT at, command, data FROM events ORDER BY at, id"):
        data = json.loads(row["data"])
        issue = data.get("issue")
        # Count events, not occurrences or cumulative task metadata snapshots.
        if issue is not None and "REQUEST_CHANGES" in row["data"]:
            entry(issue)["changes"] += 1
        if row["command"] == "task" and issue is not None:
            transitions = [(issue, data["status"])]
        elif row["command"] == "reconcile":
            transitions = [
                (applied["issue"], applied["action"])
                for applied in data.get("applied", [])
                if applied.get("issue") is not None
                and applied.get("action") is not None
            ]
        else:
            continue
        for issue, status in transitions:
            at = timestamp(row["at"])
            if until is not None and until < at:
                raise ValueError(
                    "--until must be at or after every task or reconcile event"
                )
            current = entry(issue)
            if issue in previous:
                preceding_status, start = previous[issue]
                current["hours"][preceding_status] += (
                    at - start
                ).total_seconds() / 3600
            previous[issue] = (status, at)
    if until is not None:
        for issue, (status, start) in previous.items():
            entry(issue)["hours"][status] += (until - start).total_seconds() / 3600
    return result


def merged_claims(db, prs):
    if not isinstance(prs, list) or any(not isinstance(pr, dict) for pr in prs):
        raise ValueError("--prs must contain a gh pr list --json array of objects")
    merged = {}
    for row in db.execute("SELECT issue, data FROM tasks"):
        data = json.loads(row["data"])
        url = section(data, "pr").get("url")
        branch = section(data, "packet").get("branch")
        if url:
            matches = [pr for pr in prs if pr.get("url") == url]
        elif branch:
            matches = [
                pr
                for pr in prs
                if pr.get("headRefName") == branch and not pr.get("isCrossRepository")
            ]
        else:
            continue
        if len(matches) == 1 and (
            matches[0].get("state") == "MERGED" or matches[0].get("mergedAt")
        ):
            merged[row["issue"]] = matches[0].get("url", "-")
    return [
        (row["issue"], row["resource"], merged[row["issue"]])
        for row in db.execute(
            "SELECT issue, resource FROM claims ORDER BY issue, resource"
        )
        if row["issue"] in merged
    ]


def table(headers, rows):
    def line(cells):
        escaped = [
            str(cell).replace("|", "\\|").replace("\n", " ").replace("\r", " ")
            for cell in cells
        ]
        return "| " + " | ".join(escaped) + " |"

    return "\n".join([line(headers), line(["---"] * len(headers)), *map(line, rows)])


def report(db, until=None, prs=None):
    require_schema(db)
    measured = metrics(db, until)
    observed = {status for metric in measured.values() for status in metric["hours"]}
    statuses = ["awaiting_manual", "blocked"]
    statuses += [s for s in STATUSES if s in observed and s not in statuses]
    rows = [
        [issue, metric["changes"], *[f"{metric['hours'][s]:.3f}" for s in statuses]]
        for issue, metric in sorted(measured.items())
    ]
    output = [
        "Dwell: consecutive task and reconcile transitions; "
        + (
            f"final intervals end at {until.isoformat()}."
            if until
            else "final intervals excluded."
        ),
        table(
            ["Issue", "REQUEST_CHANGES events", *[f"{s} hours" for s in statuses]], rows
        ),
    ]
    if prs is not None:
        claims = merged_claims(db, prs)
        output += [
            "Claims held by tasks with merged PRs in the supplied dump:",
            table(["Issue", "Claim", "PR"], claims) if claims else "None found.",
        ]
    return "\n\n".join(output)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--db", required=True, type=Path, help="database path from factory.py show"
    )
    parser.add_argument(
        "--prs", type=Path, help="optional saved gh pr list --json dump"
    )
    parser.add_argument(
        "--until", help="include final task intervals through this ISO timestamp"
    )
    args = parser.parse_args(argv)
    try:
        until = timestamp(args.until) if args.until else None
        prs = json.loads(args.prs.read_text()) if args.prs else None
        if args.prs and prs is None:
            raise ValueError("--prs must contain a gh pr list --json array of objects")
        with closing(open_database(args.db)) as db:
            db.execute("BEGIN")
            output = report(db, until, prs)
        print(output)
    except (ValueError, OSError, sqlite3.Error) as error:
        print(f"factory-retro: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
