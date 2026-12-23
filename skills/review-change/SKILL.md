---
name: review-change
description: Review a change in ianepreston/nixos — a PR, a branch, base/head SHAs or uncommitted edits — against its issue's acceptance criteria, read-only; walk the correctness, scope, contracts, architecture, comments/docs, failure, privacy and validation checklist, label each finding and return a verdict. Use when asked to review a PR, branch or diff in this repo ("review PR 1490", "review this branch against #1492"), or when another workflow (resolve-issue's self-review, a factory reviewer) calls for its review step; not for general code questions or explaining code.
---

# Review a change

Review a fixed revision of this repo against acceptance criteria and return
labelled findings and a verdict. The review is **read-only**: it never edits,
commits or pushes. The rules it checks against are `AGENTS.md` and the topic
guides it indexes; this skill is the procedure, not a second copy of them.

## Inputs

- **Revision.** One of:
  - a PR number — `gh pr view <N> --json baseRefName,headRefOid`, then diff
    the merge base with that base branch against the head SHA;
  - a branch — diff `origin/<default>...<branch>`;
  - base and head SHAs — diff `<base>...<head>`;
  - uncommitted edits — snapshot them first
    ([Reviewing uncommitted edits](#reviewing-uncommitted-edits)).

  Name the head SHA reviewed in the report.
- **Acceptance criteria.** An issue number (`gh issue view <N> --comments`;
  the design is often renegotiated in the comments) or an explicit list. A
  caller may give a fixed acceptance bar; judge every finding against it.

Before diffing, fetch what the revision is read from and check each fetch's
exit status. For a PR, fetch the base branch into `origin/<base>` and
`refs/pull/<N>/head`, then confirm `headRefOid` from `gh pr view` resolves
locally (`git rev-parse --verify '<headRefOid>^{commit}'`) before reviewing.
For a branch input, refresh the `origin/*` refs the diff reads; for a
self-review diff, refresh `origin/<default>`. Fetch only into remote-tracking
refs (`refs/remotes/origin/*`) or `FETCH_HEAD`, never into `refs/heads/*`:
the fetch must move no branch or worktree checkout, so `gh pr checkout` is
not a fetch route. Fetch through the configured remote with the bounded
transport in [host-access](../_shared/host-access.md#git-against-origin). If
that fails (on a workstation with no github.com master it fails with
`Permission denied (publickey)`), repeat the same refspecs as an anonymous
fetch of this public repo through host-access's
[HTTPS fallback](../_shared/host-access.md#https-fallback), URL checks
included. `gh` reads PR metadata only; it cannot supply the commits. If the
head still does not resolve locally, stop and report it as unavailable.
Never review whatever commit happens to be checked out in place of the
requested head, and never use an unrefreshed `origin/<base>` as the merge
base; if the base cannot be refreshed, stop and report that.

Read the whole diff against the base (`git diff origin/<default>...HEAD`
plus any uncommitted changes, when reviewing your own worktree), and the
source around it where the diff alone does not settle a question.

## Reviewing uncommitted edits

A base SHA plus a saved diff is not a revision: to review uncommitted edits,
first snapshot the worktree as a commit that moves no ref, index entry or
file, and review that SHA and the `git diff <base> <snapshot>` it describes.
The subshell below builds the commit from a temporary index in a private
directory, removes that directory either way, prints only the snapshot SHA,
and exits non-zero if any git stage fails. Start (or dispatch) the review
only after it exits 0 and prints a SHA:

```sh
(d=$(mktemp -d) || exit
  export GIT_INDEX_FILE="$d/index"
  git -C <worktree> read-tree HEAD && git -C <worktree> add -A &&
    t=$(git -C <worktree> write-tree) &&
    git -C <worktree> commit-tree -p HEAD -m 'review snapshot' "$t"
  s=$?; rm -rf "$d"; exit "$s")
```

A later edit is a new snapshot, and its review is a new revision.

## Checklist

Work through every item, noting a finding or "clear" for each:

1. **Correctness** — it does what the issue asks, including edge cases (absent
   vs zero, empty input, first run, restart). Where it matters, check the
   rendered config or output, not just the source. An organization-only change
   (architecture rule 8) proves its "no rendered change" claim with
   `task compare:configs BASE=origin/<default> -- --expect-same-all`, or names
   the configurations it intends to change
   ([how](../../docs/agents/testing-and-bootstrap.md#flake-checks-task-check-and-ci)).
   That result is the evidence for unchanged toplevels; review what it cannot
   see, such as option values consumed by tasks and checks, assertion
   messages and generated docs.
2. **Scope** — judge the diff against the acceptance criteria; do not widen
   them. Nothing the issue ruled out, no unrelated churn, and every ancillary
   change was approved (in `resolve-issue`, by its ancillary sweep).
3. **Existing contracts** — published option surfaces and contracts keep their
   shape (or the change is called out), the `AGENTS.md` architecture rules
   hold, and docs or skills describing the touched behaviour still match it.
4. **Architecture anti-patterns** — within that scope, flag what the diff adds
   or touches against the
   [anti-pattern checklist](../../docs/agents/architecture.md#anti-pattern-checklist):
   a copied literal with no published contract or second source of truth; an
   escape hatch without a typed common case and a stated reason; an app-name
   exception in infrastructure or a mirrored `my*` option shape. Check rule
   5's extraction threshold, and for an engine/app swap or rename, references
   left stale (the
   [swap sweep](../../docs/agents/architecture.md#engineapp-swap-sweep)).
   Pre-existing instances the diff doesn't touch are not findings.
5. **Comments and docs** — flag stale or history-narrating comments/docs left
   by the change for the touched behaviour (finished migrations,
   "previously/used to/was replaced by", restated code). Present-tense
   why-nots, safety constraints, and valid current lifecycle phrasing stay.
   See [comments-and-docs.md](../../docs/agents/comments-and-docs.md).
6. **Failure behavior** — when a dependency, secret, host or network is
   missing, it fails in the intended direction and visibly; nothing is
   silently skipped or reported as success.
7. **Privacy** — scan the diff, regenerated outputs
   (`docs/reference/options.md` and other generated docs), rendered option
   `description` strings, commit messages, the PR body and evidence (including
   quoted logs) for PII and secret material. Classify each suspected PII hit
   against both the **PII** and **Not PII** lists in
   [AGENTS.md](../../AGENTS.md#pii-never-goes-in-git-or-github), quoting the
   matching list item. Entries covered by **Not PII** are never privacy
   findings.
8. **Validation** — every claim the PR makes is backed by a check that ran and
   fits the change; failed, skipped and deferred checks are named.

Two rules apply across the checklist:

- **All findings of a class in one pass.** When a defect is one instance of a
  class (for example, every sink that copies a value into evidence or a log),
  enumerate the whole class now rather than the first instance found.
- **Plausibility ceiling.** For security-sensitive scripts (credentials,
  evidence, redaction, anything parsing untrusted input), flag failure modes
  plausible at the documented trust boundary, including attacker-controlled
  input the tool is meant to process; skip contrived constructions that
  require a capability the boundary already grants.

## Finding labels

Every finding carries `reachable-in-normal-use` (a normal operator or user
action, input or configuration triggers it) or `theoretical` (it needs a
contrived sequence, environment or capability). Only
`reachable-in-normal-use` findings can block; `theoretical` ones are
non-blocking notes. A caller may add labels of its own (the factory's delta
review adds `new-class`).

## Review sources

A review facility the runner provides (a harness review skill or command) may
augment the checklist: run it as well and fold in its findings, but it neither
replaces nor changes the checklist. If none is available, the checklist alone
completes the review; do not block on or go looking for one. Use a separate
reviewer agent only when the session permits spawning one; give it the diff
and acceptance criteria rather than your conclusions.

## Report

- The head SHA reviewed and the acceptance criteria used.
- The base and head revisions and which source resolved each (direct fetch,
  HTTPS fallback, or local commits for uncommitted edits).
- Each checklist item: its findings or "clear".
- Blocking findings in full, each with `file:line`, its label and the failure
  it causes; everything else as short non-blocking notes.
- Which review sources ran.
- Verdict: `APPROVE`, or `REQUEST_CHANGES` when any blocking finding remains.

A caller wraps this report in its own format (the factory's FACTORY-REPORT
block) and decides what to do with the findings.
