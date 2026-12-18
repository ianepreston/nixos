#!/usr/bin/env python3
"""Check that `my*` option paths named in docs, skills and Taskfiles exist.

Usage: option-refs.py [ROOT]

The generated option reference (`docs/reference/options.md`, rebuilt by
`task docs:options` and kept fresh by the `options-reference` flake check) is
the list of known option paths: one `### \\`my...\\`` heading per option.
Every tracked Markdown file except the reference itself, `Taskfile.yaml` and
`taskfiles/*.yaml` is scanned (`git ls-files`, or a filesystem walk when ROOT is
not a Git checkout) for dotted `my<Upper>...` paths, fenced code included,
because `nix eval .#...config.myX.y` lines are exactly what goes stale when a
surface is renamed (the engine/app swap sweep in docs/agents/architecture.md).

A path resolves when it is a documented option, a prefix of one (a group such
as `myObservability`), or continues past a documented option that has no
documented children (an attribute of an option's value, e.g. one package in an
`attrsOf package`). `<name>`, `"quoted"` and `*` segments match any single
segment, on either side.

A path whose top-level surface is absent from the reference is outside the
reference's coverage (a flake-level option such as `myHostInventory`) and is
skipped while some tracked `.nix` file still mentions that surface; once no
`.nix` file does, the surface is gone and every reference to it fails.

`EXCEPTIONS` holds the reviewed escape hatches. Each entry names a reference
(a top-level surface or a full path) and the reason it cannot resolve; add or
drop one in the same change that needs it, so review sees it.

Offline and read-only; exits 1 and lists every unresolved reference.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
from pathlib import Path

REFERENCE = "docs/reference/options.md"
HEADING = re.compile(r"^#{2,6} `(my[A-Z][^`]*)`\s*$", re.MULTILINE)
SEGMENT = r"(?:<[^<>\s]+>|\"[^\"\s]*\"|[A-Za-z_][A-Za-z0-9_-]*|\*)"
REF = re.compile(rf"\bmy[A-Z][A-Za-z0-9]*(?:\.{SEGMENT})*")
TAIL = re.compile(rf"\.({SEGMENT})")
WILD = "*"
SKIP_DIRS = {".git", "node_modules", ".direnv"}

EXCEPTIONS = {
    "myThing": "placeholder surface name in the enhancement issue template",
}


def segments(path: str) -> tuple[str, ...]:
    """`myA.<name>."b.c".d` -> ("myA", "*", "*", "d")."""
    top = re.match(r"my[A-Za-z0-9]*", path)
    assert top
    rest = [m.group(1) for m in TAIL.finditer(path, top.end())]
    return (top.group(0), *(WILD if s[:1] in '<"*' else s for s in rest))


def documented(root: Path) -> set[tuple[str, ...]]:
    text = (root / REFERENCE).read_text(encoding="utf-8")
    return {segments(h) for h in HEADING.findall(text)}


def match(a: tuple[str, ...], b: tuple[str, ...]) -> bool:
    """Whether `a` is a prefix of `b`, a wildcard matching any one segment."""
    return all(x == y or WILD in (x, y) for x, y in zip(a, b))


def resolves(ref: tuple[str, ...], paths: set[tuple[str, ...]]) -> bool:
    for p in paths:
        if len(ref) <= len(p):
            if match(ref, p):
                return True
        elif match(p, ref) and not any(len(q) > len(p) and match(p, q) for q in paths):
            return True
    return False


def tracked(root: Path) -> list[str]:
    try:
        out = subprocess.run(
            ["git", "-C", str(root), "ls-files", "-z"],
            check=True,
            capture_output=True,
        ).stdout
        return sorted(f for f in out.decode().split("\0") if f)
    except (OSError, subprocess.CalledProcessError):
        found = []
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = sorted(
                d for d in dirnames if d not in SKIP_DIRS and not d.startswith("result")
            )
            rel = Path(dirpath).relative_to(root)
            found += [(rel / f).as_posix() for f in filenames]
        return sorted(found)


def scanned(rel: str) -> bool:
    if rel == REFERENCE:
        return False
    return (
        rel.endswith(".md")
        or rel == "Taskfile.yaml"
        or re.fullmatch(r"taskfiles/[^/]+\.ya?ml", rel) is not None
    )


def check(root: Path) -> list[str]:
    root = root.resolve()
    paths = documented(root)
    surfaces = {p[0] for p in paths}
    files = [f for f in tracked(root) if (root / f).is_file()]
    nix_text = "\n".join(
        (root / f).read_text(encoding="utf-8", errors="replace")
        for f in files
        if f.endswith(".nix")
    )
    in_nix: dict[str, bool] = {}
    problems = []
    for rel in filter(scanned, files):
        lines = (root / rel).read_text(encoding="utf-8").split("\n")
        for n, line in enumerate(lines, 1):
            for m in REF.finditer(line):
                ref = m.group(0)
                segs = segments(ref)
                top = segs[0]
                if top in EXCEPTIONS or ref in EXCEPTIONS:
                    continue
                if top not in surfaces:
                    if top not in in_nix:
                        pattern = rf"\b{re.escape(top)}\b"
                        in_nix[top] = re.search(pattern, nix_text) is not None
                    if in_nix[top]:
                        continue
                    problems.append(
                        f"{rel}:{n}: {ref}: `{top}` is neither in {REFERENCE} "
                        f"nor named by any tracked .nix file; name the surface "
                        f"that replaced it"
                    )
                elif not resolves(segs, paths):
                    problems.append(
                        f"{rel}:{n}: {ref}: not an option in {REFERENCE}; "
                        f"name the current option (regenerate the reference "
                        f"with `task docs:options` if a declaration changed)"
                    )
    return problems


def main(argv: list[str]) -> int:
    root = Path(argv[1]) if len(argv) > 1 else Path.cwd()
    problems = check(root)
    for p in problems:
        print(p, file=sys.stderr)
    if problems:
        print(
            f"option-refs: {len(problems)} unresolved `my*` reference(s); "
            "an intentional one needs an EXCEPTIONS entry with its reason in "
            "scripts/option-refs.py",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
