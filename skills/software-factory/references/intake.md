# Intake and resume

The [software-factory hub](../SKILL.md) points here for its **Fresh batch**
steps and its **Start or resume** reconciliation step.

## Fresh batch steps

1. Run `python3 skills/software-factory/scripts/factory.py show` first, then
   `reconcile` (a dry run) to see which recorded tasks' PRs have merged or
   closed, the claim it would release and the `unresolved` claims it keeps.
   Every check below is read-only, so evaluate them all before step 2. A
   leftover claim is **provably dead** when all of these hold:
   1. the previous supervisor has stopped: the takeover check in [Resume
      reconciliation](#resume-reconciliation) passes;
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
      [the coordination contract](coordination.md).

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
2. To take over a previous supervisor, follow the takeover check in [Resume
   reconciliation](#resume-reconciliation), deriving the owner and runtime
   status rather than asking. Takeover preserves every claim; after it, release
   only the claims step 1 proved dead.
3. Gather context yourself: `origin/main`, open PRs with head SHAs, the
   `reconcile` report (PR state, head changes, worktrees), tasks waiting on a
   lease push (a local head that rewrote its published PR head; list them in
   the [Lease-push digest](publishing.md#lease-push-digest)), open issues
   **with comments**, local worktrees and stale branches. Report stale branches
   and worktrees; never delete them unasked.
4. Intake, once, for only what was not supplied: batch size (default 3
   issues), child cap (default 2) and whether the user grants deployments and
   non-destructive validation on `hpp-1` for this batch. Without that grant
   plan no activation; never infer it. When the grant is given, also ask
   whether the operator's security key is present and an SSH master to the
   host can be opened for this session ([host access](../../_shared/host-access.md)
   needs one for a deploy). Record the answer in `plan`; if it is no,
   uncertain or missing, plan no live stage for the batch. Docs-only work
   needs no host. Apply the child cap (and issue cap) with `init`/`limits` so
   overlap never exceeds it.
5. Select the batch by **Triage**. If it has at least two items, run the
   [Parallel pairing](#parallel-pairing) check over the first two. If it
   passes and the child cap is at least 2, propose "2 active issues: #A
   (primary) + #B (disjoint because ...)" as the default plan. The user can
   decline overlap. Propose the batch; begin unless the user asked to approve
   it first. Apply an accepted pair with `limits --max-active 2` once the user
   confirms or does not object to the batch proposal.
6. Before the first long build or live run of the batch (and again on resume),
   give the **host preflight report**, problems first, before starting that
   work: the result of `task ssh:preflight HOST=<host>`, the host's next
   `nixos-upgrade` timer fire, its running state and failed units, and the
   recorded security-key and master answer from intake, so a baseline fault,
   imminent auto-upgrade or missing key is known before it spoils a run.
   The `validate:<host>` driver repeats the transport probe itself but goes
   on to check and any authorized switch, so it does not replace this report.
   Each live validation gets a current report ([Live validation
   steps](validation.md#live-validation-steps), step 3). A batch with no live
   stage skips the host items.
7. Before the first dispatch to each harness/model the batch uses, run the
   [model smoke test](omnigent.md#model-smoke-test) and record it in
   `plan.model_smoke`.

## Parallel pairing

**Parallel pairing.** The user's caps win; this factor selects among eligible
items and never raises them. Check pairs at intake and when the primary
item will enter a long wait (review loop, validation slot, human merge).
Within the caps, prefer a
lower-priority item whose scope is disjoint and which has no ordering
dependency. Record each candidate's scope (paths, contracts, hosts, secrets
input, validation and build slots) in `plan` metadata and compare it for:
path-prefix overlap, a shared module or option surface, the same app, the same
host or secrets input, and the single validation/build slots. Any overlap, or
a dependency either way, keeps the pair serial; record the pairing and its
reason, or the refusal, in `plan`.

## Resume reconciliation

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
   preflight report ([Fresh batch steps](#fresh-batch-steps), step 6) before
   any live stage you resume. A missing or uncertain child remains counted
   until its termination is confirmed. An interrupted validation claim follows
   the coordination contract's `validation` release rule and is never cleared
   by age. Settle merged or closed PRs with `reconcile`: its dry run lists, per
   task, the PR found, the proposed status (`merged`, or `obsolete` for closed
   unmerged), a final head that differs from the recorded one, the children
   it would mark `stopped-unverified`, the claim it would release and the
   unresolved claims it keeps. The PR state decides, not head equality; a
   rebased or squash-merged head is reported, not refused. `reconcile --apply`
   records the status and PR facts and marks those children, but releases
   only an issue claim with no worker/build/validation claim beside it: a
   merged PR proves neither that a child stopped, that a build finished, nor
   that the validation host is safe. Release each reported unresolved worker
   or build claim with `release` once its child's termination or its build's
   end is established by the evidence in [Fresh batch steps](#fresh-batch-steps), step 1, conditions
   2 and 3, and a leftover `validation` claim only by the coordination
   contract's `validation` release rule; then release the issue claim. Ask when that evidence cannot be resolved.
   A task whose PR is open, or with no PR or an ambiguous one, is left as it is.
