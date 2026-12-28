# Comments and docs

Write for a reader who has only the current tree. Comments and Markdown load
into agent context every session; anything that doesn't help a fresh
implementer extend the code reliably is cost.

## Current state only

Describe what the code does now. History lives in `git log`, PRs and issues —
not in comments or docs. Do not narrate finished migrations or prior states
("previously/used to/was replaced by", "we moved away from", "now uses X
instead of Y", "removed in #N"). Phrases like "no longer" are fine when they
describe a valid *current* lifecycle condition (a pack absent from config, a
child that has exited); ban the archaeology, not the words.

A *why-not* that still prevents a tempting mistake is fine: phrase it as a
present-tense constraint ("Don't use X: it breaks Y"), not as a story about
what was tried.

Investigation write-ups and issue evidence belong in the issue or PR, not in
code comments. Keep a present-tense constraint and, optionally, an issue link
for the why.

## Why, not what

Comment the non-obvious *why*, invariants, ordering constraints,
security/safety caveats, units/formats, and contracts with other modules.
Do not restate what the next lines obviously do, echo option names, or narrate
step-by-step. Prefer a one-line pointer to `docs/agents/*.md` over a long
rationale block that duplicates a topic guide.

Safety-critical warnings stay present-tense constraints ("Never `task deploy`
a disko change"; "Never use `pkgs.symlinkJoin` for `blueprints_dir`"). Do not
soften them into archaeology ("we learned this when…").

Use roles, not people's names (see `AGENTS.md` **PII never goes in git or
GitHub**).

## Stable references

- Name a mechanism or "the X rule in this file", not another file as the home
  of a rule, alert or option — unless that file is a stable published
  contract. Paths move.
- No "above / below / top of this file". Name the file and section.
- Don't inventory which apps or hosts use an option; describe the mechanism.
- Don't pin host-specific claims ("amos1 runs without it") in prose; point at
  the declaration instead. Version numbers belong in prose only when they
  explain an active constraint (upstream-bug workaround, compatibility floor);
  don't duplicate a declared or pinned version just to repeat it.

Before citing a path, option, task name or script, verify it still exists
(`rg`, `task --list`, read the module). Fix or remove dead references.

## One authoritative copy

Each procedure, constraint or option fact has one home (see
[docs/README.md](../README.md)). Everywhere else links. When guidance appears
in both `AGENTS.md` and a topic guide, keep the short pointer in `AGENTS.md`
and the detail in `docs/agents/`. Skills state workflow steps; they link to
agent guides for rules and to runbooks for commands.

`docs/reference/options.md` is generated (`task docs:options`). Do not
hand-edit it. Option `description`s render into it — regenerate in the same
change when those change. Prose explains *when* and *why*; the reference holds
*what*.

App-local operational notes live in `modules/<tier>/_<app>/README.md`. Same
rules: current state and why-nots, not incident archaeology.

## Same change updates the prose

When behaviour changes, update or delete every comment and doc that described
the old behaviour in the **same** change. Skills that edit code or docs
include an explicit stale-prose sweep; use it.

## Derivation-affecting prose

These edits *can* change built derivations — treat them like code in the
drvPath gate when they do:

- comments inside Nix `''…''` / `"…"` strings (host/module outputs);
- `builtins.readFile`'d sources under `_<app>/` (host/module outputs);
- rendered YAML (blueprint comments still go through substitution);
- alert rule descriptions (host/module outputs);
- option `description`s — these feed the options-reference derivation
  (`docs/reference/options.md` via `task docs:options`), not necessarily a
  host toplevel. Regenerate the reference in the same change when they change.
