#!/usr/bin/env python3
"""Extract and validate the FACTORY-REPORT block that ends a child's turn.

Reads a child's final message (a file, or stdin when the path is omitted or
`-`), takes the LAST block, and prints it as JSON for `factory.py task
--data-file`. The format is defined in the software-factory skill
(`references/packets.md`, the packet's required-output bullet). The output's
one top-level key is `report_<role>`: `task` replaces top-level keys, so the
latest report per role is kept without touching `evidence` or `children`.
`none` becomes null.

A missing block, a block with no END line (a truncated message), anything but
blank lines or a closing code fence after the END line (the block is not the
end of the turn), or an invalid field exits 1 with the reason on stderr; the
supervisor then follows the skill's missing-report rule.
"""

import argparse
import json
import re
import sys
from pathlib import Path

START = "FACTORY-REPORT"
END = "END-FACTORY-REPORT"
ROLES = ("implement", "review", "validate", "explore")
VERDICTS = ("APPROVE", "REQUEST_CHANGES", "n/a")
SINGLE = ("role", "head", "pr", "verdict", "still-running", "blockers")
SHA = re.compile(r"[0-9a-f]{7,40}")
FENCE = re.compile(r"`{3,}|~{3,}")
CHECK = re.compile(
    r"(?P<command>.+?)\s+=>\s+(?:exit\s+(?P<exit>\d+)|deferred:\s*(?P<deferred>.+))"
)


def block_lines(text):
    lines = [line.strip() for line in text.splitlines()]
    starts = [index for index, line in enumerate(lines) if line == START]
    if not starts:
        raise ValueError(f"no {START} block in the message")
    body = lines[starts[-1] + 1 :]
    if END not in body:
        raise ValueError(f"last {START} block has no {END} line (truncated)")
    end = body.index(END)
    trailing = [line for line in body[end + 1 :] if line and not FENCE.fullmatch(line)]
    if trailing:
        raise ValueError(
            f"text follows {END}, so the block does not end the turn: {trailing[0]!r}"
        )
    return [line for line in body[:end] if line]


def parse(text):
    fields, checks = {}, []
    for line in block_lines(text):
        key, separator, value = line.partition(":")
        key, value = key.strip(), value.strip()
        if not separator or not value:
            raise ValueError(f"not a `<field>: <value>` line: {line!r}")
        if key == "checks":
            checks.append(value)
        elif key not in SINGLE:
            raise ValueError(f"unknown field {key!r}")
        elif key in fields:
            raise ValueError(f"field {key!r} given twice")
        else:
            fields[key] = value
    missing = [key for key in SINGLE if key not in fields]
    if not checks:
        missing.append("checks")
    if missing:
        raise ValueError("missing field(s): " + ", ".join(missing))
    return validate(fields, checks)


def optional(value):
    return None if value == "none" else value


def validate(fields, checks):
    role, verdict = fields["role"], fields["verdict"]
    if role not in ROLES:
        raise ValueError(f"role must be one of {'|'.join(ROLES)}, not {role!r}")
    if verdict not in VERDICTS:
        raise ValueError(
            f"verdict must be one of {'|'.join(VERDICTS)}, not {verdict!r}"
        )
    if (role == "review") == (verdict == "n/a"):
        raise ValueError(
            "a review reports APPROVE or REQUEST_CHANGES; other roles report n/a"
        )
    head = optional(fields["head"])
    if head is not None and not SHA.fullmatch(head):
        raise ValueError(f"head must be a lowercase hex SHA or none, not {head!r}")
    if role == "review" and head is None:
        raise ValueError("a review reports the reviewed revision's SHA as head")
    pr = optional(fields["pr"])
    if pr is not None and not pr.startswith("https://"):
        raise ValueError(f"pr must be an https URL or none, not {pr!r}")
    return {
        f"report_{role}": {
            "role": role,
            "head": head,
            "pr": pr,
            "checks": parse_checks(checks),
            "verdict": verdict,
            "still_running": optional(fields["still-running"]),
            "blockers": optional(fields["blockers"]),
        }
    }


def parse_checks(checks):
    if checks == ["none"]:
        return []
    parsed = []
    for value in checks:
        match = CHECK.fullmatch(value)
        if not match:
            raise ValueError(
                "checks lines read `<command> => exit <n>` or "
                f"`<command> => deferred: <reason>`, not {value!r}"
            )
        entry = {"command": match["command"]}
        if match["exit"] is not None:
            entry["exit"] = int(match["exit"])
        else:
            entry["deferred"] = match["deferred"]
        parsed.append(entry)
    return parsed


def main(argv=None):
    options = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    options.add_argument(
        "message", nargs="?", default="-", help="file with the message; - for stdin"
    )
    args = options.parse_args(argv)
    try:
        text = (
            sys.stdin.read()
            if args.message == "-"
            else Path(args.message).read_text(encoding="utf-8")
        )
        print(json.dumps(parse(text), indent=2))
    except (ValueError, OSError) as error:
        print(f"factory_report: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
