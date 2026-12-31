#!/usr/bin/env python3
"""Compare two merged Authentik blueprint directories semantically.

Usage: compare-blueprints.py BASE_DIR CANDIDATE_DIR

Every *.yaml file is found recursively, skipping dot-prefixed path parts the
way Authentik's blueprint discovery does. Files are parsed into composed YAML
nodes with SafeLoader, so custom tags (`!Env`, `!Find`, `!KeyOf`, and any other
`!Tag`) keep their payloads without needing constructors. Comments, quoting
style and formatting are ignored; key order, duplicate keys, list order, tags,
scalar types and values are compared in order. Prints one line per file, the
path of the first differing node, and the compared-file count. Never prints
values: blueprints include users.yaml from private nix-secrets. Exits 1 on any
difference, added or removed file, parse error, or missing or empty directory.
"""

from __future__ import annotations

import sys
from pathlib import Path

import yaml


def yaml_files(root: Path) -> dict[Path, Path]:
    files = {}
    for path in root.rglob("*.yaml"):
        relative = path.relative_to(root)
        if any(part.startswith(".") for part in relative.parts):
            continue
        if path.is_file():
            files[relative] = path
    return files


def key_label(node: yaml.Node) -> str:
    if isinstance(node, yaml.ScalarNode):
        return node.value
    return "<key>"


def node_path(parent: str, key: yaml.Node) -> str:
    label = key_label(key)
    if label and all(char.isalnum() or char in "_-" for char in label):
        return f"{parent}.{label}"
    return f"{parent}[{label!r}]"


def compare_nodes(
    left: yaml.Node | None, right: yaml.Node | None, path: str
) -> str | None:
    if left is None or right is None:
        return None if left is right else path
    if type(left) is not type(right) or left.tag != right.tag:
        return path
    if isinstance(left, yaml.ScalarNode):
        return None if left.value == right.value else path
    if isinstance(left, yaml.SequenceNode):
        common = min(len(left.value), len(right.value))
        for index in range(common):
            difference = compare_nodes(
                left.value[index], right.value[index], f"{path}[{index}]"
            )
            if difference is not None:
                return difference
        return f"{path}[{common}]" if len(left.value) != len(right.value) else None
    if isinstance(left, yaml.MappingNode):
        common = min(len(left.value), len(right.value))
        for index in range(common):
            left_key, left_value = left.value[index]
            right_key, right_value = right.value[index]
            path_here = node_path(path, left_key)
            difference = compare_nodes(left_key, right_key, path_here)
            if difference is not None:
                return difference
            difference = compare_nodes(left_value, right_value, path_here)
            if difference is not None:
                return difference
        if len(left.value) != len(right.value):
            extra_key = (
                left.value[common][0]
                if len(left.value) > len(right.value)
                else right.value[common][0]
            )
            return node_path(path, extra_key)
        return None
    return None if left == right else path


def load_documents(path: Path) -> list[yaml.Node | None]:
    with path.open(encoding="utf-8") as handle:
        return list(yaml.compose_all(handle, Loader=yaml.SafeLoader))


def compare_documents(
    base_documents: list[yaml.Node | None],
    candidate_documents: list[yaml.Node | None],
) -> str | None:
    if len(base_documents) != len(candidate_documents):
        return "$"
    single = len(base_documents) == 1
    for index, (base_document, candidate_document) in enumerate(
        zip(base_documents, candidate_documents)
    ):
        path = "$" if single else f"$[{index}]"
        difference = compare_nodes(base_document, candidate_document, path)
        if difference is not None:
            return difference
    return None


def parse_location(error: yaml.YAMLError) -> str:
    mark = getattr(error, "problem_mark", None)
    if mark is None:
        return ""
    return f" at line {mark.line + 1}, column {mark.column + 1}"


def load_side(label: str, path: Path, display: str):
    try:
        return load_documents(path), None
    except yaml.YAMLError as error:
        return None, f"cannot parse {label} {display}{parse_location(error)}"
    except (OSError, UnicodeDecodeError):
        return None, f"cannot read {label} {display}"


def main() -> int:
    if len(sys.argv) != 3:
        print("Usage: compare-blueprints.py BASE_DIR CANDIDATE_DIR", file=sys.stderr)
        return 2
    base = Path(sys.argv[1])
    candidate = Path(sys.argv[2])
    for label, root in (("base", base), ("candidate", candidate)):
        if not root.is_dir():
            print(f"ERROR: {label} directory missing: {root}", file=sys.stderr)
            return 1
    base_files = yaml_files(base)
    candidate_files = yaml_files(candidate)
    for label, root, files in (
        ("base", base, base_files),
        ("candidate", candidate, candidate_files),
    ):
        if not files:
            print(
                f"ERROR: no YAML files in {label} directory: {root}",
                file=sys.stderr,
            )
            return 1
    changed = False
    names = sorted(set(base_files) | set(candidate_files))
    for name in names:
        display = name.as_posix()
        if name not in base_files:
            print(f"ADDED   {display}")
            changed = True
            continue
        if name not in candidate_files:
            print(f"REMOVED {display}")
            changed = True
            continue
        base_documents, base_error = load_side("base", base_files[name], display)
        candidate_documents, candidate_error = load_side(
            "candidate", candidate_files[name], display
        )
        error = base_error or candidate_error
        if error is not None:
            print(f"ERROR: {error}", file=sys.stderr)
            print(f"DIFF    {display} at $ (parse error)")
            changed = True
            continue
        difference = compare_documents(base_documents, candidate_documents)
        if difference is None:
            print(f"SAME    {display}")
        else:
            print(f"DIFF    {display} at {difference}")
            changed = True
    print(f"compared {len(names)} files")
    return 1 if changed else 0


if __name__ == "__main__":
    sys.exit(main())
