---
name: resolve-issue
description: Take a GitHub issue number in ianepreston/nixos from read through merged-ready PR — preflight the systems the fix needs, work in a throwaway worktree off origin/main, implement, sweep for ancillary changes the fix obsoletes, validate, self-review, open the PR, tear the worktree down. Use only on an explicit request to resolve/fix/implement/work an issue by number ("resolve #631", "fix 458", "/resolve-issue 512"); a request to inspect one ("take a look at 458", "what is #458") is read-and-report, not this workflow.
---

# Resolve an issue

Argument: one issue number (`631`, `#631`, or a full issue URL). If none was
given, ask for it — do not guess from recent activity.

**Read `skills/_shared/host-access.md` first.** It covers the fleet roles,
bounded SSH probes, and Git transport fallbacks. What needs approval is set
only by the **Authorization** section of `AGENTS.md`.

Run this workflow only on an explicit request to resolve, fix, implement or
work the issue. That request authorizes the whole workflow: worktree, commit,
push, PR, and (per `AGENTS.md`) deploying this change to `hpp-1` with
non-destructive validation there. An agent dispatched by a supervisor holds
only the authority its packet passes down from the user. A request only to
inspect an issue gets Phase 1 and a report, then stops: no implementation,
commit, push or PR.

## 1. Read the issue

```sh
gh issue view <N> --comments
```

Read the comments too — the design gets renegotiated there. Note explicitly:

- What it asks for, and anything it rules *out* (issues here often say "no
  vmalert rule, that's #458's call"). Out-of-scope statements are binding.
- Options the issue leaves open. Those the topic guides don't settle are
  Phase 4 questions for the user, not choices to make silently.
- Linked issues/PRs. Skim them; they usually carry the constraint that made the
  issue necessary.

Restate the scope in one or two sentences before moving on. If the issue is
stale — the code already does this, or a later change made it moot — say so and
stop rather than manufacturing a diff.

## 2. Preflight

Identify which validation can run locally and which needs a live host.
Server-app, module, and blueprint changes normally need live validation on
`hpp-1` (dev). Workstation-only changes (`modules/programs/*` and
`luna`/`terra` config) validate by build.

When the user invoked this workflow, activating `hpp-1` for this change and
running non-destructive checks there is already authorized; do not ask again
per switch. A dispatched agent activates `hpp-1` only if its packet grants
it. Any other host, or a destructive or otherwise protected step, needs an
explicit user grant naming that host and action, or a packet granting it. If
one already covers the exact step, proceed under it. Otherwise ask now; a
missing reply leaves that step and the checks that depend on it deferred.
Continue independent work meanwhile.

Check `gh auth status --hostname github.com` for GitHub work. For each
required live stage, use the relevant bounded SSH or transport preflight from
host-access. This can surface missing access before a dependent build. If the
runner lacks access, record the unmet prerequisite and defer the dependent
stages. Continue inspection, implementation, and local checks that the runner
can support. Ask for operator action only for work that depends on it.

If the issue needs secrets that don't exist yet, note it here. `task
secrets:*` is ask-first: raise it in Phase 4 unless a user grant or the packet
already covers that exact operation.

## 3. Worktree

Always a worktree, even when the main checkout looks idle — the user routinely
runs concurrent sessions against this repo and `git switch` in the shared
checkout yanks the tree out from under them.

Refresh `origin/main` using the available Git transport (see host-access),
then create a Git worktree on a temporary or runner-configured path with a name
derived from the intended branch (`fix/valheim-joincode-stale` →
`fix-valheim-joincode-stale`). Use `git worktree add -b <branch>
<worktree-path> origin/<default>`; do not assume a runner-owned directory.
`git worktree list --porcelain` is the authority for locating and cleaning up
the worktree. Confirm with `git log --oneline -1` that HEAD is the commit you
just fetched. Branch prefix follows the repo: `fix/` for a defect, `feat/` for
new behaviour, `chore/` for maintenance.

Two worktree gotchas:

- A fresh worktree lacks the ignored `.pre-commit-config.yaml` that
  `git-hooks.nix` generates. Before its first commit, run `nix develop -c true`
  (or enter `nix develop`) in the worktree. On Darwin this materializes the
  config for the managed global hook; on Linux it installs the project hook.
  Commit normally once that succeeds. Do **not** set
  `PRE_COMMIT_ALLOW_NO_CONFIG=1`: it papers over the missing config and can
  make the local hook a no-op. `task check` remains the full pre-push gate.
- `task deploy:*` / `task rebuild` resolve `nix-secrets` from `flake.lock`, so
  no sibling checkout is needed. For unpublished secrets, publish them on a
  `nix-secrets` branch and deploy that pin (`task secrets:publish`, then
  `task secrets:pin-main` before the PR; see
  [secrets.md](../../docs/agents/secrets.md)). `LOCAL_SECRETS=true` is only
  for bootstrap, VM and recovery drills; see host-access for its worktree
  resolution and `NIX_SECRETS_PATH`.

## 4. Implement

`AGENTS.md` and the topic guides it indexes under `docs/agents/` are the
authority on how this repo is built — module layout, native service vs
container, NFS UID alignment, sops/`restartUnits` placement, the recovery and
`myAppState` obligations for a new app. Read the guide that covers what you're
touching before writing it; most of it exists because something broke once.

**Ask, don't guess — but don't ask what the guides decide.** Where the issue,
`AGENTS.md` or a topic guide settles a choice (the packaging order in
`app-packaging.md`, module placement and option surfaces in
`architecture.md`), follow it and note the call in the PR. Stop and ask only
when a choice is a material trade-off they leave open:

- Architecture the guides don't settle, or a departure from what they say.
- Semantics the issue left open (absent-vs-zero, failure direction, defaults).
- Anything that would change the shape of an existing cross-cutting option
  (`myCaddy.apps`, `myPostgresApp`, `myAuthentik.*`, `myRuntimeCredentials`).
- Scope beyond the issue, or a newly protected operation (`AGENTS.md`
  **Authorization**).
- Anything touching disko — those can never be deployed, only reinstalled, so
  the user needs to know up front.

Naming, comment wording, which helper to reuse, test placement: decide those
yourself.

Repo rules that bite most often:

- New files must be git-tracked (`git add -N`) before `nix eval` can see them —
  including non-`.nix` files like blueprint YAMLs.
- After editing any `version`/`tag`/`rev` pin, run `task hashes` (or
  `task hashes -- --check`). A stale hash is *not* a build failure; it silently
  runs the old code.
- `flake.lock` moves only the input this change needs — usually `nix-secrets`,
  and only after a secrets publish. Never a blanket `nix flake update`.

## 5. Validate

Track every new file (`git add -N`) before any check runs, per the `AGENTS.md`
tracking rule. Run `task check` and the applicable local builds or tests. This
can proceed while live validation is deferred, subject to each check's own
prerequisites.

For live validation, run the host-access preflight. Once access is
established, deploy to `hpp-1` if authorized as in Phase 2 (the user's
invocation, or a dispatched agent's packet; other hosts per `AGENTS.md`
**Authorization**) with `scripts/activate-nixos.sh` or
`task deploy:hpp-1`. The helper asserts the target hostname and closure
identity in the activation chain. See host-access for `--dry-run`,
`--action check` and per-host SSH options. Don't pipe the activation. If it
errors or the target stops answering, stop and report without retrying.

Exercise the change on the target after a successful activation. Check the
unit status, journal, endpoint, or metric the issue requires. Record each
check's command and outcome. For each deferred check, record the prerequisite
and what the user still needs to run, including the expected evidence.
Only checks that ran successfully count as passes. On a Mac, `task check`
defers the Linux checks, so a deferred check is not a pass: build each added or
changed `checks.x86_64-linux.<name>` (`nix build
.#checks.x86_64-linux.<name> --no-link`, which offloads to the declared
builder) or run `task check:linux`. The software-factory skill's
[Ready to merge](../software-factory/references/ready-to-merge.md) condition
says which checks a diff affects.

## 6. Ancillary sweep

A fix usually orphans something elsewhere: a comment describing the bug as
open, a workaround the fix removes, an `AGENTS.md` or `docs/agents/` gotcha
that the new behaviour makes false, a `myAppState` or `myRecovery.apps`
declaration that should move with it, a sibling module that copy-pasted the
same mistake, or docs/comments that narrate the old behaviour
([comments-and-docs.md](../../docs/agents/comments-and-docs.md)).

```sh
rg -n '#<N>\b' --glob '!flake.lock'      # explicit references to this issue
rg -n -i 'workaround|FIXME|TODO|for now|until <thing>' <touched modules>
# Committed + staged + unstaged paths (this sweep runs before commit).
files=$(
  {
    git diff --name-only origin/main...HEAD -- '*.md' '*.nix' '*.py' '*.sh'
    git diff --name-only --cached -- '*.md' '*.nix' '*.py' '*.sh'
    git diff --name-only -- '*.md' '*.nix' '*.py' '*.sh'
  } 2>/dev/null | sort -u
)
if [ -n "$files" ]; then
  # History narration only — "no longer" can be a valid current lifecycle phrase.
  printf '%s\n' "$files" | xargs rg -n -i \
    'previously|used to|was replaced|now uses|migrat|we moved|removed in #'
fi
```

Also read the whole diff: every comment or doc line that describes the old
behaviour must be updated or deleted in this change. Leave no finished-migration
or prior-state narration behind.

Cleanup the accepted fix directly entails (a stale comment, dead workaround,
obsolete gotcha) is already authorized by the request to resolve the issue:
fold it in without a separate question and list each item in the PR; it
counts as approved for the Phase 7 scope check. Ask, with a recommendation per
item, about items that are optional, widen scope or are genuine trade-offs,
and about any item needing a protected operation under `AGENTS.md`
**Authorization** (`task secrets:*`, other live mutations, destructive
actions, disko) even when the fix entails it, unless a user grant or the
packet already covers that exact operation. Continue the rest while
waiting. Anything the user splits off gets a follow-up issue, linked from the
PR.

## 7. Self-review

Self-review is mandatory and needs nothing outside this repo. Read the whole
diff against the base (`git diff origin/<default>...HEAD` plus any uncommitted
changes) and work through this checklist, noting a finding or "clear" for
each, labelled per the finding labels in
[the review packet](../software-factory/references/review-packet.md):

1. **Correctness** — it does what the issue asks, including edge cases (absent
   vs zero, empty input, first run, restart). Where it matters, check the
   rendered config or output, not just the source. An organization-only change
   (architecture rule 8) proves its "no rendered change" claim with
   `task compare:configs BASE=origin/<default> -- --expect-same-all`, or names
   the configurations it intends to change
   ([how](../../docs/agents/testing-and-bootstrap.md#flake-checks-task-check-and-ci)).
2. **Scope** — nothing the issue ruled out, no unrelated churn, and every
   ancillary change was approved in Phase 6.
3. **Existing contracts** — published option surfaces and contracts keep their
   shape (or the change is called out), the `AGENTS.md` architecture rules
   hold, and docs or skills describing the touched behaviour still match it.
4. **Architecture anti-patterns** — walk the
   [anti-pattern checklist](../../docs/agents/architecture.md#anti-pattern-checklist)
   (escape hatches, copied literals, mirrored surfaces, app knowledge in
   infrastructure), rule 5's extraction threshold, and, for an engine/app
   swap or rename, the
   [swap sweep](../../docs/agents/architecture.md#engineapp-swap-sweep).
5. **Comments and docs** — the diff leaves no stale or history-narrating
   comments/docs for the touched behaviour
   ([comments-and-docs.md](../../docs/agents/comments-and-docs.md)); Phase 6
   covered the ancillary sweep.
6. **Failure behavior** — when a dependency, secret, host or network is
   missing, it fails in the intended direction and visibly; nothing is
   silently skipped or reported as success.
7. **Privacy** — scan the diff, regenerated outputs (`docs/reference/options.md` and other generated docs), rendered option `description` strings, commit messages, the PR body and evidence (including quoted logs) for PII and secret material per [the review packet](../software-factory/references/review-packet.md).
8. **Validation** — every claim the PR makes is backed by a check that ran and
   fits the change; failed, skipped and deferred checks are named.

A review facility the runner provides (a harness review skill or command) may
augment the checklist: run it as well and fold in its findings, but it neither
replaces nor changes the checklist. If none is available, the checklist alone
completes this step; do not block on or go looking for one. Use a separate
reviewer agent only when the session permits spawning one; give it the diff
and acceptance criteria rather than your conclusions.

Address what the review finds. Push back on findings that are wrong rather
than churning the code to satisfy them; say which you rejected and why. Carry
the outcome into the PR and the final report: which review sources ran, the
unresolved risks, and the limits of the validation. "Review passed" alone is
not a result.

## 8. Commit, PR, teardown

Commit in the worktree normally, after the dev-shell setup above, with a subject
in the house style (`<area>: <imperative>`, e.g. `valheim: publish a player-count
gauge from the notifier roster`).

The commit author is the checkout's configured Git identity; this step doesn't
change it. Never put a personal email or account identifier in a trailer; follow
the **PII never goes in git or GitHub** rule in `AGENTS.md`.

Push the task branch with a working Git transport. See host-access for scoped
fallbacks if the configured transport is unavailable. Then `gh pr create`.
PR bodies here are substantial — match the repo's existing ones (`gh pr list
--state merged --limit 3 --json body` if you need a model):

- `Closes #<N>.` on the first line.
- `## What` — the change, with the concrete output/behaviour where it helps.
- The design calls, each with the alternative you rejected and why. This is the
  part the user actually reads; a decision the issue left open belongs here even
  if they chose it in Phase 4.
- `## What it does not do` — scope the issue explicitly excluded.
- Drive-by / ancillary changes from Phase 6.
- `## Validation` — commands and outcomes, including failed, skipped, and
  deferred checks. For each incomplete check, name the reason, the steps
  still to run, and the evidence that would complete validation.

Pushing the branch and opening the PR need no confirmation. Before teardown,
**verify publication** from GitHub. The local tracking ref can be stale:

```sh
gh pr view <PR#> --json url,headRefName,state
git -C "<worktree-path>" symbolic-ref --short HEAD
git -C "<worktree-path>" rev-parse HEAD
gh api repos/ianepreston/nixos/branches/<branch> --jq .commit.sha
gh pr list --repo ianepreston/nixos --head <branch> --state merged --json headRefOid
```

Require the symbolic-ref query to succeed and return exactly `<branch>`.
A detached HEAD or another checked-out branch means publication is unverified,
even if the SHAs match: preserve the worktree and report that state.
Require a successful local HEAD query with a nonempty SHA. Require either a
successful remote branch query returning that SHA or a successful merged PR
query with a matching `headRefOid`.
If neither query supplies a match, preserve the worktree and report why.
This includes a rebased PR whose head differs from local HEAD, even if their
trees match.

Before removal, check the worktree for tracked, untracked and ignored files:

```sh
git -C "<worktree-path>" status --porcelain --untracked-files=all --ignored
```

If the status check fails, preserve the worktree. Any output other than this
explicit allowance means preserve: `!! .pre-commit-config.yaml`, only after
confirming it is the unchanged, regenerable generated symlink created by the
dev-shell setup above. An unverified file or replacement symlink at that path
gets no allowance; neither do other ignored files or directories.

Only after publication is verified and the status check succeeds with no
output beyond that allowance, run ordinary
`git worktree remove "<worktree-path>"` from outside that worktree. If removal
refuses, preserve it; never retry with force or delete files to make removal
succeed.

For any preserved worktree, report its path, the verification/removal failure
or remaining tracked, untracked and ignored state, without publishing file
contents or sensitive paths. Let the user decide how to handle it. Never
automatically stage, commit, delete or relocate unknown work for cleanup.

Report back with the PR URL, the design calls the user made, and any
follow-up issues filed. State which checks failed, were skipped, or were
deferred, why, and what the user still needs to run.
