#!/usr/bin/env python3
"""Publish a child's work from the supervisor; never merges.

Reconciles default handoffs and denied actions before acting, so reruns are safe:
commit (only when the worktree has changes), push the task branch
(fast-forward only), open the PR (only when the branch has none). It then
verifies a clean tree and that the remote branch and PR heads equal the local
head, and prints a JSON summary of what it did and skipped.

Base: HEAD must descend from base. The branch's own history is base..HEAD
minus everything on freshly fetched --remote/--pr-base: commits already on
main are not child-authored, so they are neither path-checked nor listed in
`commits`. A merge commit is allowed only when every parent after the first
is on that main (a merge of main into the branch); its diff against each of
those parents (everything the branch then differs from main by, including a
hand-made resolution or a reverted upstream change) is path-checked like a
commit.

First publication (no remote branch yet) also requires the branch to contain
main's tip, and otherwise refuses with a recovery that fits the worktree: a
fast-forward when the branch has no commits of its own, a rebase when it has
commits and a clean tree, and no command when it has both commits and
uncommitted edits. None of them uses the stash. A published branch
is never asked to rebase: rewriting it would need a lease push, which this
script never does; merge main into it instead.

Trust boundaries: CLI arguments come from the supervisor (trusted). The
worktree contents and paths touched by the child's commits are child-authored
and checked; git/gh output is trusted as reported. Every refusal check runs
before the first commit, push or PR.

Untracked files: the child `git add -N`s every new file it means to ship, so
an untracked (not intent-to-add, not ignored) file anywhere in the worktree is
a stray and is refused by name; one outside --allow is refused as outside.

Sinks (the only mutations):
  1. `git add` / `git commit` in the worktree: only tracked or intent-to-add
     paths matching --allow.
  2. `git push`: the checked branch to a non-default remote branch,
     fast-forward only, no tags, to the single push URL, which must equal the
     fetch URL and be github.com/--repo exactly.
  3. `gh pr create` on github.com as the fixed ACCOUNT: base --pr-base.
Local-only update: `git fetch` of --pr-base into its remote-tracking ref,
after the remote URL checks pass.
Read-only probes: git status/log/diff/ls-remote, `gh auth status`,
`gh pr list`, `gh pr view`, `gh api .../branches/<branch>`.
"""

import argparse
import json
import os
import re
import shlex
import subprocess
import sys
import time
from fnmatch import fnmatchcase
from pathlib import Path
from urllib.parse import urlsplit

ACCOUNT = "ianepreston"
HOST = "github.com"
PROTECTED = {"main", "master"}
IN_PROGRESS = (
    "MERGE_HEAD",
    "CHERRY_PICK_HEAD",
    "REVERT_HEAD",
    "REBASE_HEAD",
    "rebase-merge",
    "rebase-apply",
)
PR_FIELDS = (
    "number,url,state,headRefName,baseRefName,isCrossRepository,author,headRefOid"
)
PR_HEAD_ATTEMPTS = 5


class Refusal(Exception):
    pass


def run(*argv, check=True):
    env = dict(
        os.environ, GIT_LITERAL_PATHSPECS="1", GH_PROMPT_DISABLED="1", GH_HOST=HOST
    )
    process = subprocess.run(
        argv,
        check=False,
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
    )
    if check and process.returncode:
        detail = (process.stderr or process.stdout).strip()
        raise Refusal(f"`{' '.join(argv[:4])} …` failed: {detail}")
    return process


def git(worktree, *argv, check=True):
    return run("git", "-C", str(worktree), *argv, check=check)


def paths_z(output):
    return {path.strip("\n") for path in output.split("\0") if path.strip("\n")}


def allowed(path, patterns):
    """`dir/` matches a subtree; otherwise fnmatch per segment (`*` stays in one)."""
    parts = path.split("/")
    for pattern in patterns:
        if pattern.endswith("/"):
            if path.startswith(pattern):
                return True
            continue
        segments = pattern.split("/")
        if len(segments) == len(parts) and all(
            fnmatchcase(part, segment) for part, segment in zip(parts, segments)
        ):
            return True
    return False


def active_account():
    status = run("gh", "auth", "status", "--hostname", HOST, check=False)
    account = None
    for line in (status.stdout + status.stderr).splitlines():
        found = re.search(rf"Logged in to {re.escape(HOST)} account (\S+)", line)
        if found:
            account = found.group(1)
        elif account and re.search(r"Active account:\s*true", line):
            return account
    return None


def github_path(url):
    """Return OWNER/NAME for a github.com ssh/scp/https URL, else None."""
    if "://" in url:
        parsed = urlsplit(url)
        if parsed.scheme not in ("ssh", "https") or parsed.hostname != HOST:
            return None
        path = parsed.path
    else:
        found = re.fullmatch(r"(?:[^@/:]+@)?([^/:]+):(.+)", url)
        if not found or found.group(1).lower() != HOST:
            return None
        path = found.group(2)
    path = path.strip("/")
    return path.removesuffix(".git")


def check_remote(worktree, remote, repo, branch):
    fetch = git(worktree, "remote", "get-url", remote).stdout.strip()
    pushes = git(worktree, "remote", "get-url", "--push", "--all", remote)
    pushes = pushes.stdout.split()
    if len(pushes) != 1:
        raise Refusal(f"{remote} has {len(pushes)} push URLs; expected exactly one")
    if pushes[0] != fetch:
        raise Refusal(f"{remote} push URL {pushes[0]} differs from fetch URL {fetch}")
    if github_path(fetch) != repo:
        raise Refusal(f"{remote} URL {fetch} is not {HOST}/{repo}")
    default = git(worktree, "ls-remote", "--symref", remote, "HEAD", check=False)
    match = re.search(r"^ref: refs/heads/(\S+)\s+HEAD", default.stdout, re.MULTILINE)
    if default.returncode or not match:
        raise Refusal(f"cannot determine {remote}'s default branch; refusing")
    if branch in PROTECTED or match.group(1) == branch:
        raise Refusal(f"refusing protected/default branch {branch}")


def is_ancestor(worktree, commit, descendant):
    probe = ("merge-base", "--is-ancestor", commit, descendant)
    return git(worktree, *probe, check=False).returncode == 0


def check_worktree(args):
    worktree = Path(args.worktree).resolve()
    top = git(worktree, "rev-parse", "--show-toplevel").stdout.strip()
    if Path(top).resolve() != worktree:
        raise Refusal(f"{worktree} is not a worktree root ({top})")
    for marker in IN_PROGRESS:
        path = git(worktree, "rev-parse", "--git-path", marker).stdout.strip()
        if (worktree / path).exists():
            raise Refusal(f"a merge/rebase/cherry-pick is in progress ({marker})")
    if git(worktree, "ls-files", "--unmerged").stdout.strip():
        raise Refusal("the index has unmerged (conflicted) paths; resolve them first")
    branch = git(worktree, "symbolic-ref", "--short", "HEAD", check=False)
    if branch.returncode or branch.stdout.strip() != args.branch:
        found = branch.stdout.strip() or "detached HEAD"
        raise Refusal(f"checked-out branch is {found}, expected {args.branch}")
    check_remote(worktree, args.remote, args.repo, args.branch)
    tracking = f"refs/remotes/{args.remote}/{args.pr_base}"
    git(
        worktree,
        "fetch",
        "--quiet",
        "--no-tags",
        args.remote,
        f"+refs/heads/{args.pr_base}:{tracking}",
    )
    main = git(worktree, "rev-parse", "--verify", f"{tracking}^{{commit}}")
    main = main.stdout.strip()
    base = git(
        worktree, "rev-parse", "--verify", f"{args.base}^{{commit}}", check=False
    )
    if base.returncode:
        raise Refusal(f"base {args.base} is not a commit in this repository")
    base = base.stdout.strip()
    if not base.startswith(args.base.lower()):
        raise Refusal(f"base {args.base} resolved to {base}; pass a SHA")
    merge_base = git(worktree, "merge-base", "HEAD", base, check=False).stdout.strip()
    if merge_base != base:
        raise Refusal(f"HEAD does not descend from base {base}")
    foreign = [
        merge
        for merge, merged in own_merges(worktree, base, main)
        if any(not is_ancestor(worktree, parent, main) for parent in merged)
    ]
    if foreign:
        raise Refusal(
            "merge commits since base that merge something other than "
            f"{args.remote}/{args.pr_base}: {', '.join(foreign)}"
        )
    return worktree, base, main


def own_range(base, main):
    return (f"{base}..HEAD", "--not", main)


def own_merges(worktree, base, main):
    """(merge, parents after the first) for each branch merge since base."""
    listed = git(worktree, "rev-list", "--merges", *own_range(base, main))
    for merge in listed.stdout.split():
        yield merge, git(worktree, "rev-parse", f"{merge}^@").stdout.split()[1:]


def changed_paths(worktree, base, main):
    """Paths branch commits since base touched, the dirty set, and untracked.

    The dirty set includes the untracked files, which are also returned alone.

    `git log` shows no paths for a merge, so each merge is diffed against its
    merged (main) parents.
    """
    quiet = ("-c", "core.quotePath=false")
    committed = paths_z(
        git(
            worktree,
            *quiet,
            "log",
            "--no-renames",
            "--name-only",
            "--format=",
            "-z",
            *own_range(base, main),
        ).stdout
    )
    for merge, merged in own_merges(worktree, base, main):
        for parent in merged:
            diff = ("diff", "--no-renames", "--name-only", "-z", parent, merge)
            committed |= paths_z(git(worktree, *quiet, *diff).stdout)
    untracked = paths_z(
        git(worktree, *quiet, "ls-files", "--others", "--exclude-standard", "-z").stdout
    )
    dirty = set(untracked)
    for argv in (
        ("diff", "--cached", "--no-renames", "--name-only", "-z", "HEAD"),
        ("diff", "--no-renames", "--name-only", "-z"),
        ("diff", "--no-renames", "--name-only", "-z", "HEAD"),
    ):
        dirty |= paths_z(git(worktree, *quiet, *argv).stdout)
    return committed, dirty, untracked


def remote_head(worktree, remote, branch):
    listed = git(worktree, "ls-remote", "--heads", remote, f"refs/heads/{branch}")
    return listed.stdout.split()[0] if listed.stdout.strip() else None


def gh_repo(args):
    return ("--repo", f"{HOST}/{args.repo}")


def existing_pr(args):
    listed = run(
        "gh",
        "pr",
        "list",
        *gh_repo(args),
        "--head",
        args.branch,
        "--state",
        "all",
        "--json",
        PR_FIELDS,
    )
    prs = json.loads(listed.stdout or "[]")
    if not prs:
        return None
    if len(prs) > 1 or prs[0]["state"] != "OPEN":
        found = ", ".join(f"{pr['url']} ({pr['state'].lower()})" for pr in prs)
        raise Refusal(f"branch already has PRs needing a human decision: {found}")
    pr = prs[0]
    problems = [
        f"{label} is {found!r}, expected {expected!r}"
        for label, found, expected in (
            ("head branch", pr["headRefName"], args.branch),
            ("base branch", pr["baseRefName"], args.pr_base),
            ("author", (pr.get("author") or {}).get("login"), ACCOUNT),
            ("cross-repository", pr["isCrossRepository"], False),
        )
        if found != expected
    ]
    if problems:
        raise Refusal(f"existing PR {pr['url']}: " + "; ".join(problems))
    return pr


def verify_pr_head(args, url, head):
    found = None
    for attempt in range(PR_HEAD_ATTEMPTS):
        view = run("gh", "pr", "view", url, *gh_repo(args), "--json", "headRefOid")
        found = json.loads(view.stdout)["headRefOid"]
        if found == head:
            return
        if attempt + 1 < PR_HEAD_ATTEMPTS:
            time.sleep(2)
    raise Refusal(f"PR {url} head {found} != local head {head}")


def stale_base_message(args, worktree, main, dirty):
    """The recovery for a first publication that lacks main's tip.

    Never a stash: the stash is shared by every worktree of the repository.
    """
    upstream = f"{args.remote}/{args.pr_base}"
    prefix = f"first publication of {args.branch} must contain {upstream} ({main})"
    wt = shlex.quote(str(worktree))
    if is_ancestor(worktree, "HEAD", main):
        # No commits of its own: a fast-forward keeps uncommitted edits in place.
        return (
            f"{prefix}; fast-forward it, then rerun: "
            f"git -C {wt} merge --ff-only {upstream} (if git refuses because "
            f"{upstream} changed an edited path, stop and report; do not stash)"
        )
    if dirty:
        return (
            f"{prefix}; the branch has unpushed commits and uncommitted edits, "
            "so commit the edits or stop and report before syncing (do not stash)"
        )
    return f"{prefix}; rebase it, then rerun: git -C {wt} rebase {upstream}"


def finish(args):
    done, skipped = [], []
    worktree, base, main = check_worktree(args)
    account = active_account()
    if account != ACCOUNT:
        raise Refusal(
            f"active gh account on {HOST} is {account or 'unknown'}, expected "
            f"{ACCOUNT}; run `gh auth switch --hostname {HOST} --user {ACCOUNT}`"
        )
    committed, dirty, untracked = changed_paths(worktree, base, main)
    outside = sorted(p for p in committed | dirty if not allowed(p, args.allow))
    if outside:
        raise Refusal("paths outside --allow: " + ", ".join(outside))
    if untracked:
        raise Refusal(
            "untracked files under --allow (`git add -N` each one to ship it, "
            "otherwise remove it): " + ", ".join(sorted(untracked))
        )

    message = Path(args.message_file).read_text() if args.message_file else None
    if dirty and message is None:
        raise Refusal("worktree has changes; --message-file is required")

    # A new commit only adds descendants, so an ancestor of HEAD stays one.
    remote = remote_head(worktree, args.remote, args.branch)
    if remote and (
        git(worktree, "cat-file", "-e", f"{remote}^{{commit}}", check=False).returncode
        or git(
            worktree, "merge-base", "--is-ancestor", remote, "HEAD", check=False
        ).returncode
    ):
        raise Refusal(f"remote {args.branch} at {remote} is not an ancestor of HEAD")
    # Rebasing is safe only before the first push; committing below only adds
    # descendants, so checking HEAD now covers the commit too.
    if remote is None and not is_ancestor(worktree, main, "HEAD"):
        raise Refusal(stale_base_message(args, worktree, main, dirty))
    pr = existing_pr(args)
    if pr is None:
        if not (args.title and args.body_file):
            raise Refusal("no PR yet; --title and --body-file are required")
        # Check readability before committing or pushing.
        Path(args.body_file).read_text()

    if dirty:
        git(worktree, "add", "--all", "--", *sorted(dirty))
    staged = git(worktree, "diff", "--cached", "--quiet", check=False).returncode
    if dirty and staged:
        message_path = str(Path(args.message_file).resolve())
        git(worktree, "commit", "--quiet", "--file", message_path)
        done.append("commit")
    else:
        skipped.append("commit")
    head = git(worktree, "rev-parse", "HEAD").stdout.strip()
    if head == base:
        raise Refusal("nothing to publish: HEAD equals base and the tree is clean")

    if remote == head:
        skipped.append("push")
    else:
        git(
            worktree,
            "-c",
            "push.followTags=false",
            "push",
            "--quiet",
            args.remote,
            f"HEAD:refs/heads/{args.branch}",
        )
        done.append("push")

    if pr:
        url = pr["url"]
        skipped.append("pr")
    else:
        created = run(
            "gh",
            "pr",
            "create",
            *gh_repo(args),
            "--base",
            args.pr_base,
            "--head",
            args.branch,
            "--title",
            args.title,
            "--body-file",
            str(Path(args.body_file).resolve()),
        )
        url = created.stdout.strip().splitlines()[-1]
        done.append("pr")

    status = git(worktree, "status", "--porcelain", "--untracked-files=all").stdout
    if status.strip():
        raise Refusal("worktree is not clean after commit:\n" + status)
    published = run(
        "gh",
        "api",
        "--hostname",
        HOST,
        f"repos/{args.repo}/branches/{args.branch}",
        "--jq",
        ".commit.sha",
    ).stdout.strip()
    if published != head or remote_head(worktree, args.remote, args.branch) != head:
        raise Refusal(f"remote head {published or 'missing'} != local head {head}")
    verify_pr_head(args, url, head)
    log = git(worktree, "log", "--reverse", "--format=%H%x09%s", *own_range(base, main))
    commits = [
        dict(zip(("sha", "subject"), line.split("\t", 1)))
        for line in log.stdout.splitlines()
    ]
    return {
        "head": head,
        "base": base,
        "pr_base_head": main,
        "commits_since_base": len(commits),
        "commits": commits,
        "pr": url,
        "account": account,
        "done": done,
        "skipped": skipped,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--worktree", required=True)
    parser.add_argument("--branch", required=True)
    parser.add_argument("--base", required=True, help="packet base SHA")
    parser.add_argument(
        "--allow",
        action="append",
        required=True,
        help="path glob (`*` does not cross `/`) or subtree prefix ending in /",
    )
    parser.add_argument("--message-file", help="commit message")
    parser.add_argument("--title")
    parser.add_argument("--body-file", help="PR body")
    parser.add_argument("--remote", default="origin")
    parser.add_argument("--repo", default="ianepreston/nixos", help="OWNER/NAME")
    parser.add_argument("--pr-base", default="main")
    args = parser.parse_args()
    try:
        print(json.dumps(finish(args), indent=2))
    except (Refusal, OSError) as error:
        print(f"finish_child: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
