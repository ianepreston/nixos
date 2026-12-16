# Local coordination contract

The standard-library helper `../scripts/factory.py` records tasks and makes
resource claims transactionally with SQLite on macOS/Linux. It performs no
agent dispatch, deployment or GitHub write; only `reconcile` reads PR state,
through `gh`. It is coordination for a trusted
supervisor and cooperating children, not access control. Other clones,
unrelated sessions, CI and host timers do not honor these claims automatically.

Run from any worktree of this checkout (or pass `--repo /absolute/worktree`).
State is `<git-common-dir>/software-factory/state.sqlite3`, never tracked.
The helper versions its schema and refuses an incompatible database without
changing it; preserve that state and reconcile using its originating helper.
Use the absolute helper path in child packets. Python 3 and Git are required.

```sh
factory_cli=/absolute/worktree/skills/software-factory/scripts/factory.py
factory_owner='<unique-supervisor-session-id>'
python3 "$factory_cli" show
python3 "$factory_cli" show --brief
python3 "$factory_cli" --owner "$factory_owner" init --max-active 1 --max-workers 2
# For accepted overlap:
python3 "$factory_cli" --owner "$factory_owner" limits --max-active 2 --max-workers 2
python3 "$factory_cli" reconcile
python3 "$factory_cli" --owner "$factory_owner" reconcile --apply
python3 "$factory_cli" --owner "$factory_owner" plan --data-file /tmp/factory-plan.json
python3 "$factory_cli" --owner "$factory_owner" task 123 --status ready --data-file /tmp/issue-123.json
python3 "$factory_cli" --owner "$factory_owner" claim issue:123
python3 "$factory_cli" --owner "$factory_owner" claim worker:implement-123 --issue 123
```

`init` sets limits on first initialization and never changes existing
limits. It is idempotent for the same owner and limits, and refuses a
different owner or limits. The helper supports one or two active issues and
one or two children; `validation` and `build` each have one slot. The commands
`build` covers, and who may run them, are the factory skill's **Build claim**
definition ([build-claim.md](build-claim.md)). `claim issue:<n>` records
a `queued` task with empty metadata when none exists; a worker/build/
validation claim requires an existing issue claim. Resource names are exactly
`issue:<number>`, `worker:<token>`, `build`, and `validation`. Tokens use letters,
digits, dots, underscores or hyphens. Different tokens count as different
children; use a fresh token per dispatch attempt and keep the runtime handle.

`plan --data-file` shallow-merges a JSON object into supervisor metadata. Save
the ordered finite issue batch, prioritization rationale (including enabling
work), overall action boundaries and pending batch-level decisions there.
This remains intact across takeover; task sort order is not queue priority.
When the user authorizes `hpp-1` validation, record the named host, deployments
and non-destructive checks, and the selected batch covered by the grant. Pass
that same scope to each validator; a session restart or child handoff alone
does not require renewed approval. Expanding the batch or action scope does.
`lease_push_grant` is optional: record it only when the user grants the
supervisor lease pushes to published task branches, as their words with the
scope (for example `"factory task branches only"`). Absent means no grant;
never infer one. What it permits is the factory skill's [Sync with
main](publishing.md#sync-with-main) rule.

`task` sets status and shallow-merges a JSON object from `--data-file` into the
task's metadata; it does not verify the truth of a status or enforce the phase
sequence. Save nested values in full when updating them. Store the acceptance
packet before dispatch; then update it with the returned runtime handle and
result. Suggested metadata fields:

| Field | Contents |
| --- | --- |
| `packet` | Scope, accepted decisions, dependencies, worktree, branch, base SHA, acceptance criteria, permitted actions |
| `children` | Dispatch token, purpose, harness, session/task/cancellation handles, running/terminal state |
| `evidence` | Head SHA, effective inputs, command/results, review revision, live closure/generation, manual observations; for the factory skill's [Ready to merge](ready-to-merge.md) conditions, `ci` (state and run URL for the head), `generated` (generators run, porcelain clean), `linux_checks` (`{<name>: "exit 0 @ <sha>"}` per affected check, `task check:linux` with its exit and SHA, the covering CI run, `none affected`, or `deferred: <reason>`, which blocks readiness) and `live` (evidence record path, or the unvalidated reason) |
| `waiting` | Previous phase, question/action, recommendation, exact resume condition |
| `decisions` | User answer, scope, applicable host/action/step and revision when relevant |
| `pr` | URL, head SHA, readiness (`ready` or the qualifiers the factory skill's [Ready to merge](ready-to-merge.md) names) and observed merge/rollout state |

`reconcile` checks each non-terminal task's PR: `pr.url`, else the one
same-repository PR on `packet.branch` (`--github-repo`, default
`ianepreston/nixos`). Several closed or merged PRs on that branch are reported,
not guessed; any open one keeps the task live. Without `--apply` it only reads,
over a read-only connection, and prints the proposed transitions plus the
registered worktrees of terminal tasks (path, branch, changed path count).
`--apply` needs the recorded owner and rereads each task, skipping one whose
status, metadata or claims changed since the read. For a merged or closed PR
it sets `merged` or `obsolete`; merges `number`, `url`, `state`,
`merged_at`/`closed_at` and `final_head` into `pr`, keeping the recorded
`head`; and marks each child whose `state` is not `done…` as
`stopped-unverified`, keeping `state_before_reconcile`. It never releases a
worker, build or validation claim: those are listed as `unresolved`, and the
issue claim stays while any remain; one with no dependent claim is released
under the same rule as `release`. The supervisor releases each unresolved
worker or build claim with `release` once runtime evidence confirms the child's
termination or the build's end, and a `validation` claim only by the
`validation` release rule below, then the issue claim; the factory skill's
[Fresh batch steps](intake.md#fresh-batch-steps) step 1 lists that evidence and
when to ask instead. Children recorded as plain strings are listed as
`children_unstructured` and left alone. It never touches an open PR's task or
removes a worktree.

Do not store credentials, decrypted inputs or raw private logs. Summarize
evidence; keep any sensitive supporting files local and out of PR bodies.
`show` includes the last 20 mutation events to help reconstruct interrupted
handoffs. Those events are history, not proof that an external action ran.

`show` prints every task with its full metadata, which grows with the batch.
`show --brief` prints only the supervisor's owner and limits, every claim, one
line per non-terminal task and the last 5 events without their data:

```json
{
  "database": "/abs/.git/software-factory/state.sqlite3",
  "supervisor": {"owner": "polly-abc", "max_active": 1, "max_workers": 2},
  "claims": [
    {"resource": "issue:123", "issue": 123},
    {"resource": "worker:review-123-a", "issue": 123}
  ],
  "tasks": [
    "123 reviewing https://github.com/ianepreston/nixos/pull/456 implement-123-a=done,review-123-a=running"
  ],
  "events": [
    {"id": 41, "at": "2026-12-15T17:02:11.000Z", "owner": "polly-abc", "command": "claim", "resource": "worker:review-123-a", "issue": 123}
  ]
}
```

A task line is `<issue> <status> <pr.url> <child>=<state>,…`, with `-` for
a missing URL or no children and `unstructured` for a child recorded as a
plain string. Read the full `show` when a decision needs a task's metadata.
`init`, `limits`, `takeover`, `plan`, `task`, `claim` and `release` also echo
the full snapshot after their change; pass `--brief` after the subcommand
(`task 123 --status reviewing --data-file … --brief`) for the brief form.
`reconcile` prints its own report and takes no `--brief`.

```sh
python3 "$factory_cli" --owner "$factory_owner" claim build --issue 123
# Run the granted covered command (build-claim.md) and confirm it exited.
python3 "$factory_cli" --owner "$factory_owner" release build
# Collect a terminal result before releasing the child slot.
python3 "$factory_cli" --owner "$factory_owner" release worker:implement-123
python3 "$factory_cli" --owner "$factory_owner" task 123 --status reviewing --data-file /tmp/issue-123-review.json
```

Claims do not expire and are not reentrant: claiming an occupied resource
fails even for the same issue/owner. After an uncertain result inspect `show`
and runtime state; never treat an existing claim as a new dispatch grant.
Issue release fails while any dependent claim remains. `validation` is
released in one of two ways:

- **In run:** the supervisor owner that ran the validation and holds its
  evidence record releases the claim once that record shows the required
  checks and observation completed and passed. Continuing the same owner's
  run after a user answer counts; a takeover does not.
- **Otherwise**, only after the user or operator confirms the host is safe to
  reuse. This covers a `validation` claim found at intake or after a
  takeover, even when its task's PR has merged: one from a previous or
  vanished session, one whose checks are unknown or failed, and an
  interrupted or failed activation.

A `validation` claim is never cleared by age. Which validation commands
also need `build` is part of the factory skill's [Build claim](build-claim.md)
definition.

On a new supervisor session, inspect the previous owner's runtime before
taking over. Stop if it might still be dispatching. After it has stopped:

```sh
python3 "$factory_cli" --owner '<new-session-id>' takeover --previous-owner '<recorded-old-session-id>'
```

Takeover compares the old owner and preserves every task and claim. Reconcile
children and host state before releasing anything or starting new work; a
crashed supervisor does not imply its children or activation have stopped.
Mutating commands reject a stale owner after takeover. Do not delete the
database or clear claims to bypass uncertainty. Change concurrency with
`limits`; lowering below current claims is refused. Follow the factory
skill's [Parallel pairing](intake.md#parallel-pairing) rule for overlap.

These reservations cannot close the crash window between persisting a dispatch
intent and receiving its handle. Use the worker token as the child's session
title, look for that title in the runtime before any resend (in Omnigent,
[the adapter](omnigent.md#discover-and-launch)), and treat ambiguity as
occupied capacity until reconciled. Similarly, no local record can prove host identity or replace
the activation checks in root guidance.
