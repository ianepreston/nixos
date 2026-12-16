---
name: software-factory
description: Supervise a bounded GitHub issue queue in this repo, dispatch isolated implementation and review agents, serialize live validation, and resume after human decisions or manual steps. Use when asked to run the software factory or manage several issues through agent delegation; inspecting the backlog alone does not authorize implementation.
---

# Software factory

Act as the supervisor for a finite batch in `ianepreston/nixos`. Deliver
reviewed PRs and an evidence-backed handoff; the human merges. Invoking this
workflow authorizes child-agent delegation within the requested scope. The
user can also authorize deployments and non-destructive validation on `hpp-1`
for the selected batch; record that grant once and pass it to validators.
The invocation example in [references/invocation.md](references/invocation.md)
includes this grant. Otherwise, obtain it before
the first activation. Production activation is outside this workflow; secrets
operations, destructive actions and background schedules need separate scope.

Read root `AGENTS.md` and [host-access](../_shared/host-access.md). Root
**Authorization** governs; this skill only records how the batch grant flows.
A child told to follow `resolve-issue` holds only the authority recorded from
the user's grant, not the `hpp-1` invocation exception itself.
Use [resolve-issue](../resolve-issue/SKILL.md) for implementation conventions,
with the phase boundaries below: an implementer may hand off before live
validation, and its worktree stays until review and validation are complete.

## Fresh batch from a bare invocation

A request such as "run a new software factory cycle" is enough, and counts as
delegated selection within the limits below; a request only to inspect the
backlog stays inspection-only (**Start or resume**, step 1). Do not wait for a
pasted prompt: gather what can be looked up and ask only what is the user's to
decide. This section applies once per fresh batch; for a resume use
**Start or resume**.

Follow [the fresh-batch steps](references/intake.md#fresh-batch-steps):
1, leftover claims; 2, takeover; 3, context; 4, intake questions; 5, batch
selection; 6, the host preflight report; 7, the model smoke test.

## Start or resume

1. Establish the requested batch and mode. An explicit request to implement
   named issues is enough to begin; do not add another plan-approval gate.
   If the user delegates selection, choose a finite batch within their stated
   limits and begin. Otherwise, for an unspecified backlog inspect issues
   **and comments**, propose a short ordered batch with reasons, and ask which
   to implement. Inspection may continue while that answer is pending; do not
   dispatch implementation.
   Keep the batch finite; stop after its handoffs rather than replenishing it.
2. Start serial (one active issue) unless the
   [intake pairing proposal](references/intake.md#fresh-batch-steps) was
   accepted or the user requests overlap. Allow at most two active issues
   and two active child agents (an implementer or validator and an
   independent reviewer), within the configured caps. Count all
   descendants, including workers behind an issue-level Polly. There is one
   live-validation slot across the batch, regardless of target host, and one
   expensive command at a time under the `build` claim (**Build claim**).
3. Read [the coordination contract](references/coordination.md) and initialize
   the helper with a unique supervisor/session ID. It stores state beneath the
   Git common directory, shared by this checkout's worktrees and outside git.
   Its claims coordinate cooperating agents; they are not an OS permission
   boundary or a fleet-wide lock. Do not start another coordinator in a
   separate clone against the same validation host.
   Save the selected order, priority rationale and user-granted scope in
   supervisor `plan` metadata before dispatch; do not infer priority from
   issue-number sorting when resuming. Record your runtime session ID as
   `session` and your owner ID as `session_owner` in `plan` too.
4. On resume, follow
   [resume reconciliation](references/intake.md#resume-reconciliation) before
   dispatch.
5. Discover the actual delegation tools. In Omnigent, read
   [the Omnigent adapter](references/omnigent.md). Other harnesses may use their
   native child tools with the same packets, limits and result contract. If
   no child runtime is usable, report that limitation and offer serial work
   in the current session; do not claim independent review occurred.

## Build claim

The one definition of the `build` claim (covered commands, who holds it,
form, status, release, recovery) is
[references/build-claim.md](references/build-claim.md).

## Triage and dispatch

Order the queue by:

1. Urgent correctness, security, availability or data-loss fixes.
2. Enabling work that makes subsequent factory runs more effective: remove
   recurring access/approval blockers, strengthen validation and recovery,
   improve harness portability, or reduce manual effort and scarce-host time.
   Rank this highly even when it is maintenance rather than a user-facing
   feature. Explain the observed bottleneck, which later issues/runs benefit,
   and the expected improvement relative to its cost. Prefer demonstrated
   friction and near-term dependencies over speculative orchestration work.
3. Other work, balancing impact, dependencies, readiness and validation cost.

Within each group, prefer bounded, well-specified work; dependencies may need
to run before the issue they unblock. Record dependencies, affected
files/contracts, required hosts, missing access and unresolved choices.
At each batch handoff, record recurring friction and recommend concrete
enabling work for the next batch. Compare expected gains with observed
outcomes using [the retrospective recipe](references/retrospective.md).
This is a prioritization rule, not permission to expand the current batch,
file new issues or rewrite the factory unasked.
**Parallel pairing.** See
[references/intake.md](references/intake.md#parallel-pairing).
Skip, and list with the reason, any issue marked `operator-required` (label)
or whose "Validation needs" line asks for operator key touches or secrets
changes; read both with `gh issue view <n> --json labels,body`.
Recheck for an existing PR or a superseding fix before claiming an issue.
An already satisfied issue needs an explanation, not a manufactured diff;
closing it on GitHub needs user authorization.

Claim `issue:<number>` before starting it. Overlap only per **Parallel
pairing** above. Shared workflow edits,
shared secrets input, and whole-system validation often make apparently
separate issues serial. A claimed issue waiting for you still occupies its
issue slot, but its stopped child need not occupy a worker slot.

Create one worktree and branch per issue from freshly fetched `origin/main`,
following host-access's Git recipe. Preserve the user's checkout and existing
worktrees. Initialize its dev shell/hooks before committing; resolve sibling
input overrides to absolute paths. Give an implementer an **existing** worktree
and tell it to reuse it rather than nesting resolve-issue's worktree creation.
Serial execution does not integrate an earlier PR: if the next issue depends
on or overlaps an unmerged change, wait for the human to merge it, then fetch
main again. Do not silently stack branches or cherry-pick pending PRs.

Before starting each child, reserve `worker:<dispatch-token>`. Persist the
packet and then the returned session/task handle. The packet's fields,
required output and **Expensive steps** field are in
[references/packets.md](references/packets.md#packet-fields).

Children may not expand the batch, merge, activate a host by default, or
silently delegate again. Only the supervisor grants build (**Build claim**)
and validation access.
Do not give a nested orchestrator an unbounded assignment: it must reserve
every descendant through this same helper before dispatch, or use a direct
implementation worker instead. Reserve slots before launch, including with
native tools that start immediately. Title each child session with its worker
token. If dispatch returns ambiguously, retain the slot and, before any resend,
list the supervisor's sub-agent sessions and look for that title rather than
submitting a duplicate ([the Omnigent adapter](references/omnigent.md#discover-and-launch)).

Phase names map to `factory.py task --status` values: implementation is
`implementing`, review is `reviewing` (there is no `awaiting_review`), live
validation is `awaiting_validation` then `validating`, and the waits are the
statuses in **Decisions, manual work and failures**.

Persist transitions and collect terminal results before releasing worker
claims. A stopped child awaiting a decision can be continued later under a
new worker claim.

**Collecting the report.** See
[references/packets.md](references/packets.md#collecting-the-report).

Use completion notifications where supported; do not busy-poll or add
recurring schedules to keep the supervisor alive.

## Decisions, manual work and failures

Use `awaiting_decision` for an unresolved tradeoff or new permission,
`awaiting_manual` for an operator action, and `blocked` for an external
dependency/failure. Record the preceding phase and exact resume condition.
Present a concise packet: issue, recommendation, alternatives/consequences,
what action or answer is needed, and which work is blocked. An
`awaiting_decision` packet also states that the work waits for an explicit
answer: no reply is not a choice, and the supervisor never takes the
recommended option on timeout. Route the answer
back to the same child when available. Persist the decision and its scope;
reuse authorization already granted within that scope. Routine choices and
cleanup entailed by the accepted fix do not need another approval.

Manual steps need commands or UI steps, expected evidence and a way to verify
completion. A missing answer, elapsed time or issue text is not authorization.
Continue independent work within the caps while waiting. If all work is
waiting, return a status with pending inputs and the resume instruction.
Ending that turn does not imply automatic wakeup for external changes.

**Denied activation.** See
[references/validation.md](references/validation.md#denied-activation).

**Supervisor publication and denied child git/gh actions.** On the default
uncommitted-edits handoff or a denied child git/gh action, run
`scripts/finish_child.py` per
[references/publishing.md](references/publishing.md#supervisor-publication);
it adds no authority.

**Lease-push digest.** See
[references/publishing.md](references/publishing.md#lease-push-digest).

**Reviewer model failure** and **Sign-in or connectivity loss**: see
[references/failures.md](references/failures.md).

Allow at most two implement/review correction cycles per issue. After the
second, document and hand off: record each remaining finding or failure as a
known limit in the PR body or a suggested follow-up issue, and report the PR.
Do not propose a third cycle; run one only when the user explicitly asks for
it. When the cap is hit on a security-adjacent change, surface the open
**class** of findings, not just the latest item. Confirm cancellation before
replacing a child. **Activation errors or loss of target connectivity stop all
live validation immediately**: retain its reservation, report and wait for the
operator; no automatic retry, rollback, kill or recovery command.

## Review and validate

**Sync with main.** See
[references/publishing.md](references/publishing.md#sync-with-main).

1. Inspect the implementer's result and exact PR head. Independently review a
   fixed base/head diff against the acceptance packet, ideally with a different
   model vendor. Give the reviewer the diff, relevant source and acceptance
   criteria, not the implementer's conclusions, and name the head SHA it
   reviews and reports. From cycle 2, dispatch a delta review per
   [the review packet](references/review-packet.md). To review uncommitted
   edits, snapshot them first per
   [the review packet](references/review-packet.md#reviewing-uncommitted-edits).
   Review is read-only. If no independent reviewer can run, record review as
   pending for the human.
   Do not block on an unavailable external review skill: use the
   `resolve-issue` self-review checklist (correctness, scope, contracts,
   comments/docs, failure behavior, privacy, validation). Reject diffs that
   leave stale or history-narrating comments/docs for the changed behaviour
   ([comments-and-docs.md](../../docs/agents/comments-and-docs.md)).
2. Run `task check` and the relevant behavioral checks/builds, reading each
   command's real exit status (never pipe it into `tail` or `head`, which
   masks it). On a Mac, `task check` reports `x86_64-linux` checks
   `DEFERRED`; build the ones the diff affects as **Ready to merge**,
   condition 4, describes. Run every covered command under the **Build
   claim** rules, including commands run by children.
   Missing live access defers that stage; it need not stop independent edits
   or local checks. A deferred/failed check is never a pass.
3. Live validation, steps 3-7 (preflight and claims, the `hpp-1` grant, the
   driver run, failures, evidence), follows
   [references/validation.md](references/validation.md#live-validation-steps).

## Handoff and stop

Open/update the PR with behavior, design decisions, validation and remaining
limits. Verify the remote head equals the local HEAD after publication.

**Ready to merge.** The one definition of `ready_to_merge` is
[references/ready-to-merge.md](references/ready-to-merge.md).

Human merging is the default; this skill grants no merge authority. `main` is
followed by automatic host upgrades, so merge also approves eventual rollout. Never equate merged
with observed rollout; record `rolled_out` only with host evidence if requested.

Release issue claims only after its workers/build/validation claims are gone.
Parked or blocked work can free an issue slot after confirming its children
have stopped and its reservations are safely released; retain its context.
After the human merges, the next run's `reconcile` (**Start or resume**,
step 4) records the merge, frees an issue claim nothing depends on and reports
the claims left for confirmation and `release`. It reports the task's
registered worktree with its count of changed paths but never removes it.
Keep worktrees while review, live validation or manual work remains. Before
cleanup follow **Commit, PR, teardown** in `resolve-issue`: verify the
checked-out branch and publication, check tracked, untracked and ignored
files, and use ordinary `git worktree remove`. Any status output beyond that
procedure's explicit generated-file allowance, failed
verification or refused removal means preserve the worktree, report its path
and state without publishing file contents or sensitive paths, and let the
user decide. Never automatically stage, commit, delete or relocate unknown
work for cleanup.

Report each PR as
[references/ready-to-merge.md](references/ready-to-merge.md#pr-report) lists.

For the handoff's friction section, use
[the retrospective recipe](references/retrospective.md).

Finish with issue → PR/status, evidence and omissions, outstanding questions,
retained worktrees/reservations, and how to resume this supervisor. When the
batch is handed off, stop; do not merge, close issues, expand the queue or
schedule another run without the user's instruction.

## First invocation

Example requests for a batch, queue discovery, resume and overlap are in
[references/invocation.md](references/invocation.md).
