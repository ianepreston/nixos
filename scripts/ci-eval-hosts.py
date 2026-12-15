#!/usr/bin/env python3
"""Keep CI's eval-configs exclusions equal to its build matrix hosts."""

import argparse
import shlex
import sys
from pathlib import Path

import yaml


def check(workflow):
    try:
        jobs = workflow["jobs"]
        hosts = jobs["build"]["strategy"]["matrix"]["host"]
    except (KeyError, TypeError):
        raise ValueError("missing jobs.build.strategy.matrix.host list") from None
    if (
        not isinstance(hosts, list)
        or not hosts
        or any(not isinstance(host, str) or not host.strip() for host in hosts)
    ):
        raise ValueError(
            "jobs.build.strategy.matrix.host must be a non-empty host list"
        )

    try:
        steps = jobs["flake-check"]["steps"]
    except (KeyError, TypeError):
        raise ValueError(
            "missing jobs.flake-check.steps eval-configs command"
        ) from None
    if not isinstance(steps, list):
        raise TypeError("jobs.flake-check.steps must be a list")

    commands = []
    for step in steps:
        run = step.get("run") if isinstance(step, dict) else None
        if not isinstance(run, str):
            continue
        # YAML folding happens in the loader; shlex handles quoted arguments
        # and shell comments. The driver invocation is a standalone command.
        words = shlex.split(run.replace("\\\n", ""), comments=True)
        if words[:3] == ["bash", "./scripts/flake-checks.sh", "eval-configs"]:
            commands.append(words[3:])
    if len(commands) != 1:
        raise ValueError(
            "expected exactly one standalone "
            "'bash ./scripts/flake-checks.sh eval-configs' command in jobs.flake-check.steps"
        )

    args = iter(commands[0])
    exclusions = set()
    for arg in args:
        if arg != "--exclude-config":
            raise ValueError(f"unexpected eval-configs argument: {arg!r}")
        host = next(args, "")
        if not host.strip() or host.startswith("-"):
            raise ValueError("eval-configs --exclude-config needs a host argument")
        exclusions.add(host)
    if not exclusions:
        raise ValueError("missing eval-configs --exclude-config host list")

    matrix = set(hosts)
    return [
        f"{host}: excluded from eval-configs but missing from build.strategy.matrix.host"
        for host in sorted(exclusions - matrix)
    ] + [
        f"{host}: in build.strategy.matrix.host but missing from eval-configs --exclude-config"
        for host in sorted(matrix - exclusions)
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "workflow", nargs="?", type=Path, default=Path(".github/workflows/check.yml")
    )
    args = parser.parse_args()
    try:
        problems = check(yaml.safe_load(args.workflow.read_text()))
    except (OSError, TypeError, ValueError, yaml.YAMLError) as error:
        problems = [str(error)]
    for problem in problems:
        print(f"ci-eval-hosts: {args.workflow}: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
