# Dispatch packets

The [software-factory hub](../SKILL.md#triage-and-dispatch) points here for
the packet each child receives and for collecting its report.

## Packet fields

The packet contains:

- Issue URL, current scope/exclusions, accepted decisions and dependencies.
- Repository/worktree/branch, base SHA, permitted files or contracts.
- Concrete acceptance criteria, required checks and behavioral validation.
- The **acceptance bar**, fixed at dispatch and quoted unchanged to every
  review cycle: the acceptance criteria plus correctness, security or
  data-loss defects reachable in normal use. Nothing else blocks; the
  [review packet](review-packet.md) labels findings against it.
- Role (`implement`, `review`, `validate`, or `explore`), worker reservation,
  the supervisor to contact, and whether further delegation is permitted.
- Allowed actions and any **actual user-granted** host/action authority.
- The **implementer** git policy: for every harness, the default is to leave
  edits **uncommitted** and report the diff and checks; the supervisor publishes
  with `scripts/finish_child.py`. Record this policy in `plan` at batch start.
  The plan may explicitly permit commit/push/PR actions where the runner is
  known to allow them. An unknown runner uses the default; do not ask for an
  action the runner is known to deny. Implementer and supervisor work follows
  [Sync with main](publishing.md#sync-with-main): no amend, squash, rebase or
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
  [the review packet template](review-packet.md).
- Validator packet fields: [validation.md](validation.md#validator-packets).
- Required output: a final message with the diff/check report (changed
  behavior, exact checks/results; for an implementer, `git status
  --porcelain=v1 --untracked-files=all` from its worktree and the
  `git ls-files --error-unmatch` proof for each new file, per the implementer
  git policy; Linux checks built: each affected
  `checks.x86_64-linux.<name>` → exit status and SHA, or `deferred: <reason>`,
  per [Ready to merge](ready-to-merge.md), condition 4; validation still
  needed; pending questions), whose last lines are this block:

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
  in the foreground ([Build claim](build-claim.md)). `still-running` names
  anything the child launched that has not exited (a monitor, or a covered
  command left by an interrupted run) and where its result can be read; it
  reports a recovery case, never a way to hand off a covered command. A
  validator ends its turn only with the driver's final result, never mid-run; a
  failed probe, degraded observation or activation error retains the
  `validation` claim and stops live work as [Live validation
  steps](validation.md#live-validation-steps), step 6, describes.
- **Expensive steps:** each command covered by the [Build
  claim](build-claim.md) that the child may run, as the exact command in its
  remote-builder form where one applies, wrapped in `timeout <seconds>`, with
  its expected duration and log path, for example
  `timeout 1800 nix build .#checks.x86_64-linux.<name> --no-link`, expected
  `<duration>`, log `<path>`. The field grants only while the supervisor
  holds `build` for this issue; a packet without it grants no covered
  command.

## Collecting the report

**Collecting the report.** Check each child turn's final message with
[`scripts/factory_report.py`](../scripts/factory_report.py) (a message file, or
stdin): it prints the last FACTORY-REPORT block as JSON for `factory.py task
--data-file`, or exits non-zero naming a missing block, a block without its
END line, or an invalid field.

- Missing or unparsable block: continue the same child **once**, asking it to
  end its turn with its FACTORY-REPORT. If that turn still has none, follow
  the history procedure in [the Omnigent adapter](omnigent.md)
  (**Collect, interrupt and resume**).
- `still-running` other than `none`: the recovery case. Keep the worker
  claim, and `build` for a covered command ([Build claim](build-claim.md)),
  until that work is confirmed stopped, and record what is running and where
  its result appears.
