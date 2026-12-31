#!/usr/bin/env python3
"""Run the OIDC blueprint renderer and validator over JSON fixtures.

Usage: oidc-blueprint-validation-test.py RENDERER VALIDATOR MANIFEST.json

Each manifest item renders a spec (with optional raw extra entry files) or
writes a direct YAML blueprint, runs the validator with the fixture name as
the app name, and checks the expected exit status and messages. Successful
fixtures also verify that required values appear as YAML string nodes.
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

STR_TAG = "tag:yaml.org,2002:str"


def scalars(node: yaml.Node):
    if isinstance(node, yaml.ScalarNode):
        yield node
    elif isinstance(node, yaml.SequenceNode):
        for item in node.value:
            yield from scalars(item)
    elif isinstance(node, yaml.MappingNode):
        for key, value in node.value:
            yield from scalars(key)
            yield from scalars(value)


def run_fixture(
    renderer: Path, validator: Path, fixture: dict, workdir: Path
) -> str | None:
    name = fixture["name"]
    if "spec" in fixture:
        spec_path = workdir / f"{name}.json"
        spec_path.write_text(
            json.dumps(fixture["spec"], ensure_ascii=False), encoding="utf-8"
        )
        extra_paths = []
        for index, extra in enumerate(fixture.get("extras", [])):
            extra_path = workdir / f"{name}-{index}.yaml"
            extra_path.write_text(extra, encoding="utf-8")
            extra_paths.append(extra_path)
        blueprint = workdir / f"{name}.yaml"
        result = subprocess.run(
            [
                sys.executable,
                str(renderer),
                str(spec_path),
                str(blueprint),
                *map(str, extra_paths),
            ],
            capture_output=True,
            check=False,
            text=True,
        )
        if result.returncode != 0:
            return f"{name}: renderer failed:\n{result.stdout}{result.stderr}"
    else:
        blueprint = workdir / f"{name}.yaml"
        blueprint.write_text(fixture["yaml"], encoding="utf-8")

    result = subprocess.run(
        [sys.executable, str(validator), name, str(blueprint)],
        capture_output=True,
        check=False,
        text=True,
    )
    output = result.stdout + result.stderr

    if fixture["expect"] == "success":
        if result.returncode != 0:
            return f"{name}: validator rejected fixture:\n{output}"
        document = yaml.compose(
            blueprint.read_text(encoding="utf-8"), Loader=yaml.SafeLoader
        )
        nodes = list(scalars(document))
        for expected in fixture.get("stringScalars", []):
            matches = [node.tag for node in nodes if node.value == expected]
            if not matches:
                return f"{name}: no scalar with value {expected!r}"
            if any(tag != STR_TAG for tag in matches):
                return f"{name}: scalar {expected!r} is not a string (tags: {matches})"
        return None

    if result.returncode != 1:
        return f"{name}: validator exited {result.returncode}, expected 1:\n{output}"
    output_lines = output.strip().splitlines()
    if not output_lines:
        return f"{name}: validator printed no problem"
    for line in output_lines:
        if not line.startswith(f"{name}: line ") or ": " not in line:
            return f"{name}: unexpected problem format: {line!r}"
    for expected in fixture.get("messages", []):
        if expected not in output:
            return f"{name}: missing message {expected!r} in:\n{output}"
    return None


def main() -> int:
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    renderer = Path(sys.argv[1])
    validator = Path(sys.argv[2])
    fixtures = json.loads(Path(sys.argv[3]).read_text(encoding="utf-8"))
    failures = []
    with tempfile.TemporaryDirectory() as tmp:
        workdir = Path(tmp)
        for fixture in fixtures:
            failure = run_fixture(renderer, validator, fixture, workdir)
            if failure:
                failures.append(failure)
            else:
                print(f"ok {fixture['name']}")
    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
