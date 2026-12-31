#!/usr/bin/env python3
"""Validate one rendered Authentik OIDC blueprint before authentik reads it.

Usage: validate-oidc-blueprint.py APP FILE

Walks the composed YAML node tree so tags, line numbers and duplicate keys
stay visible. It accepts only the 14 tags Authentik's blueprint loader
registers, and checks the entry/id contract (`!KeyOf` target entries must be
defined earlier and not `state: absent`, ids are unique strings, entries are
mappings and mapping keys are unique). Prints every problem as
`<APP>: line N: ...` and exits 1 if there are any.
"""

from __future__ import annotations

import sys
from pathlib import Path

import yaml

STR_TAG = "tag:yaml.org,2002:str"
ALLOWED_TAGS = {
    "!KeyOf",
    "!Find",
    "!FindObject",
    "!Context",
    "!Format",
    "!Condition",
    "!If",
    "!Env",
    "!File",
    "!Enumerate",
    "!Value",
    "!Index",
    "!AtIndex",
    "!ParseJSON",
}


def lines(node: yaml.Node) -> int:
    return node.start_mark.line + 1


def find_value(mapping: yaml.MappingNode, key: str) -> yaml.Node | None:
    for key_node, value_node in mapping.value:
        if (
            isinstance(key_node, yaml.ScalarNode)
            and key_node.value == key
            and key_node.tag == STR_TAG
        ):
            return value_node
    return None


def check_tags_and_duplicates(node: yaml.Node, problems: list[tuple[int, str]]) -> None:
    if node.tag.startswith("!") and node.tag not in ALLOWED_TAGS:
        problems.append((lines(node), f"unsupported tag {node.tag}"))
    if isinstance(node, yaml.MappingNode):
        seen: set[str] = set()
        for key, value in node.value:
            if isinstance(key, yaml.ScalarNode):
                if key.value in seen:
                    problems.append(
                        (lines(key), f'duplicate mapping key "{key.value}"')
                    )
                else:
                    seen.add(key.value)
            check_tags_and_duplicates(key, problems)
            check_tags_and_duplicates(value, problems)
    elif isinstance(node, yaml.SequenceNode):
        for item in node.value:
            check_tags_and_duplicates(item, problems)


def key_of_nodes(node: yaml.Node):
    if node.tag == "!KeyOf":
        yield node
    if isinstance(node, yaml.SequenceNode):
        for item in node.value:
            yield from key_of_nodes(item)
    elif isinstance(node, yaml.MappingNode):
        for key, value in node.value:
            yield from key_of_nodes(key)
            yield from key_of_nodes(value)


def check_entries(root: yaml.Node, problems: list[tuple[int, str]]) -> None:
    if not isinstance(root, yaml.MappingNode):
        problems.append((lines(root), "document must be a mapping"))
        return
    entries_node = find_value(root, "entries")
    if entries_node is None:
        problems.append((lines(root), "missing entries sequence"))
        return
    if not isinstance(entries_node, yaml.SequenceNode):
        problems.append((lines(entries_node), "entries must be a sequence"))
        return

    records: list[dict | None] = []
    for index, entry in enumerate(entries_node.value):
        if not isinstance(entry, yaml.MappingNode):
            problems.append((lines(entry), f"entries[{index}] must be a mapping"))
            records.append(None)
            continue
        id_node = find_value(entry, "id")
        state_node = find_value(entry, "state")
        absent = (
            isinstance(state_node, yaml.ScalarNode)
            and state_node.tag == STR_TAG
            and state_node.value == "absent"
        )
        entry_id = None
        if id_node is not None:
            if isinstance(id_node, yaml.ScalarNode) and id_node.tag == STR_TAG:
                entry_id = id_node.value
            else:
                problems.append((lines(id_node), "entry id must be a string"))
        records.append(
            {
                "id": entry_id,
                "id_node": id_node,
                "absent": absent,
                "entry": entry,
                "line": lines(entry),
                "index": index,
            }
        )

    first_by_id: dict[str, dict] = {}
    for record in records:
        if record is not None and record["id"] is not None:
            first_by_id.setdefault(record["id"], record)

    defined: dict[str, dict] = {}
    for record in records:
        if record is None:
            continue
        entry_id = record["id"]
        if entry_id is not None and entry_id in defined:
            problems.append(
                (lines(record["id_node"]), f'duplicate entry id "{entry_id}"')
            )
        for node in key_of_nodes(record["entry"]):
            if not isinstance(node, yaml.ScalarNode):
                problems.append((lines(node), "!KeyOf must take a scalar"))
                continue
            target = node.value
            if target in defined:
                if defined[target]["absent"]:
                    problems.append(
                        (
                            lines(node),
                            f'!KeyOf "{target}" references an entry with state: absent',
                        )
                    )
            elif target in first_by_id:
                if first_by_id[target]["index"] > record["index"]:
                    problems.append(
                        (
                            lines(node),
                            f'!KeyOf "{target}" references an entry defined later',
                        )
                    )
                else:
                    problems.append(
                        (
                            lines(node),
                            f'!KeyOf "{target}" must reference an entry defined earlier',
                        )
                    )
            else:
                problems.append(
                    (lines(node), f'!KeyOf "{target}" has no matching entry')
                )
        if entry_id is not None and entry_id not in defined:
            defined[entry_id] = record


def parse(path: Path, problems: list[tuple[int, str]]) -> yaml.Node | None:
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        problems.append((1, f"cannot read file: {exc}"))
        return None
    try:
        document = yaml.compose(text, Loader=yaml.SafeLoader)
    except yaml.YAMLError as exc:
        mark = getattr(exc, "problem_mark", None) or getattr(exc, "context_mark", None)
        line = mark.line + 1 if mark is not None else 1
        problem = getattr(exc, "problem", None)
        context = getattr(exc, "context", None)
        if problem and context:
            detail = f"{context}: {problem}"
        else:
            detail = problem or str(exc).splitlines()[0]
        problems.append((line, f"invalid YAML: {detail}"))
        return None
    if document is None:
        problems.append((1, "document is empty"))
        return None
    return document


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    app = sys.argv[1]
    problems: list[tuple[int, str]] = []
    document = parse(Path(sys.argv[2]), problems)
    if document is not None:
        check_tags_and_duplicates(document, problems)
        check_entries(document, problems)
    for line, message in sorted(problems, key=lambda item: item[0]):
        print(f"{app}: line {line}: {message}")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
