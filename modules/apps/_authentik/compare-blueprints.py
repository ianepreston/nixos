#!/usr/bin/env python3
"""Compare two merged Authentik blueprint directories semantically.

Usage: compare-blueprints.py BASE_DIR CANDIDATE_DIR

Every YAML file is loaded with constructors for Authentik's custom tags
(`!Env`, `!Find`, `!KeyOf`, and any other `!Tag`), so tag payloads are
preserved rather than stringified or rejected. Comments and formatting are
ignored; entry order, list order, keys and values are compared. Prints one
line per file and exits 1 when any file differs, is added or is removed.
"""

from __future__ import annotations

import sys
from pathlib import Path

import yaml


class AuthentikLoader(yaml.SafeLoader):
    pass


def tagged(loader, tag_suffix, node):
    if isinstance(node, yaml.ScalarNode):
        value = loader.construct_scalar(node)
    elif isinstance(node, yaml.SequenceNode):
        value = loader.construct_sequence(node, deep=True)
    else:
        value = loader.construct_mapping(node, deep=True)
    return {f"!{tag_suffix}": value}


AuthentikLoader.add_multi_constructor("!", tagged)


def load(path: Path):
    with path.open() as handle:
        return yaml.load(handle, Loader=AuthentikLoader)


def main() -> int:
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    base = Path(sys.argv[1])
    candidate = Path(sys.argv[2])
    base_files = {p.relative_to(base): p for p in sorted(base.glob("*.yaml"))}
    candidate_files = {
        p.relative_to(candidate): p for p in sorted(candidate.glob("*.yaml"))
    }
    changed = False
    for name in sorted(set(base_files) | set(candidate_files)):
        if name not in base_files:
            print(f"ADDED   {name}")
            changed = True
        elif name not in candidate_files:
            print(f"REMOVED {name}")
            changed = True
        else:
            same = load(base_files[name]) == load(candidate_files[name])
            print(f"{'SAME' if same else 'DIFF'}    {name}")
            if not same:
                changed = True
    return 1 if changed else 0


if __name__ == "__main__":
    sys.exit(main())
