# Publishing task branches

The [software-factory hub](../SKILL.md) points here for syncing with main,
supervisor publication with `finish_child.py` and the lease-push digest.

## Sync with main

**Sync with main.** Before the final review, final checks and any live run,
the branch must contain freshly fetched `origin/main`, without rewriting
anything already pushed:

- **Not yet published:** bring in `origin/main` with the recovery
  `finish_child.py` prints when it refuses a first push that does not contain
  it; the message fits the worktree's state and never uses the stash. Fix
  commit messages and trailers now too.
- **Published:** run `git fetch origin main && git merge --no-edit
  origin/main` in the worktree and publish with `finish_child.py`, a
  fast-forward push; it path-checks a conflict resolution like any commit.
  Never amend, squash, rebase or reset a pushed commit. The human's squash
  merge sets the final commit message, so wording or trailer fixes go in the
  handoff instead.
- **With a grant:** only when `plan` records the user's `lease_push_grant`
  ([coordination contract](coordination.md)) may the supervisor
  rebase a published branch within its scope, and only a non-default task
  branch it created for this batch. It runs the **Lease-push digest** command
  itself and verifies the PR head as below.

Any other replaced head goes to the **Lease-push digest**. The published PR
head must equal the local head (`gh pr view --json headRefOid`) before final
review or live validation, and is verified again afterwards.

## Supervisor publication

**Supervisor publication and denied child git/gh actions.** Both the default
uncommitted-edits handoff and a denied child action use supervisor publication.
A denial is a handoff, not a failure or a correction cycle. Continue the same
child if work remains (see the Omnigent adapter); otherwise the supervisor
publishes with its own authority, no wider than the child's task. Run
[`scripts/finish_child.py`](../scripts/finish_child.py) with the packet's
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
prints the recovery that fits the worktree's state ([Sync with
main](#sync-with-main)) before rerunning. It prints the head
SHA, `origin/main`'s SHA, the branch's own commits since base (SHA and
subject; commits already on `origin/main` are excluded), the PR URL and which
steps it did or skipped (record those in `pr.note`), after verifying a clean
tree and that the remote branch and PR heads equal the local head. Use the
script, not a hand-run sequence. This adds no authority: it never merges a
PR, force-pushes or pushes a protected branch. If it refuses or its action is
denied, stop and report it.

## Lease-push digest

**Lease-push digest.** A published head that must be replaced (a branch
rewritten despite **Sync with main**, with no `lease_push_grant` covering it)
moves its task to `awaiting_manual`. Collect every such task into one
checklist rather than one request each, and repeat its outstanding rows in
every status and handoff:

| Issue | PR | Worktree | Branch | Command | Expected `headRefOid` |
| --- | --- | --- | --- | --- | --- |
| #`<issue>` | #`<pr>` | `<worktree>` | `<branch>` | `git -C <worktree> push --force-with-lease=<branch>:<published-sha> origin HEAD:refs/heads/<branch>` | `<local head SHA>` |

`<published-sha>` is the PR head the factory last verified; the lease fails if
the remote moved since. Until a row's `gh pr view <pr> --json headRefOid`
equals its expected SHA, start no new live validation for that task or for
any task that depends on it (a shared or stacked branch, or an ordering
dependency) or overlaps its scope as compared for [Parallel
pairing](intake.md#parallel-pairing); sharing the single
validation or build slot is not overlap here, since those claims already
serialize it. Other tasks validate as usual, each still guarded by the
published-head check above. When a row matches, resume its task; its
evidence reopens like any other edit ([Ready to merge](ready-to-merge.md)).
