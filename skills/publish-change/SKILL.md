---
name: publish-change
description: Compose the commit message and PR body for a change in ianepreston/nixos — the commit subject house style, the commit author and trailer rule, and the PR body format — with privacy per AGENTS.md. Use when writing a commit message or PR body here, or when a workflow (resolve-issue §8, a factory publisher) calls for its publish step; in solo or host sessions push transport, publication verification and worktree teardown stay in resolve-issue §8.
---

# Publish a change

This skill covers only the commit message, the PR body and privacy. In solo or
host sessions, push transport (with its host-access fallbacks), publication
verification and worktree teardown are in
[resolve-issue §8](../resolve-issue/SKILL.md#8-commit-pr-teardown). A conductor
running `issue-pipeline` follows its own publication rules for push transport,
verification and cleanup; those win over conflicting steps in resolve-issue
§8.

## Commit message

Use a subject in the house style (`<area>: <imperative>`, e.g. `valheim:
publish a player-count gauge from the notifier roster`).

The commit author is the checkout's configured Git identity; this step doesn't
change it. Never put a personal email or account identifier in a trailer; follow
the **PII never goes in git or GitHub** rule in
[AGENTS.md](../../AGENTS.md#pii-never-goes-in-git-or-github).

## PR body

PR bodies here are substantial — match the repo's existing ones (`gh pr list
--state merged --limit 3 --json body` if you need a model):

- `Closes #<N>.` on the first line.
- `## What` — the change, with the concrete output/behaviour where it helps.
- The design calls, each with the alternative you rejected and why. This is the
  part the user actually reads; a decision the issue left open belongs here even
  if they chose it in [resolve-issue Phase 4](../resolve-issue/SKILL.md#4-implement).
- `## What it does not do` — scope the issue explicitly excluded.
- Drive-by / ancillary changes from
  [resolve-issue Phase 6](../resolve-issue/SKILL.md#6-ancillary-sweep).
- `## Validation` — commands and outcomes, including failed, skipped, and
  deferred checks. For each incomplete check, name the reason, the steps
  still to run, and the evidence that would complete validation.
