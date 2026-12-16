# Factory-run retrospective

Use this recipe for the batch handoff's friction section and to compare
enabling work with observed outcomes. Record the session ID prefixes, issue
set and UTC start/end of each run before combining evidence. The coordination
DB spans runs and supervisors; its totals are not automatically run totals.

## Privacy and evidence

Anything leaving the machine follows [AGENTS.md's PII
rules](../../../AGENTS.md#pii-never-goes-in-git-or-github). Session ID prefixes
and handles are fine; transcript excerpts containing third-party personal
data are not. Keep exports, raw digests and PR dumps local and untracked.
Redact at the point of writing a handoff, issue, PR or review comment; prefer
counts and technical summaries over transcript quotations. Review script
output too, particularly resource tokens and URLs, before sharing it.

## Supervisor sessions

Export each supervisor session with the Omnigent CLI command:

```sh
omnigent session export --id <id> --output <id>.jsonl
```

Line 1 is `session_meta`, containing cost and `usage_by_model`. Use that
metadata for cost per run; retain the model breakdown to explain differences
between runs. Inspect the export locally to build a digest of:

- User turns, especially corrections, answers and additional grants.
- `AskUserQuestion` calls and what resumed after each answer.
- `sys_session_send` calls and the child/session they addressed.
- Child finished/DONE and failed notices, with their issue and outcome.
- Errors and the resulting retry, correction or unresolved blocker.

Search the export for these friction signals:

```sh
rg -n 'claude_sdk_auth_failed|correction cycle|force|classifier|DONE .* failed' <id>.jsonl
```

Treat matches as leads: inspect their context to distinguish actual
classifier denials, failed children and correction cycles from quoted
instructions or harmless mentions. Count distinct incidents rather than
every repeated log line. Do not use `~/.omnigent/chat.db`: it is stale and
unreliable. `sys_session_get_history` caps at 50 items; use session export for
the full transcript. These Omnigent commands and limitations are the recipe
specified by [issue #1328](https://github.com/ianepreston/nixos/issues/1328);
the repository does not implement the Omnigent CLI or its export schema.

## Coordination DB

Read the current snapshot and locate the shared DB:

```sh
python3 skills/software-factory/scripts/factory.py show
factory_db="$(git rev-parse --path-format=absolute --git-common-dir)/software-factory/state.sqlite3"
```

The path is the same across linked worktrees. `show` includes only the last
20 mutation events; query SQLite read-only for the full history.
[The coordination contract](coordination.md) describes tasks, ownership and
claims. `supervisor` holds the owner, limits and plan data; `tasks` holds
current status and metadata; `claims` holds current resource reservations.
`events` has `id`, UTC `at`, `owner`, `command` and JSON `data`. Issue and
status are inside `data`, not separate event columns. A `task` event records
the resulting status and only the incoming metadata, rather than a cumulative
task snapshot. Events show recorded intent/history, not proof of external
actions or successful validation.

Count events containing `REQUEST_CHANGES` per issue:

```sh
sqlite3 -readonly "$factory_db" <<'SQL'
SELECT json_extract(data, '$.issue') AS issue, count(*) AS request_changes_events
FROM events
WHERE instr(data, 'REQUEST_CHANGES') > 0
  AND json_extract(data, '$.issue') IS NOT NULL
GROUP BY issue
ORDER BY issue;
SQL
```

This counts each matching event once, even with several occurrences. It
measures recorded markers, including any quoted marker in metadata; inspect
context before equating the count with independent review rounds.

Measure status dwell between consecutive task and reconcile transitions for
each issue:

```sh
sqlite3 -readonly "$factory_db" <<'SQL'
WITH transitions AS (
  SELECT id, at, json_extract(data, '$.issue') AS issue,
         json_extract(data, '$.status') AS status
  FROM events WHERE command = 'task'
  UNION ALL
  SELECT events.id, at, json_extract(applied.value, '$.issue') AS issue,
         json_extract(applied.value, '$.action') AS status
  FROM events, json_each(events.data, '$.applied') AS applied
  WHERE command = 'reconcile'
    AND json_extract(applied.value, '$.issue') IS NOT NULL
    AND json_extract(applied.value, '$.action') IS NOT NULL
), intervals AS (
  SELECT issue, status, at,
         lead(at) OVER (PARTITION BY issue ORDER BY at, id) AS next_at
  FROM transitions
)
SELECT issue, status,
       round(sum((julianday(next_at) - julianday(at)) * 24), 3) AS hours
FROM intervals
WHERE next_at IS NOT NULL
GROUP BY issue, status
ORDER BY issue, status;
SQL
```

Repeated same-status updates split an interval without changing its total.
The final interval is excluded because it has no next transition. Time
before a task's first recorded transition cannot be inferred, including
tasks created by `claim`.
The query and helper include each `reconcile` event's `applied[]` transitions
at the event timestamp.
For a run-specific report, clip intervals to the run's UTC boundaries rather
than filtering out the preceding transition that establishes its starting
status. Retain those boundaries and any omissions in the report.

## GitHub evidence and optional helper

Collect PR evidence separately, splitting date ranges because of the
100-row cap. For example, use adjacent, non-overlapping creation windows:

```sh
gh pr list --repo ianepreston/nixos --state all --limit 100 --search 'created:2026-12-01..2026-12-07' --json number,url,state,mergedAt,headRefName,isCrossRepository > /tmp/factory-prs-week1.json
gh pr list --repo ianepreston/nixos --state all --limit 100 --search 'created:2026-12-08..2026-12-14' --json number,url,state,mergedAt,headRefName,isCrossRepository > /tmp/factory-prs-week2.json
```

Narrow any window returning 100 rows until each is below the cap. Include PRs
created before the run if they belong to its tasks; creation time is not
merge time. Combine the arrays locally into one JSON array, deduplicating by
URL, before passing the dump to the helper. An incomplete dump cannot prove
there are no leftover claims on merged work.

```sh
python3 skills/software-factory/scripts/factory_retro.py --db "$factory_db"
python3 skills/software-factory/scripts/factory_retro.py --db "$factory_db" --prs /tmp/factory-prs.json
# Include the final task intervals only with a confirmed end boundary:
python3 skills/software-factory/scripts/factory_retro.py --db "$factory_db" --until 2026-12-15T00:00:00Z
```

The standard-library helper opens SQLite with `mode=ro` and runs no GitHub,
network or subprocess commands. `--db` is required; it neither creates a DB
nor discovers one by running Git. It prints per-issue event counts and dwell
hours, always including `awaiting_manual` and `blocked`, with zeroes for tasks
without matching history. Default dwell matches the completed intervals in
the query. `--until` closes each final task interval at an explicit,
timezone-qualified timestamp at or after every task or reconcile transition.
Use it only when those final statuses actually held through that boundary;
it does not clip or filter history to a run.

With `--prs`, it also lists current claims on tasks with merged PRs in the
dump. It matches `pr.url` first; only without a URL does it use a unique
same-repository PR on `packet.branch`. Ambiguous branches, fork PRs in branch
fallback, and absent PRs are not treated as merged. These are candidates for
inspection, not permission to release claims. Capture `show` at intake:
current claims cannot reconstruct reservations already released during a run.

## Handoff metrics

Report the evidence window and limitations alongside:

- `REQUEST_CHANGES` events per issue, checked against review outcomes.
- Hours in `awaiting_manual` and `blocked` per issue, with open intervals
  identified.
- Classifier denials and their effect on progress, from the session digest.
- Leftover claims at intake and what evidence resolved each one.
- Cost per run from `session_meta`, with `usage_by_model` when useful.

Connect recurring friction to concrete enabling work and compare expected
gains with measured outcomes. This recipe grants no permission to expand a
batch, file issues, mutate coordination state or release reservations.
