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
The invocation example below includes this grant. Otherwise, obtain it before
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

1. Run `python3 skills/software-factory/scripts/factory.py show` first, then
   `reconcile` (a dry run) to see which recorded tasks' PRs have merged or
   closed, the claim it would release and the `unresolved` claims it keeps.
   Every check below is read-only, so evaluate them all before step 2. A
   leftover claim is **provably dead** when all of these hold:
   1. the previous supervisor has stopped: the takeover check in **Start or
      resume**, step 4, passes;
   2. every PR recorded for the claim's issue is merged or closed: `reconcile`
      proposes `merged` or `obsolete` for its task, or, for a task already
      recorded terminal, `gh pr view` on its `pr.url` shows it;
   3. every child recorded for that issue is confirmed stopped in the runtime
      (in Omnigent `sys_session_get_info`: no running turn, no pending
      prompt), and its report and history show that nothing it launched
      (build, monitor, validator) is still running. A `build` claim also
      needs the session that ran the build identified (a recorded child or
      the previous supervisor) and passing the same test;
   4. it is not a `validation` claim. A leftover `validation` claim is
      released only after the user or operator confirms, per the
      `validation` release rule in
      [the coordination contract](references/coordination.md).

   A check that cannot be resolved means ask: a missing or mismatched handle,
   a child recorded only as a string (`children_unstructured`), a runtime
   error, a session the runtime no longer finds (`session_not_found` is not
   evidence that it stopped), an open PR, no PR or an ambiguous one (the
   task's `reason` or `error` in the report), or a claim with no task.
   If every leftover claim is provably dead or is one `reconcile` releases
   itself, do not ask: take over (step 2), run `reconcile --apply`, `release`
   each remaining worker and build claim, then the issue claim, and report
   each release with its resource, issue, previous owner, PR number and
   state, and each child's session ID and observed runtime status. Report any
   other non-terminal task and ask before adopting it. Otherwise report
   every leftover claim and non-terminal task (resource, issue, owner, the
   check that failed) and ask before taking over or touching any. Beyond
   this rule a fresh batch never releases or adopts claims or non-terminal
   tasks on its own.
2. To take over a previous supervisor, follow the takeover check in
   **Start or resume**, step 4, deriving the owner and runtime status rather
   than asking. Takeover preserves every claim; after it, release only the
   claims step 1 proved dead.
3. Gather context yourself: `origin/main`, open PRs with head SHAs, the
   `reconcile` report (PR state, head changes, worktrees), tasks waiting on a
   lease push (a local head that rewrote its published PR head; list them in
   the **Lease-push digest**), open issues **with comments**, local worktrees
   and stale branches. Report stale branches and worktrees; never delete them
   unasked.
4. Intake, once, for only what was not supplied: batch size (default 3
   issues), child cap (default 2) and whether the user grants deployments and
   non-destructive validation on `hpp-1` for this batch. Without that grant
   plan no activation; never infer it. When the grant is given, also ask
   whether the operator's security key is present and an SSH master to the
   host can be opened for this session ([host access](../_shared/host-access.md)
   needs one for a deploy). Record the answer in `plan`; if it is no,
   uncertain or missing, plan no live stage for the batch. Docs-only work
   needs no host. Apply the child cap (and issue cap) with `init`/`limits` so
   overlap never exceeds it.
5. Select the batch by **Triage** and propose it; begin unless the user asked
   to approve it first.
6. Before the first long build or live run of the batch (and again on resume),
   give the **host preflight report**, problems first, before starting that
   work: the result of `task ssh:preflight HOST=<host>`, the host's next
   `nixos-upgrade` timer fire, its running state and failed units, and the
   recorded security-key and master answer from intake, so a baseline fault,
   imminent auto-upgrade or missing key is known before it spoils a run.
   The `validate:<host>` driver repeats the transport probe itself but goes
   on to check and any authorized switch, so it does not replace this report.
   Each live validation gets a current report (**Review and validate**,
   step 3). A batch with no live stage skips the host items.

## Start or resume

1. Establish the requested batch and mode. An explicit request to implement
   named issues is enough to begin; do not add another plan-approval gate.
   If the user delegates selection, choose a finite batch within their stated
   limits and begin. Otherwise, for an unspecified backlog inspect issues
   **and comments**, propose a short ordered batch with reasons, and ask which
   to implement. Inspection may continue while that answer is pending; do not
   dispatch implementation.
   Keep the batch finite; stop after its handoffs rather than replenishing it.
2. Start serial: one active issue, at most two active child agents (an
   implementer or validator and an independent reviewer). If the user requests
   overlap, allow two active issues, still within the configured child cap. Count all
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
4. On resume, read state before dispatch. Reconcile recorded children with
   runtime status/history, branches and PR heads with GitHub, and reservations
   with actual work. Treat `idle` or a successful tool return as insufficient
   evidence that a task passed. A new supervisor may take ownership only after
   confirming the old supervisor has stopped; takeover preserves claims.
   Derive the old supervisor's owner from `show` (`supervisor.owner`) and its
   runtime handle from `plan` `session`, valid only if `session_owner` equals
   that owner; read the session's status from the runtime (in Omnigent
   `sys_session_get_info`: no running turn, no pending prompt). A missing or
   mismatched handle, a runtime error, a session the runtime no longer finds
   or another unresolved status blocks takeover: ask the user.
   After `takeover`, update `session` and `session_owner`. Give the host
   preflight report (**Fresh batch**, step 6) before any live stage you resume.
   A missing or uncertain child remains counted until its termination is
   confirmed. An interrupted validation claim follows the coordination
   contract's `validation` release rule and is never cleared by age.
   Settle merged or closed PRs with `reconcile`: its dry run lists, per task,
   the PR found, the proposed status (`merged`, or `obsolete` for closed
   unmerged), a final head that differs from the recorded one, the children
   it would mark `stopped-unverified`, the claim it would release and the
   unresolved claims it keeps. The PR state decides, not head equality; a
   rebased or squash-merged head is reported, not refused. `reconcile --apply`
   records the status and PR facts and marks those children, but releases
   only an issue claim with no worker/build/validation claim beside it: a
   merged PR proves neither that a child stopped, that a build finished, nor
   that the validation host is safe. Release each reported unresolved worker
   or build claim with `release` once its child's termination or its build's
   end is established by the evidence in **Fresh batch**, step 1, conditions
   2 and 3, and a leftover `validation` claim only by the coordination
   contract's `validation` release rule; then release the issue claim. Ask when that evidence cannot be resolved.
   A task whose PR is open, or with no PR or an ambiguous one, is left as it is.
5. Discover the actual delegation tools. In Omnigent, read
   [the Omnigent adapter](references/omnigent.md). Other harnesses may use their
   native child tools with the same packets, limits and result contract. If
   no child runtime is usable, report that limitation and offer serial work
   in the current session; do not claim independent review occurred.

## Build claim

This is the one definition of what the `build` claim covers. It covers these
commands, run by the supervisor or any descendant (implementer, reviewer,
validator, nested worker):

- `task check`, `task check:linux` and any `scripts/flake-checks.sh` mode;
- any `nix build` or `nix flake check`, directly or through a task
  (`task build`, `task build-all`, `task docs:options`);
- `nix eval` of a host configuration or a flake check
  (`.#nixosConfigurations.<host>…`, `.#checks.<system>.<name>…`);
- `task validate:<host>`, which builds the closure and also needs the
  `validation` claim;
- mutation-test loops: a check or test rerun against deliberately broken
  inputs. Run the iterations one after another, never in parallel; the whole
  loop is one covered command;
- `task hashes` and other network prefetch loops over many pins.

Cheap checks stay outside it: a single script's tests, `shellcheck`, `ruff`,
`nixfmt` on edited files, `python3 scripts/doc-links.py`,
`python3 scripts/skill-adapters.py` and `git diff --check`.

- **Who holds it.** Only the supervisor claims `build`
  (`claim build --issue <n>`), for one covered command or one agreed sequence
  at a time across the batch. Before starting, record the command, timeout,
  expected duration, log path and start time in the task's `evidence` so a
  resume can tell what holds the claim.
- **Descendants.** A descendant runs a covered command only while the
  supervisor holds `build` for it: either its packet's **Expensive steps**
  field grants that exact command, or it asks the supervisor and waits for
  the grant. Any other covered command, including a variant with different
  flags or attributes, needs a new grant. A nested orchestrator asks the same
  way; it never claims `build` itself.
- **Form.** Every covered command runs in the foreground under
  `timeout <seconds>`, with its output written to a log file and its real
  exit status read (`timeout 3600 task check >"$log" 2>&1; echo "exit=$?"`;
  never piped into `tail` or `head`). The runner neither backgrounds it nor
  ends its turn while it runs. On a Mac, an `x86_64-linux` check uses the
  remote-builder form in **Ready to merge**, condition 4, never a parallel
  local build. A timeout (exit 124) is a failed run: report it with the log,
  do not rerun it unasked.
- **Status.** Every status to the user while a covered command runs (when it
  starts, at each update while waiting, and whenever the user asks whether it
  is stuck) names the command, the elapsed time against the expected
  duration, and the log path. Past the expected duration, say so and read the
  log's latest lines before calling it hung.
- **Release.** Release `build` only after the command has exited: the
  supervisor saw its exit status, or the child's report lists it under
  `checks` and names nothing covered under `still-running`.
- **Recovery.** A covered command still running after its runner's turn
  ended (an interrupted or noncompliant run) is recovery, never a permitted
  way to run one: the child reports it under `still-running`, the supervisor
  keeps `build` and the worker claim, and follows **Collecting the report**
  until it has exited.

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
outcomes when available. This is a prioritization rule, not permission to
expand the current batch, file new issues or rewrite the factory unasked.
**Parallel pairing.** The user's caps win; this factor selects among eligible
items and never raises them. When the primary item will enter a long wait
(review loop, validation slot, human merge), prefer, within the caps, a
lower-priority item whose scope is disjoint and which has no ordering
dependency. Record each candidate's scope (paths, contracts, hosts, secrets
input, validation and build slots) in `plan` metadata and compare it for:
path-prefix overlap, a shared module or option surface, the same app, the same
host or secrets input, and the single validation/build slots. Any overlap, or
a dependency either way, keeps the pair serial; record the pairing and its
reason, or the refusal, in `plan`.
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
packet and then the returned session/task handle. The packet contains:

- Issue URL, current scope/exclusions, accepted decisions and dependencies.
- Repository/worktree/branch, base SHA, permitted files or contracts.
- Concrete acceptance criteria, required checks and behavioral validation.
- The **acceptance bar**, fixed at dispatch and quoted unchanged to every
  review cycle: the acceptance criteria plus correctness, security or
  data-loss defects reachable in normal use. Nothing else blocks; the
  [review packet](references/review-packet.md) labels findings against it.
- Role (`implement`, `review`, `validate`, or `explore`), worker reservation,
  the supervisor to contact, and whether further delegation is permitted.
- Allowed actions and any **actual user-granted** host/action authority.
- The **implementer** git policy: for every harness, the default is to leave
  edits **uncommitted** and report the diff and checks; the supervisor publishes
  with `scripts/finish_child.py`. Record this policy in `plan` at batch start.
  The plan may explicitly permit commit/push/PR actions where the runner is
  known to allow them. An unknown runner uses the default; do not ask for an
  action the runner is known to deny. Implementer and supervisor work follows
  **Sync with main** (**Review and validate**): no amend, squash, rebase or
  reset of a commit once it is pushed; add commits instead. Review, explore
  and validate packets are read-only for the repository and allow no commit,
  push or PR attempts on any runner. Every implementer packet also states the fallback: if commit, push
  or PR creation is denied, **stop with the edits intact** (do not retry, work
  around the classifier or switch transport) and report the exact denied
  command, the worktree path, and `task check` results.
  Before any check runs, the implementer tracks every new file in the diff
  (`git add -N` at minimum; AGENTS.md: flake evaluation ignores untracked
  files) and proves it with `git ls-files --error-unmatch <path>`;
  `finish_child.py` refuses any untracked file left under `--allow`.
- A ban on `git stash` in factory worktrees: the stash is shared by every
  worktree of the repository, so a stash or pop in one moves edits into another.
- For evidence, logging or credential-handling work, the implementer packet
  asks for a short enumeration of the sinks and trust boundaries so the first
  review sees them. Reviewer packets follow
  [the review packet template](references/review-packet.md).
- Validator packets include a read-only transport preflight as the first host
  step. Give the exact `task ssh:preflight HOST=<host>` command or the helper's
  `--preflight` command with the same connection and input options as the
  deployment. On failure, stop and report `awaiting_manual` with the exact
  operator action from the preflight. For a dev host, the packet's
  **Expensive steps** field gives the validator
  `timeout <seconds> task --exit-code validate:<host> -- --observe <duration> --probe '<cmd>'...`
  ([host access](../_shared/host-access.md)) with its expected duration
  (observation included) and log path, granted while the supervisor holds
  `build` and `validation` (**Build claim**), adding `--switch` only when the
  packet's recorded host/action grant covers activating that host (AGENTS.md
  **Authorization**); without it the driver checks and probes but activates
  nothing. It runs that preflight first, then check, the switch when given,
  probes and observation with a log per stage, stops at the first failure,
  and prints an evidence record path to attach to the validation claim (it
  never writes factory state). `--exit-code` keeps its status (3 = switch
  outcome unknown) instead of Task's 201.
- Validator packets also carry, from `plan`: the intake security-key and
  master answer, and the commands this runner is known to need pre-approval
  for (see the Omnigent adapter's runner notes). They list the **permitted
  host reads**: unit status, the journal for units the packet names, and the
  running generation and closure, besides the driver's own stages and the
  packet's probes. Copying app state, databases or registries off the host,
  or into `/tmp` on either side, is not permitted; any other read needs the
  supervisor's approval first. If the runner denies the activation command
  (for example a classifier refusal), the validator stops without retrying,
  rewording or switching transport, and reports the exact denied command and
  any evidence path; the supervisor then follows **Decisions, manual work
  and failures**.
- Required output: a final message with the diff/check report (changed
  behavior, exact checks/results; for an implementer, `git status
  --porcelain=v1 --untracked-files=all` from its worktree and the
  `git ls-files --error-unmatch` proof for each new file, per the implementer
  git policy; Linux checks built: each affected
  `checks.x86_64-linux.<name>` → exit status and SHA, or `deferred: <reason>`,
  per **Ready to merge**, condition 4; validation still needed; pending
  questions), whose last lines are this block:

  ```text
  FACTORY-REPORT
  role: implement|review|validate|explore
  head: <sha or none>
  pr: <url or none>
  checks: <command> => exit <n>
  verdict: APPROVE|REQUEST_CHANGES|n/a
  still-running: none | <what, where its result appears>
  blockers: none | <text>
  END-FACTORY-REPORT
  ```

  Every field is required. `checks` takes one line per command run, each
  `<command> => exit <n>` with the command's real exit status (`<command> =>
  deferred: <reason>` for a deferred check; `checks: none` when none ran).
  `pr` is `none` until a PR exists. `head` is the commit SHA the work ends
  on, and `none` only when there is no such commit: an implementer handing off
  uncommitted edits, or a validate/explore child that changed nothing. A
  reviewer always reports the head SHA its packet names as the revision under
  review (**Review and validate**, step 1). `verdict` is `APPROVE` or
  `REQUEST_CHANGES` for a review and `n/a` for every other role. The child
  finishes within the dispatched turn, running each covered command to exit
  in the foreground (**Build claim**). `still-running` names anything the
  child launched that has not exited (a monitor, or a covered command left by
  an interrupted run) and where its result can be read; it reports a
  recovery case, never a way to hand off a covered command. A validator ends
  its turn only with the driver's final result, never mid-run; a failed
  probe, degraded observation or activation error retains the `validation`
  claim and stops live work as below.
- **Expensive steps:** each command covered by the **Build claim** that the
  child may run, as the exact command in its remote-builder form where one
  applies, wrapped in `timeout <seconds>`, with its expected duration and log
  path, for example
  `timeout 1800 nix build .#checks.x86_64-linux.<name> --no-link`, expected
  `<duration>`, log `<path>`. The field grants only while the supervisor
  holds `build` for this issue; a packet without it grants no covered
  command.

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

**Collecting the report.** Check each child turn's final message with
[`scripts/factory_report.py`](scripts/factory_report.py) (a message file, or
stdin): it prints the last FACTORY-REPORT block as JSON for `factory.py task
--data-file`, or exits non-zero naming a missing block, a block without its
END line, or an invalid field.

- Missing or unparsable block: continue the same child **once**, asking it to
  end its turn with its FACTORY-REPORT. If that turn still has none, follow
  the history procedure in [the Omnigent adapter](references/omnigent.md)
  (**Collect, interrupt and resume**).
- `still-running` other than `none`: the recovery case. Keep the worker
  claim, and `build` for a covered command (**Build claim**), until that work
  is confirmed stopped, and record what is running and where its result
  appears.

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

**Denied activation.** When the runner denies a validator's activation
command, move the task to `awaiting_manual`, keep the `validation` claim and
hand the user the literal command with the packet's values filled in, run
from the issue's worktree at the verified PR head:

```sh
cd <worktree> && task --exit-code validate:hpp-1 -- --switch --observe <duration> \
  --probe '<cmd>'
```

with one `--probe` per recorded probe. The supervisor holds `build` with
`validation` while the user runs it and releases `build` on the user's reply
(**Build claim**). The manual packet asks the user to
reply in this supervisor session with the exit status and the evidence
record path the driver prints last (`Resume the software
factory; validation evidence for #<n> is <path>, exit <status>`). Read that
record, record it in the task's `evidence`, and release or keep the
`validation` claim by the coordination contract's `validation` release rule:
the user's reply with exit 0 and a record whose checks and observation passed
is the user confirmation that rule asks for; any other result keeps the claim.
The supervisor does not run the activation itself instead (**Review and
validate**, step 4).

**Supervisor publication and denied child git/gh actions.** Both the default
uncommitted-edits handoff and a denied child action use supervisor publication.
A denial is a handoff, not a failure or a correction cycle. Continue the same
child if work remains (see the Omnigent adapter); otherwise the supervisor
publishes with its own authority, no wider than the child's task. Run
[`scripts/finish_child.py`](scripts/finish_child.py) with the packet's
worktree, branch, base SHA and permitted paths (`--allow`, repeatable; `*`
stays within one path segment, `dir/` covers a subtree), plus
`--message-file`, `--title` and `--body-file`. It reconciles before acting
and performs only the outstanding steps (commit, fast-forward push, PR on
github.com as the verified `ianepreston` `gh` account), so a rerun is safe.
Before any of them it refuses a path outside `--allow` in any commit since
base or the index/worktree, an unmerged index, an in-progress
merge/rebase/cherry-pick, a merge commit other than a merge of freshly
fetched `origin/main` into the branch, a protected or default branch,
anything but one push URL equal to the fetch URL on github.com/`--repo`, a
diverged remote, a closed or mismatched existing PR, or a first publication
(no remote branch yet) that does not contain `origin/main`'s tip, for which it
prints the `git rebase` command to run before rerunning. It prints the head
SHA, `origin/main`'s SHA, the branch's own commits since base (SHA and
subject; commits already on `origin/main` are excluded), the PR URL and which
steps it did or skipped (record those in `pr.note`), after verifying a clean
tree and that the remote branch and PR heads equal the local head. Use the
script, not a hand-run sequence. This adds no authority: it never merges a
PR, force-pushes or pushes a protected branch. If it refuses or its action is
denied, stop and report it.

**Lease-push digest.** A published head that must be replaced (a branch
rewritten despite **Sync with main**, with no `lease_push_grant` covering it)
moves its task to `awaiting_manual`. Collect every such task into one
checklist per status or handoff rather than one request each:

| Issue | PR | Worktree | Branch | Command | Expected `headRefOid` |
| --- | --- | --- | --- | --- | --- |
| #`<issue>` | #`<pr>` | `<worktree>` | `<branch>` | `git -C <worktree> push --force-with-lease=<branch>:<published-sha> origin HEAD:refs/heads/<branch>` | `<local head SHA>` |

`<published-sha>` is the PR head the factory last verified; the lease fails if
the remote moved since. Start no new live validation in the batch until every
row's `gh pr view <pr> --json headRefOid` equals its expected SHA; then resume
those tasks, whose evidence reopens like any other edit (**Ready to merge**).

**Reviewer model failure.** A reviewer dispatch that fails with a budget
(`403 BUDGET_EXCEEDED`) or permission error on its model is a task failure:
not a correction cycle, not a review verdict, and not a boot failure, so the
harness stays on the roster. Record that model as unavailable for the run
(in `plan` metadata) even if `sys_advise_models` still recommends it, and
redispatch the same review packet on the last model known to work. Never
treat the failed dispatch as "no findings". If no model works, record review
as pending for the human. An authentication failure is not this case; it is
**Sign-in or connectivity loss**.

**Sign-in or connectivity loss.** A harness that loses its sign-in or its
route to the model gateway fails every model behind it. Signals: a harness
authentication failure, a 401 or 403 whose message concerns authentication
rather than budget or a model permission, or a refused or timed-out gateway
connection on two consecutive dispatches to that harness (the Omnigent
adapter lists how these appear). Move each affected task to `awaiting_manual`
with its previous phase, keep every claim, and dispatch nothing more to that
harness; continue only work on unaffected harnesses, within the caps. End the
turn with a status naming the exact remedy (for example "re-authenticate the
`claude_code` harness in Omnigent", "reconnect the VPN") and the resume
instruction (`Resume the software factory; <harness> is signed in again`).
This is not a model failure (record no model unavailable and do not
redispatch on another model of that harness), not a correction cycle, not a
review verdict and not a boot failure: the harness stays on the roster. After
the user reports the remedy done, re-check the harness with one bounded
dispatch or readiness check before resuming; a failed check keeps the tasks
waiting. A child that was mid-turn is reconciled by the adapter's collect and
resume procedure, its claim kept until it is confirmed stopped.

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

**Sync with main.** Before the final review, final checks and any live run,
the branch must contain freshly fetched `origin/main`, without rewriting
anything already pushed:

- **Not yet published:** rebase onto `origin/main` (`finish_child.py` refuses
  a first push that does not contain it and prints the command). Fix commit
  messages and trailers now too.
- **Published:** run `git fetch origin main && git merge --no-edit
  origin/main` in the worktree and publish with `finish_child.py`, a
  fast-forward push; it path-checks a conflict resolution like any commit.
  Never amend, squash, rebase or reset a pushed commit. The human's squash
  merge sets the final commit message, so wording or trailer fixes go in the
  handoff instead.
- **With a grant:** only when `plan` records the user's `lease_push_grant`
  ([coordination contract](references/coordination.md)) may the supervisor
  rebase a published branch within its scope, and only a non-default task
  branch it created for this batch. It runs the **Lease-push digest** command
  itself and verifies the PR head as below.

Any other replaced head goes to the **Lease-push digest**. The published PR
head must equal the local head (`gh pr view --json headRefOid`) before final
review or live validation, and is verified again afterwards.

1. Inspect the implementer's result and exact PR head. Independently review a
   fixed base/head diff against the acceptance packet, ideally with a different
   model vendor. Give the reviewer the diff, relevant source and acceptance
   criteria, not the implementer's conclusions, and name the head SHA it
   reviews and reports. From cycle 2, dispatch a delta review per
   [the review packet](references/review-packet.md). A base SHA plus a saved
   diff is not a revision: to review uncommitted edits, first snapshot the
   worktree as a commit that moves no ref, index entry or file, and give the
   reviewer that SHA and the `git diff <base> <snapshot>` it describes. The
   subshell below builds the commit from a temporary index in a private
   directory, removes that directory either way, prints only the snapshot SHA,
   and exits non-zero if any git stage fails. Dispatch the review only after
   it exits 0 and prints a SHA:

   ```sh
   (d=$(mktemp -d) || exit
     export GIT_INDEX_FILE="$d/index"
     git -C <worktree> read-tree HEAD && git -C <worktree> add -A &&
       t=$(git -C <worktree> write-tree) &&
       git -C <worktree> commit-tree -p HEAD -m 'review snapshot' "$t"
     s=$?; rm -rf "$d"; exit "$s")
   ```

   A later edit is a new snapshot, and its review is a new revision. Review
   is read-only. If no independent reviewer can run, record review as pending
   for the human.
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
3. Before live validation, give a current host preflight report (**Fresh
   batch**, step 6; not an earlier one), claim `validation` and `build` (the
   driver builds the closure; **Build claim**) and record its issue, target,
   source SHA, effective input overrides, expected closure, pre-change
   generation, user authority and behavioral probes. Check for other sessions,
   CI resource contention and auto-upgrade activity; the local claim cannot
   exclude those. A conflicting/uncertain host state blocks activation.
4. Use `hpp-1` for dev activation. A user grant covering deployments and
   non-destructive validation on `hpp-1` for the selected batch satisfies the
   host/action/step requirement: reuse it across that batch's validation steps
   without asking for every switch or child handoff. Record its scope in the
   plan and validator packet. Ask only if the grant is absent or the proposed
   action exceeds it. Never activate production hosts (`amos1` or another host
   classified as prod), or substitute a workstation; production rollout is a
   separate operator-directed workflow. Read-only production inspection and
   host builds remain available under root guidance and the **Build claim**.
   Delegate activation only to the named validator, and prefer withholding
   deployment credentials from implementers. The batch grant covers that
   validator, not the supervisor's own shell: the supervisor activates a host
   only when the user explicitly authorizes it to run that step itself, and
   that authorization covers only the named step. Worktrees and approval-bypass
   harnesses do not enforce isolation. Destructive tests and disk-layout
   changes need separate authorization; disko changes require the documented
   operator reinstall workflow, never an in-place deploy.
5. Run the validator packet's transport preflight before any live build or
   activation. The validator runs the driver as its **Expensive steps**
   command. Use supported repository deployment tooling and enforce root's
   hostname, closure-name and per-host SSH rules in the activation command
   chain. Verify the running closure/generation afterward and exercise the acceptance
   probes. Hold the claim through the required observation period. Unexpected
   host changes invalidate evidence; reconcile before continuing.
6. A failed or degraded live validation stops the run, with the same
   reservation handling as an activation error: report and leave recovery to
   the user. Roll back only with their go-ahead for that host and action,
   through the same-command hostname and closure assertions. Do not edit a
   worktree a validator runs from. A switch that exits non-zero on a host
   that then verifies healthy on the expected closure (permitted reads only)
   is still a failed activation: record the task `blocked` with both facts,
   the switch's exit status and the verified closure, generation and unit
   state, and do not retry it.
7. Record source SHA, effective inputs, commands, outcomes, deployed closure
   and generation, plus manual results; `task validate:<host>`'s evidence
   record carries all but the manual results. No secret contents belong in state or
   public evidence. An edit (a merge of `origin/main` included) or rebase
   invalidates affected review/check/live evidence; rerun the affected stages
   against the final PR head.

## Handoff and stop

Open/update the PR with behavior, design decisions, validation and remaining
limits. Verify the remote head equals the local HEAD after publication.

**Ready to merge.** This is the one definition of `ready_to_merge`. Mark a task
`ready_to_merge` only when the accepted criteria have evidence and every
condition below holds at the final PR head, each recorded in the task's
`evidence` against that head SHA (field names in
[the coordination contract](references/coordination.md)):

1. **Review:** review is complete for the final head (**Review and validate**,
   step 1). Review recorded as pending for the human, or disagreements left
   open at the correction-cycle cap (**Decisions, manual work and failures**),
   do not count.
2. **CI:** CI is green at the head, or a run for the head is still in
   progress and its URL is recorded (the *CI pending* qualifier). A failed or
   cancelled run, or none for the head, does not count.
3. **Generated files:** each generator whose inputs the diff touches has run
   (for `docs/reference/options.md`, `task docs:options`), and
   `git status --porcelain` in the worktree prints nothing afterwards.
4. **Linux checks:** every `checks.x86_64-linux.<name>` the diff affects has
   an exit-0 build at the head, or a green CI run at the head covers it. A
   check is affected when the diff adds or changes its definition (the file
   under `modules/flake/` that declares `checks.<name>`, usually
   `checks-*.nix`) or a path that definition reads (a
   `src`, a copied `${../../…}` path, a `builtins.readFile`'d source, or a
   file it imports), or an input it depends on (a `flake.lock` change to that
   input or to nixpkgs). List
   the names with
   `bash scripts/flake-checks.sh build-checks --system x86_64-linux --list`.
   A check that also builds on `aarch64-darwin` in `task check` is still
   affected: the Linux build runs its Linux-only code paths. `pre-commit`
   reads the whole tree, so a change to an ordinary file doesn't make it
   affected (`task check` builds its `aarch64-darwin` copy over the same
   tree). It is affected when the diff changes what the hooks are: their
   definitions (`modules/flake/git-hooks.nix`), a local hook implementation
   it runs (such as `scripts/skill-adapters.py`, `scripts/doc-links.py`,
   `scripts/ci-eval-hosts.py`), hook configuration such as `ruff.toml`, or
   the `git-hooks` or nixpkgs pins in `flake.lock`. Under the `build` claim
   (**Build claim**), run one of:
   - `nix build .#checks.x86_64-linux.<name> --no-link` for each affected
     check, or
   - `task check:linux` (every check), when the affected set is unclear, for
     example a check that evaluates host configurations or the module tree.

   On a Mac both offload to the x86_64-linux machine
   `nix config show builders` declares; with none declared, the build is
   deferred (platform policy in
   [testing-and-bootstrap](../../docs/agents/testing-and-bootstrap.md)).
   Record each result in `linux_checks`. A deferred or failed entry blocks
   this condition and is reported as pending work; the CI pending qualifier
   does not satisfy it. A diff that affects no x86_64-linux check records
   `linux_checks: none affected`.
5. **Live:** when the batch has an `hpp-1` grant and the diff changes what
   `hpp-1` deploys, a `task validate:hpp-1` evidence record for the head whose
   checks and observation passed (**Review and validate**, steps 3-7). A
   denied activation stays `awaiting_manual` until the user's reply supplies
   that record (**Denied activation**); a failed or degraded run is `blocked`.
   When the diff changes what some host deploys but the batch cannot validate
   it (no `hpp-1` grant, or only hosts outside the grant are affected), the
   task carries the *live unvalidated* qualifier with that reason. With the
   grant, an unavailable security key or SSH master leaves the PR with pending
   work until the record exists. A diff that
   changes no host's deployment (docs, skills, Mac-only tooling) meets this
   condition without validation.

The qualifiers are not separate statuses: the status stays `ready_to_merge`
and `pr.readiness` records `ready`, or each qualifier that applies
(`CI pending: <run URL>`, `live unvalidated: <reason>`). Surface every
qualifier at handoff. Anything short of these conditions is a PR with pending
work, not a ready PR: keep the task's working, waiting or `blocked` status
and report what is outstanding. An edit or rebase after the evidence was
recorded reopens every condition it affects (**Review and validate**, step 7).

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

Report each PR with: head SHA; contains current `origin/main` (yes/no, and
whether by rebase before publication or a later merge);
readiness (`ready_to_merge` with `pr.readiness`, or PR with pending work and
the unmet **Ready to merge** conditions); CI status with the run URL for the
head; the generated-files check (generators run, `git status --porcelain`
clean or not); the `linux_checks` record (built, covered by CI, none
affected, or deferred and pending); review verdicts
(reviewer, model, revision); what was and was not validated, locally and live;
and follow-ups. Include the friction and
enabling-work recommendation from **Triage**.

Finish with issue → PR/status, evidence and omissions, outstanding questions,
retained worktrees/reservations, and how to resume this supervisor. When the
batch is handed off, stop; do not merge, close issues, expand the queue or
schedule another run without the user's instruction.

## First invocation

In a fresh Omnigent Polly session with this repository as its workspace:

> Read `skills/software-factory/SKILL.md` and use it to implement issues #A
> and #B serially. Stop at reviewed PRs; I will merge. Ask about unresolved
> tradeoffs or manual steps. I authorize deployments and non-destructive
> validation on `hpp-1` for this batch. Do not activate production hosts or
> workstations, change secrets, or run destructive tests.

Codex can use `$software-factory` with the same request. For queue discovery:

> Use the software-factory skill to inspect the open backlog and recommend
> three pilot issues, with dependencies and validation needs. Do not implement
> until I choose the batch.

To resume: `Resume the software factory from its recorded state; my answer
for issue #A is …`. To overlap later: explicitly request two active issues,
one implementing while the other validates, within the child cap.
