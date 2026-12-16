# Review packet template

Use for every `review` dispatch so cycles converge, alongside the inputs
required by **Review and validate** in `SKILL.md`.

Include in the packet:

- **Acceptance bar.** The bar recorded in the task's packet at dispatch
  ([packets.md](packets.md#packet-fields)), against which every finding is
  judged.
- **Finding labels.** Every finding carries `reachable-in-normal-use` (a
  normal operator or user action, input or configuration triggers it) or
  `theoretical` (it needs a contrived sequence, environment or capability).
  Only `reachable-in-normal-use` findings can block; `theoretical` ones are
  non-blocking notes. In a delta review, a finding of a class cycle 1 did not
  raise also carries `new-class`.
- **Delta review (cycle 2 on).** The packet gives the reviewer the prior
  cycle's findings, the diff since the last reviewed head (when `origin/main`
  was merged in between, the interdiff of the PR's own base/head diffs, not
  main's changes) and the acceptance bar. The reviewer verifies each prior
  finding as fixed or still open and reviews only the changed lines. A new
  finding outside the changed lines is non-blocking unless it is a
  `reachable-in-normal-use` correctness, security or data-loss defect.
- **Verdict format.** Report blocking issues only, plus short non-blocking
  notes. End the turn with the complete report followed by the FACTORY-REPORT
  block (the packet's required output in
  [packets.md](packets.md#packet-fields)), with `role: review`, `head:` the
  head SHA this packet names as the revision under review (never `none`; for
  uncommitted edits, the snapshot commit from [Reviewing uncommitted
  edits](#reviewing-uncommitted-edits)) and `verdict:` `APPROVE` or
  `REQUEST_CHANGES`; a progress note is not a report.
- **All findings of a class in one pass.** When a defect is one instance of a
  class (for example, every sink that copies a value into evidence or a log),
  enumerate the whole class now rather than the first instance found.
- **Plausibility ceiling.** For security-sensitive scripts (credentials,
  evidence, redaction, anything parsing untrusted input), flag failure modes
  plausible at the documented trust boundary, including attacker-controlled
  input the tool is meant to process; skip contrived constructions that
  require a capability the boundary already grants.
- **Privacy.** Scan the diff, regenerated outputs (`docs/reference/options.md`
  and other generated docs), rendered option `description` strings, commit
  messages, the PR body and evidence (including quoted logs) for PII and secret
  material. Classify each suspected PII hit against both the **PII** and
  **Not PII** lists in
  [AGENTS.md](../../../AGENTS.md#pii-never-goes-in-git-or-github), quoting the
  matching list item. Entries covered by **Not PII** are never privacy findings.
- **Scope.** Judge the diff against the acceptance contract; do not widen it.
- **Architecture.** Within that scope, flag what the diff adds or touches
  against the
  [anti-pattern checklist](../../../docs/agents/architecture.md#anti-pattern-checklist):
  a copied literal with no published contract or second source of truth; an
  escape hatch without a typed common case and a stated reason; an
  app-name exception in infrastructure or a mirrored `my*` option shape; and
  references left stale by a rename or engine/app swap (the
  [swap sweep](../../../docs/agents/architecture.md#engineapp-swap-sweep)).
  Pre-existing instances the diff doesn't touch are not findings. When the
  packet claims an organization-only change (rule 8), the supervisor's
  `task compare:configs` result is the evidence for unchanged toplevels; review
  what it cannot see, such as option values consumed by tasks and checks,
  assertion messages and generated docs.
- **Comments and docs.** Flag stale or history-narrating comments/docs left
  by the change (finished migrations, "previously/used to/was replaced by",
  restated code). Present-tense why-nots, safety constraints, and valid
  current lifecycle phrasing stay. See
  [comments-and-docs.md](../../../docs/agents/comments-and-docs.md).

Implementer sink lists are in [packets.md](packets.md#packet-fields); the
correction-cycle cap with its document-and-hand-off default is in `SKILL.md`
(**Decisions, manual work and failures**).

## Reviewing uncommitted edits

A base SHA plus a saved diff is not a revision: to review uncommitted edits,
first snapshot the worktree as a commit that moves no ref, index entry or
file, and give the reviewer that SHA and the `git diff <base> <snapshot>` it
describes. The subshell below builds the commit from a temporary index in a
private directory, removes that directory either way, prints only the snapshot
SHA, and exits non-zero if any git stage fails. Dispatch the review only after
it exits 0 and prints a SHA:

```sh
(d=$(mktemp -d) || exit
  export GIT_INDEX_FILE="$d/index"
  git -C <worktree> read-tree HEAD && git -C <worktree> add -A &&
    t=$(git -C <worktree> write-tree) &&
    git -C <worktree> commit-tree -p HEAD -m 'review snapshot' "$t"
  s=$?; rm -rf "$d"; exit "$s")
```

A later edit is a new snapshot, and its review is a new revision.
