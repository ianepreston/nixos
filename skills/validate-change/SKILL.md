---
name: validate-change
description: Validate a change in ianepreston/nixos on the dev host — decide which checks a diff needs (local, affected x86_64-linux flake checks, live), preflight host access, run task validate:<host> (check, probes and, where authorized, a switch), exercise the change and record evidence. Use when asked to validate, test-deploy or exercise a branch or PR on hpp-1 ("validate this branch on hpp-1", "deploy PR 1490 to dev and check it"), or when another workflow (resolve-issue, a factory validator) calls for its live validation; never for production rollout or activating amos1 or a workstation.
---

# Validate a change

Read [host-access](../_shared/host-access.md) first: fleet roles, bounded SSH
probes, the operator handoff for keys and masters, and Git transport
fallbacks. Validation needs these rules from `AGENTS.md`: **Authorization**,
**Remote activation** and **Never `task deploy` disko-affecting changes**.
This skill neither restates nor loosens them.

## Authority

- When `resolve-issue` or `add-app` calls this skill, the invocation already
  authorizes activating `hpp-1` for that change and running non-destructive
  checks there (the `AGENTS.md` `hpp-1` exception); do not ask again per
  switch.
- A user who invokes this skill directly and names a host and action grants
  that action on that host, within **Authorization**.
- A dispatched agent activates a host only if its packet grants it.

Any other host, or a destructive or otherwise protected step, needs an
explicit user grant naming that host and action, or a packet granting it. If
one already covers the exact step, proceed under it. Otherwise ask now; a
missing reply leaves that step and the checks that depend on it deferred.
Continue independent work meanwhile.

Use `hpp-1` for dev activation. Never activate production hosts (`amos1` or
another host classified as prod), or substitute a workstation; production
rollout is a separate operator-directed workflow. Read-only production
inspection and host builds remain available. Destructive tests and
disk-layout changes need separate authorization; disko changes require the
documented operator reinstall workflow, never an in-place deploy.

## What the change needs

Server-app, module, and blueprint changes normally need live validation on
`hpp-1` (dev). Workstation-only changes (`modules/programs/*` and
`luna`/`terra` config) validate by build.

### Affected Linux checks

On a Mac, `task check` reports `x86_64-linux` checks `DEFERRED`, and a
deferred check is not a pass: build every check the diff affects.

A `checks.x86_64-linux.<name>` is affected when the diff adds or changes its
definition (the file under `modules/flake/` that declares `checks.<name>`,
usually `checks-*.nix`) or a path that definition reads (a `src`, a copied
`${../../…}` path, a `builtins.readFile`'d source, or a file it imports), or
an input it depends on (a `flake.lock` change to that input or to nixpkgs).
List the names with
`bash scripts/flake-checks.sh build-checks --system x86_64-linux --list`.
A check that also builds on `aarch64-darwin` in `task check` is still
affected: the Linux build runs its Linux-only code paths. `pre-commit` reads
the whole tree, so a change to an ordinary file doesn't make it affected
(`task check` builds its `aarch64-darwin` copy over the same tree). It is
affected when the diff changes what the hooks are: their definitions
(`modules/flake/git-hooks.nix`), a local hook implementation it runs (such as
`scripts/skill-adapters.py`, `scripts/doc-links.py`,
`scripts/ci-eval-hosts.py`), hook configuration such as `ruff.toml`, or the
`git-hooks` or nixpkgs pins in `flake.lock`. Run one of:

- `nix build .#checks.x86_64-linux.<name> --no-link` for each affected
  check, or
- `task check:linux` (every check), when the affected set is unclear, for
  example a check that evaluates host configurations or the module tree.

On a Mac both offload to the x86_64-linux machine `nix config show builders`
declares; with none declared, the build is deferred (platform policy in
[testing-and-bootstrap](../../docs/agents/testing-and-bootstrap.md)).

## Preflight

For each required live stage, use the relevant bounded SSH or transport
preflight from host-access before any live build or activation. This can
surface missing access before a dependent build. Run
`task ssh:preflight HOST=<host>`, or the helper's `--preflight` command with
the same connection and input options as the deployment. On failure, stop the
live stages and report the unmet prerequisite with the exact operator action
from the preflight, and defer the dependent stages. Continue inspection,
implementation, and local checks that the runner can support. Ask for
operator action only for work that depends on it.

Before activating, record the target, source SHA, effective input overrides,
expected closure, pre-change generation, the authority you act under and the
behavioral probes. Check for other sessions, CI resource contention and
auto-upgrade activity on the host. A conflicting or uncertain host state
blocks activation.

## Run

The driver runs the whole live sequence for a dev host:

```sh
timeout <seconds> task --exit-code validate:<host> -- --observe <duration> --probe '<cmd>'
```

with one `--probe` per behavioral probe. Add `--switch` only when your
authority covers activating that host; without it the driver checks and
probes but activates nothing. It runs the transport preflight first, then
check, the switch when given, probes and observation, with a log per stage,
stops at the first failure, and prints an evidence record path last.
`--exit-code` keeps the driver's status (1 failed, 2 refused, 3 switch
outcome unknown) instead of Task's 201. The driver refuses any host that is
not a dev validation target ([taskfiles/validate.yaml](../../taskfiles/validate.yaml)).

`task deploy:hpp-1` and `scripts/activate-nixos.sh` also activate under the
same authority; the helper asserts the target hostname and closure identity in
the activation chain. See host-access for `--dry-run`, `--action check` and
per-host SSH options. Whatever the tool, use supported repository deployment
tooling and enforce `AGENTS.md`'s hostname, closure-name and per-host SSH
rules in the activation command chain. Don't pipe the activation.

After a successful activation, verify the running closure and generation,
then exercise the change on the target: the unit status, journal, endpoint,
or metric the acceptance criteria require. Record each check's command and
outcome. Unexpected host changes invalidate evidence; reconcile before
continuing.

During a validation run the permitted host reads are unit status, the journal
for the units the change names, and the running generation and closure,
besides the driver's own stages and the probes. In a solo run (an agent
running this skill directly, with no supervisor), the agent may make other
read-only host reads during the run, and must record each one (command and
outcome) with the evidence. Copying app state, databases or registries off
the host, or into `/tmp` on either side, is not permitted. A dispatched
validator needs its supervisor's approval before any other read.

## Failure

If an activation errors or the target stops answering, stop and report
without retrying. A failed or degraded live validation stops the run: report
and leave recovery to the user. Roll back only with their go-ahead for that
host and action, through the same-command hostname and closure assertions. Do
not edit a worktree a validation runs from. A switch that exits non-zero on a
host that then verifies healthy on the expected closure (permitted reads
only) is still a failed activation: report both facts, the switch's exit
status and the verified closure, generation and unit state, and do not retry
it.

### Denied activation

If the runner denies the activation command (for example a classifier
refusal), stop without retrying, rewording or switching transport, and report
the exact denied command and any evidence path. The user then runs the
activation, from the change's worktree at the verified head, with the
recorded values filled in:

```sh
cd <worktree> && task --exit-code validate:hpp-1 -- --switch --observe <duration> \
  --probe '<cmd>'
```

with one `--probe` per recorded probe, and replies with the exit status and
the evidence record path the driver prints last. A dispatched validator
reports the denial to its supervisor, which hands the command on.

## Evidence

Record source SHA, effective inputs, commands, outcomes, deployed closure and
generation, plus manual results; `task validate:<host>`'s evidence record
carries all but the manual results. No secret contents belong in state or
public evidence. Only checks that ran successfully count as passes. For each
deferred check, record the prerequisite and what the user still needs to
run, including the expected evidence. An edit (a merge of `origin/main`
included) or rebase invalidates affected review/check/live evidence; rerun
the affected stages against the final PR head.
