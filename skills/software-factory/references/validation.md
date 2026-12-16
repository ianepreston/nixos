# Live validation

The [software-factory hub](../SKILL.md#review-and-validate) points here for
validator packets, the live validation steps and a denied activation.

## Validator packets

These are fields of the [dispatch packet](packets.md#packet-fields).

- Validator packets include a read-only transport preflight as the first host
  step. Give the exact `task ssh:preflight HOST=<host>` command or the helper's
  `--preflight` command with the same connection and input options as the
  deployment. On failure, stop and report `awaiting_manual` with the exact
  operator action from the preflight. For a dev host, the packet's
  **Expensive steps** field gives the validator
  `timeout <seconds> task --exit-code validate:<host> -- --observe <duration> --probe '<cmd>'...`
  ([host access](../../_shared/host-access.md)) with its expected duration
  (observation included) and log path, granted while the supervisor holds
  `build` and `validation` ([Build claim](build-claim.md)), adding `--switch`
  only when the packet's recorded host/action grant covers activating that host
  (AGENTS.md **Authorization**); without it the driver checks and probes but
  activates nothing. It runs that preflight first, then check, the switch when
  given, probes and observation with a log per stage, stops at the first
  failure, and prints an evidence record path to attach to the validation claim
  (it never writes factory state). `--exit-code` keeps its status (3 = switch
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

## Live validation steps

These continue the hub's **Review and validate** steps 1-2.

3. Before live validation, give a current host preflight report ([Fresh batch
   steps](intake.md#fresh-batch-steps), step 6; not an earlier one), claim
   `validation` and `build` (the driver builds the closure; [Build
   claim](build-claim.md)) and record its issue, target, source SHA, effective
   input overrides, expected closure, pre-change generation, user authority and
   behavioral probes. Check for other sessions, CI resource contention and
   auto-upgrade activity; the local claim cannot exclude those. A
   conflicting/uncertain host state blocks activation.
4. Use `hpp-1` for dev activation. A user grant covering deployments and
   non-destructive validation on `hpp-1` for the selected batch satisfies the
   host/action/step requirement: reuse it across that batch's validation steps
   without asking for every switch or child handoff. Record its scope in the
   plan and validator packet. Ask only if the grant is absent or the proposed
   action exceeds it. Never activate production hosts (`amos1` or another host
   classified as prod), or substitute a workstation; production rollout is a
   separate operator-directed workflow. Read-only production inspection and
   host builds remain available under root guidance and the [Build
   claim](build-claim.md). Delegate activation only to the named validator, and
   prefer withholding deployment credentials from implementers. The batch grant
   covers that validator, not the supervisor's own shell: the supervisor
   activates a host only when the user explicitly authorizes it to run that
   step itself, and that authorization covers only the named step. Worktrees
   and approval-bypass harnesses do not enforce isolation. Destructive tests
   and disk-layout changes need separate authorization; disko changes require
   the documented operator reinstall workflow, never an in-place deploy.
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

## Denied activation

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
([Build claim](build-claim.md)). The manual packet asks the user to
reply in this supervisor session with the exit status and the evidence
record path the driver prints last (`Resume the software
factory; validation evidence for #<n> is <path>, exit <status>`). Read that
record, record it in the task's `evidence`, and release or keep the
`validation` claim by the coordination contract's `validation` release rule:
the user's reply with exit 0 and a record whose checks and observation passed
is the user confirmation that rule asks for; any other result keeps the claim.
The supervisor does not run the activation itself instead ([Live validation
steps](#live-validation-steps), step 4).
