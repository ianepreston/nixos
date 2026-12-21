# Ready to merge

The [software-factory hub](../SKILL.md#handoff-and-stop) points here.

**Ready to merge.** This is the one definition of `ready_to_merge`. Mark a task
`ready_to_merge` only when the accepted criteria have evidence and every
condition below holds at the final PR head, each recorded in the task's
`evidence` against that head SHA (field names in
[the coordination contract](coordination.md)):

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
   an exit-0 build at the head, or a green CI run at the head covers it.
   Which checks are affected, and the commands that build them, are defined in
   [validate-change](../../validate-change/SKILL.md#affected-linux-checks);
   run them under the `build` claim ([Build claim](build-claim.md)).
   Record each result in `linux_checks`. A deferred or failed entry blocks
   this condition and is reported as pending work; the CI pending qualifier
   does not satisfy it. A diff that affects no x86_64-linux check records
   `linux_checks: none affected`.
5. **Live:** when the batch has an `hpp-1` grant and the diff changes what
   `hpp-1` deploys, a `task validate:hpp-1` evidence record for the head whose
   checks and observation passed ([Live validation
   steps](validation.md#live-validation-steps), steps 3-7). A denied activation
   stays `awaiting_manual` until the user's reply supplies that record ([Denied
   activation](validation.md#denied-activation)); a failed or degraded run is
   `blocked`. When the diff changes what some host deploys but the batch cannot
   validate it (no `hpp-1` grant, or only hosts outside the grant are
   affected), the task carries the *live unvalidated* qualifier with that
   reason. With the grant, an unavailable security key or SSH master leaves the
   PR with pending work until the record exists. A diff that changes no host's
   deployment (docs, skills, Mac-only tooling) meets this condition without
   validation.

The qualifiers are not separate statuses: the status stays `ready_to_merge`
and `pr.readiness` records `ready`, or each qualifier that applies
(`CI pending: <run URL>`, `live unvalidated: <reason>`). Surface every
qualifier at handoff. Anything short of these conditions is a PR with pending
work, not a ready PR: keep the task's working, waiting or `blocked` status
and report what is outstanding. An edit or rebase after the evidence was
recorded reopens every condition it affects ([Live validation
steps](validation.md#live-validation-steps), step 7).

## PR report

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
