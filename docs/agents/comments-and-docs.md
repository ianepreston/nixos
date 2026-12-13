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

## Why, not what

Comment the non-obvious *why*, invariants, ordering constraints,
security/safety caveats, units/formats, and contracts with other modules.
Do not restate what the next lines obviously do, echo option names, or narrate
step-by-step. Prefer a one-line pointer to `docs/agents/*.md` over a long
rationale block that duplicates a topic guide.

Safety-critical warnings stay present-tense constraints ("Never `task deploy`
a disko change"; "Always set `grant_types` explicitly"). Do not soften them
into archaeology ("we learned this when…").

## One authoritative copy

Each procedure, constraint or option fact has one home (see
[docs/README.md](../README.md)). Everywhere else links. When guidance appears
in both `AGENTS.md` and a topic guide, keep the short pointer in `AGENTS.md`
and the detail in `docs/agents/`. Skills state workflow steps; they link to
agent guides for rules and to runbooks for commands.

`docs/reference/options.md` is generated (`task docs:options`). Do not
hand-edit it; regenerate when option declarations change. Prose explains
*when* and *why*; the reference holds *what*.

App-local operational notes (non-obvious wiring, active constraints) live in
`modules/<tier>/_<app>/README.md`. Same rules: current state and why-nots,
not incident archaeology.

## Same change updates the prose

When behaviour changes, update or delete every comment and doc that described
the old behaviour in the **same** change. A fix that orphans a gotcha, a
workaround comment, or a runbook step is incomplete until that prose matches.
Skills that edit code or docs include an explicit stale-prose sweep; use it.

Before citing a path, option, task name or script in docs, verify it still
exists in the tree (`rg`, `task --list`, read the module). Fix or remove dead
references; never leave "see `scripts/foo.sh`" when the file is gone.
