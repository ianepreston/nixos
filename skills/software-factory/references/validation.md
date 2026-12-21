# Live validation

The [software-factory hub](../SKILL.md#review-and-validate) points here for
validator packets, the factory's live validation steps and a denied
activation. The validator follows
[validate-change](../../validate-change/SKILL.md) for the procedure: the
preflight, the `task validate:<host>` driver with its stages and exit codes,
permitted host reads, failure handling and evidence. This file adds the
claims, grants and handoffs around it.

## Validator packets

These are fields of the [dispatch packet](packets.md#packet-fields).

- Validator packets include a read-only transport preflight as the first host
  step: the exact `task ssh:preflight HOST=<host>` command or the helper's
  `--preflight` command with the same connection and input options as the
  deployment. On failure, the validator stops and reports `awaiting_manual`
  with the exact operator action from the preflight. For a dev host, the
  packet's **Expensive steps** field gives the validator the
  [validate-change driver command](../../validate-change/SKILL.md#run) with
  its expected duration (observation included) and log path, granted while
  the supervisor holds `build` and `validation` ([Build
  claim](build-claim.md)), adding `--switch` only when the packet's recorded
  host/action grant covers activating that host (AGENTS.md
  **Authorization**). The driver's evidence record path is attached to the
  validation claim; the driver never writes factory state.
- Validator packets also carry, from `plan`: the intake security-key and
  master answer, and the commands this runner is known to need pre-approval
  for (see the Omnigent adapter's runner notes). They list the
  [permitted host reads](../../validate-change/SKILL.md#run). If the runner
  denies the activation command, the validator stops as
  [validate-change](../../validate-change/SKILL.md#denied-activation)
  describes and reports to the supervisor, which then follows **Decisions,
  manual work and failures** and [Denied activation](#denied-activation).

## Live validation steps

These continue the hub's **Review and validate** steps 1-2. Each runs the
matching part of [validate-change](../../validate-change/SKILL.md) with the
factory's claims around it.

3. Before live validation, give a current host preflight report ([Fresh batch
   steps](intake.md#fresh-batch-steps), step 6; not an earlier one), claim
   `validation` and `build` (the driver builds the closure; [Build
   claim](build-claim.md)) and record validate-change's pre-activation record
   ([Preflight](../../validate-change/SKILL.md#preflight)) on the claim. The
   local claim cannot exclude other sessions, CI or auto-upgrade activity, so
   validate-change's host-state check still applies.
4. A user grant covering deployments and non-destructive validation on
   `hpp-1` for the selected batch satisfies the host/action/step requirement
   of validate-change's [Authority](../../validate-change/SKILL.md#authority):
   reuse it across that batch's validation steps without asking for every
   switch or child handoff. Record its scope in the plan and validator
   packet. Ask only if the grant is absent or the proposed action exceeds it.
   Read-only production inspection and host builds remain under the [Build
   claim](build-claim.md). Delegate activation only to the named validator,
   and prefer withholding deployment credentials from implementers. The batch
   grant covers that validator, not the supervisor's own shell: the
   supervisor activates a host only when the user explicitly authorizes it to
   run that step itself, and that authorization covers only the named step.
   Worktrees and approval-bypass harnesses do not enforce isolation.
5. The validator runs the driver as its **Expensive steps** command
   ([Run](../../validate-change/SKILL.md#run)). Hold the claim through the
   required observation period.
6. A failed or degraded live validation stops the run
   ([Failure](../../validate-change/SKILL.md#failure)), with the same
   reservation handling as an activation error. A switch that exits non-zero
   on a host that then verifies healthy on the expected closure is recorded
   `blocked` with both facts.
7. Record validate-change's [Evidence](../../validate-change/SKILL.md#evidence)
   in the task's `evidence`.

## Denied activation

**Denied activation.** When the runner denies a validator's activation
command, move the task to `awaiting_manual`, keep the `validation` claim and
hand the user validate-change's
[denied-activation command](../../validate-change/SKILL.md#denied-activation)
with the packet's values filled in, run from the issue's worktree at the
verified PR head. The supervisor holds `build` with `validation` while the
user runs it and releases `build` on the user's reply ([Build
claim](build-claim.md)). The manual packet asks the user to reply in this
supervisor session with the exit status and the evidence record path the
driver prints last (`Resume the software factory; validation evidence for
#<n> is <path>, exit <status>`). Read that record, record it in the task's
`evidence`, and release or keep the `validation` claim by the coordination
contract's `validation` release rule: the user's reply with exit 0 and a
record whose checks and observation passed is the user confirmation that rule
asks for; any other result keeps the claim. The supervisor does not run the
activation itself instead ([Live validation steps](#live-validation-steps),
step 4).
