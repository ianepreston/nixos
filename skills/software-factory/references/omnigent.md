# Omnigent delegation adapter

Use this only when running the supervisor in Omnigent. Discover the current
tool schemas; these names describe capabilities, not a promise that a
particular version has every argument or harness.

Prefer one Polly supervisor running the canonical factory workflow, with
direct implementation and review workers. Polly's generic fanout defaults
are not the factory's limits: a per-turn dispatch cap does not cap concurrent
descendants. Its worktree/registry conventions must not create a second owner
or bypass the shared reservations. Repo worktrees, metadata/PII rules and
authorization remain authoritative.

## Discover and launch

- `sys_session_get_info({})` reports the bound host's `configured_harnesses`.
  A harness is ready only when its value is `true`; missing or unknown values
  need a bounded preflight. `sys_agent_list` identifies registered agents and
  host availability. Do not dispatch a worker marked unavailable.
- `sys_list_models` reports the models available in the calling agent's
  context; a supervisor's own model list does not prove a different worker's
  model is usable. Use worker defaults unless a suitable override is verified.
- Reserve a worker slot before dispatch. For an existing registered agent,
  `sys_session_create(agent_id=…, title=…)` creates an idle child when the
  initial message is omitted. Persist its returned `conversation_id`, then
  drive that child with `sys_session_send(session_id=…, args=…)`. A runtime
  exposing declared named workers may instead support named dispatch; follow
  its advertised schema and still reserve before launch.
- The child's session `title` is its worker token exactly (the `<token>` in
  `worker:<token>`, for example `implement-123-a`), so a session can be tied
  to its claim without a recorded handle. When a create or send returns an
  error, times out or returns no handle, the child may still exist: before
  any resend, list this supervisor's sub-agent sessions
  (`sys_session_list`) and look for that title. Found: record its
  `conversation_id` and inspect it as **Collect, interrupt and resume**
  describes instead of sending again. Not found, or the listing failed: the
  attempt stays occupied capacity under its claim; a retry uses a fresh
  token (a new claim and title) within the worker cap.
- Map the packet's role to an accepted runtime `purpose` when required.
  Polly's purpose guard accepts `implement`, `review`, `explore` and `search`,
  not `validate`. A validator doing read-only probes can use `explore`; one
  performing an explicitly authorized activation needs a bounded `implement`
  packet that permits only that validation action and excludes source edits.
- Use default child placement for parent/child supervision. `same_host` and
  `managed` placements create independent sessions whose replies are not
  forwarded to the parent; do not accidentally select them for this workflow.
  Managed placement also needs a configured provider and approved profile.
- Supply the full task packet with an absolute worktree path and require the
  worker to confirm that cwd. Siblings can share a filesystem; sessions do not
  create Git worktree isolation automatically. Do not assume repo skills were
  inherited: pass the canonical paths and ask the worker to read them.

If using an outer supervisor with Polly as an issue-level child, the child
coordinator itself and every descendant consume worker slots. With two slots,
that leaves one worker below Polly at a time. Require shared claims or choose
a direct coder instead. Generic Polly workers may use approval bypass and
have access to the caller's credentials; a prompt prohibition is not a
technical deployment gate. Do not claim sandboxing or permission enforcement.

## Dispatch arguments

- Call `sys_advise_models` before every dispatch. For a **new** session pass
  its recommended model as `args.model` (IDs carry the `system.ai.` prefix);
  a model in `plan.unavailable_models` or on the [known-bad
  list](#known-bad-models) is excluded from advice and fallbacks alike.
  Precedence: a verified override; when retrying after a model failure, the
  last model known to work for that worker; else the advice; else the last
  model known to work; else a fallback not recorded unavailable
  (`system.ai.gpt-6-2-sol` for `codex`, `system.ai.claude-opus-5-5` for
  `claude_code`), else the worker default. Whatever this yields is then held
  to the cell's [model floor](#model-floors). Every candidate, fallbacks and
  the worker default included, is usable only once its [smoke
  test](#model-smoke-test) passes.
- **How the router really behaves** (read from Omnigent 0.22.0, observed in
  batch 11). One LLM judge call per **task**, however many `agents` you list:
  the entries are merged into one menu and the judge picks the worker **and**
  the model, so you get one recommendation, not one per agent. The
  first/middle/last tiering is only a prompt instruction; code does not
  enforce it, and identical-shaped tasks can land on different ladder
  positions. The rationale is the judge's own prose ("most capable" means
  "last entry in my list", not a capability finding) and is not rewritten
  after clamping. The judge sees only the first 4000 characters of `task`,
  never `purpose` or read-only status, and the `tier` field the tool
  description mentions is not returned.
  Consequences: (1) to get advice for a specific worker, send a **separate
  call with only that agent** (one task per call or per worker); listing
  several workers asks the router to choose among them. (2) Do not read the
  rationale as a capability claim; check that the returned model is in the
  ladder you passed and meets the task's [model floor](#model-floors), which
  overrides a pick below it.
  (3) Put complexity and risk in the first lines of `task`, since only the
  head is judged.
- Pass the worker's ladder below as that agent entry's `models` list on every
  `sys_advise_models` call, cheapest first. A short ordered list keeps picks
  cheap, and the router clamps an unknown id to the FIRST entry of the merged
  menu (observed: a `claude-opus-5.5` pick clamped to `claude-fable-5`). Drop
  ids recorded unavailable or not reported by `sys_list_models` for that
  worker; with fewer than two left, omit `models`. An empty list means
  discovery, not "no models".
  - `claude_code`: `system.ai.claude-haiku-5-5`, `system.ai.claude-sonnet-5-5`,
    `system.ai.claude-opus-5-5`
  - `codex`: `system.ai.gpt-6-luna`, `system.ai.gpt-6-1-terra`,
    `system.ai.gpt-6-2-sol`
  - `pi`, `opencode`: `system.ai.glm-5-3-flash`, `system.ai.kimi-k3-1-pro`,
    `system.ai.claude-sonnet-5-5`

  Source: the Databricks AI Index coding frontier (cost per completed task,
  pass rate; 2026-11-24). Sonnet 5.5 scored above Opus 5.5 at half the cost
  and the GPT ladder's pass rate was flat. Use `system.ai.claude-fable-5-1`
  only as a verified override for a final review of high-risk code. Refresh
  when the Index updates.
- For every harness, the default implementer packet asks for **uncommitted**
  edits and a report of the diff and checks. The supervisor publishes with
  `finish_child.py`. Follow the factory skill's git policy
  ([packets.md](packets.md#packet-fields)): a plan may explicitly permit
  commit/push/PR actions where the runner is known to allow them.
- A continuation (same title, or `session_id`) runs on the session's
  **original** model and ignores `args.model`; start a new title to change
  model or vendor, and keep the same session when a denied-action follow-up or
  a pending report needs the same child.
- Set `purpose` on every `sys_session_send`, including continuations.

### Model floors

The supervisor sets each task's complexity from the issue and diff scope, not
from the router. **Simple**: docs, comments, a one-line config value.
**Moderate**: an ordinary code or module change. **Complex or
security-adjacent**: cross-cutting or multi-module work, or anything touching
auth, SSO, secrets, activation, backups or data loss. Each cell is the lowest
ladder position (in the worker's ladder in [Dispatch
arguments](#dispatch-arguments)) the dispatched model may hold:

| role \ complexity | simple | moderate | complex or security-adjacent |
| ----------------- | ------ | -------- | ---------------------------- |
| implement         | first  | middle   | last                         |
| review            | middle | last     | last, different vendor       |
| validate          | middle | middle   | middle                       |

"Different vendor" compares model vendors, not harnesses: the `pi` and
`opencode` ladders end in a Claude model, so against a Claude implementer only
the `codex` ladder's last entry qualifies. When the model the precedence
yields sits below the floor, dispatch the lowest available ladder entry that
meets it and record the mismatch (task, role, complexity, router pick, applied
model) in `plan` routing notes. If no available model on any ready worker
meets the floor, record that in routing notes and dispatch the highest
available entry; for review, say so in the review's evidence.

### Known-bad models

Models never dispatched, either by policy or because they failed
persistently across runs. They are excluded like `plan.unavailable_models`,
which holds this run's transient failures; dispatch or smoke-test a listed
model only when the user asks to retry it. Add an observed failure once the
same error class recurs in two batches, and remove it once a user-requested
smoke test passes. A policy ban changes only with the ladder's source.

| model                         | since             | basis                                                    |
| ----------------------------- | ----------------- | -------------------------------------------------------- |
| `system.ai.gpt-6-astra`       | 2026-11-23        | observed: 403 `BUDGET_EXCEEDED`, repeated across batches |
| Grok 4.7 (`grok-4-7` on `pi`) | date not recorded | policy ban; observed: server error on a review dispatch  |
| Fable 5.2                     | date not recorded | policy ban, reason not recorded                          |
| Gemini 3.8 Flash              | date not recorded | policy ban, reason not recorded                          |

### Model smoke test

Before the first dispatch to a harness/model pair in a batch, smoke-test it:
each ladder entry the batch may select for that worker, the precedence
fallback ID for its harness and, when no override is passed, the worker
default. A pair first needed later in the batch is tested before its first
dispatch; results stand on resume within the batch.

- Each test is a new session titled `smoke-<harness>-<n>` with `purpose`
  `explore` and `args.model` set (omitted for the default). It consumes a
  worker slot under a normal `worker:smoke-<harness>-<n>` claim and is
  collected and released like any child. Its task: "Run no tools. Reply with
  one line `model: <your model ID>`, then end your turn with exactly this
  block:" followed by
  `FACTORY-REPORT`, `role: explore`, `head: none`, `pr: none`,
  `checks: none`, `verdict: n/a`, `still-running: none`, `blockers: none`,
  `END-FACTORY-REPORT`, one per line.
- Classify an error by the existing rules first. Authentication or gateway
  signals are [sign-in or connectivity
  loss](failures.md#sign-in-or-connectivity-loss) and record no model
  unavailable; a 403 `BUDGET_EXCEEDED` is **Budget errors** (in
  [Collect, interrupt and resume](#collect-interrupt-and-resume)).
- **Pass**: the block parses with `factory_report.py`. **Fail**: an error
  specific to that model (model not found, invalid request for that model, a
  server error from it), or a turn whose reply lacks the block or the
  `model:` line after the normal collection steps.
- Record each result in `plan.model_smoke`, keyed `<harness>/<model id or
  default>`, as `{result, error, date}`; append each failed or
  budget-exhausted model to `plan.unavailable_models` for the run.
  `plan --data-file` merges shallowly, so each write carries the whole
  `model_smoke` and `unavailable_models` values.

## Long supervisor commands

`sys_os_shell` kills its command after a tool timeout of about 420 seconds
and returns no exit status. A covered command the supervisor runs ([Build
claim](build-claim.md)) and expects to take longer than about 7 minutes
(`task check`, `task check:linux`, an `x86_64-linux` check build, `task
validate:<host>`) runs in the `shell` terminal instead. Launch it with
`sys_terminal_launch` (`cwd` set to the task's worktree) and type the command
with its exit status written to a file. Give every invocation a fresh
absolute log path and use the same literal path in the command and in every
wait, so an exit file from an earlier run can never stand in for this one:

```sh
log=/tmp/sf-b<batch>/<issue>-check-<unix time>.log
if [ -e "$log.exit" ]; then echo "refusing: $log.exit exists" >&2
else timeout 3600 task check >"$log" 2>&1; rc=$?
  (set -C; echo "exit=$rc" >"$log.exit") || echo "refusing: $log.exit appeared" >&2; fi
```

Stay in the turn while it runs, as the Build claim's **Form** requires. Wait
on the exit file with bounded `sys_os_shell` calls, each under the tool
timeout (`timeout 400 sh -c 'until [ -s "$1" ]; do sleep 10; done' _
"$log.exit"`), and give the Build claim's **Status** update between waits.
The exit file's value is the command's real exit status; record it before
releasing `build`. A `refusing:` line in the terminal means the exit file is
not this run's, so the run counts as failed. A missing exit file means the command has not exited, so
`build` stays held. Commands that finish well inside the tool timeout stay
in `sys_os_shell`.

## Collect, interrupt and resume

Omnigent child completion may wake the parent with an inbox notice; collect
with `sys_read_inbox`. `sys_session_get_info(session_id=…)` exposes lifecycle
state and pending approval prompts; `sys_session_get_history(conversation_id=…)`
supplies recent output. Inspect those when a result is empty, unclear or
waiting, and retain the recorded handle so a supervisor restart can reconcile
the child. Do not infer that every harness forwards questions, supports human
takeover, or resumes the parent identically; verify the selected pair in the
first pilot.

An inbox entry marks the end of a child turn, not the outcome of its work.
Summaries can arrive truncated or as a single progress sentence while the full
report sits in the child's history; a child can also yield with work still
running (a monitor, or a covered command from an interrupted or noncompliant
run, which the factory skill's [Build claim](build-claim.md) forbids), then
finish a later turn without another notice.

Check for the FACTORY-REPORT block first, as the factory skill's [Collecting
the report](packets.md#collecting-the-report) describes: run
`factory_report.py` on the inbox entry or, when that is truncated, on the
child's last assistant message from `sys_session_get_history` (`tail_items=1`,
paged as this section describes). A parsed block is the turn's outcome; with
`still-running` other than `none` it is the **Work may still be active** case.
Inspect the **same recorded child** with both tools when:

- the block is still missing or unparsable after the one continuation that
  asked for it; or
- a resumed supervisor finds a recorded worker whose outcome is unresolved,
  including when its inbox is empty.

Read enough history to see the last complete assistant message. The defaults
(10 items, 2000 characters each) clip long reports; raise `tail_items` (at most
50) and `content_max_chars`. To page one long item, use `tail_items=1` and step
`content_offset_chars` until the ` [truncated]` suffix disappears, but first
confirm that the newest item is the report: it can be a tool result or a later
progress note, in which case read more items instead. Compare that output with the packet's completion criteria and required output, not with
the child's status alone: `idle` without a final report is still unresolved.

- **Outcome in history** (final report, PR head, explicit failure or
  blocker): record it in task `evidence`/`children`. Do not redispatch work
  the history shows was done. An outcome is not proof the child has stopped:
  a build, monitor or validator can still be running after a PR or failure is
  reported. Release the worker claim through the factory's normal
  collect-then-release path only after confirming both that
  `sys_session_get_info` no longer reports the child running and that no
  build, monitor or validator it launched is still active (per its report and
  history). If either is uncertain, keep the claim and treat it as the next
  case.
- **Work may still be active** (running build, monitor, validator or pending
  approval): record the child session ID, the outstanding work, where its
  result will appear and the resume condition. Keep the worker claim; the
  next completion notification or supervisor resume re-runs this check.
- **Still unclear:** treat it as possibly active and keep the claim. Continue
  the same child to ask for its final report rather than starting a new one.
  A `session_not_found` error or other runtime error from
  `sys_session_get_info` is this case, not evidence that the child stopped.
- **Silent idle:** the child is `idle`, the continuation asking for its
  report produced none, and the history check finds neither an outcome nor
  active work or a pending approval (a runtime error stays **Still
  unclear**). Record a routing failure against that harness/model in `plan`
  routing notes; a second silent idle on the same model in the run adds it
  to `plan.unavailable_models`. Release the claim by the **Outcome in
  history** rule; any redispatch then takes a fresh token and follows the
  precedence for a retry after a model failure.

This uses the existing resume path and completion notifications. Do not add a
polling loop, timer or scheduled task to watch the child.

Example (recovery): a child's turn was interrupted during its granted
`timeout 3600 task check`, and the inbox entry reads "Turn interrupted;
`task check` still running, log at `<path>`." History shows the check still
running and no PR. Record `children[implement-123]: {session: conv_…, state:
running, pending: "task check", result_at: "<path> and child history final
message", resume: "next completion notice or resume; re-read history"}`, keep
`worker:implement-123` and `build`, and continue independent work that needs
neither. When a later notice or resume shows the complete diff/check report
or published head SHA and PR URL, record it. Release `build` once the check
has exited, and `worker:implement-123` only once the child is no longer
running and its report and history show nothing it launched still active;
otherwise keep the claims and record what remains.

The packet's required output (see [packets.md](packets.md#packet-fields)) ends
every child turn with the FACTORY-REPORT block; its `still-running` field says
what is still running and where its result can be read. For a covered command
that is the recovery case above, not a permitted handoff.

Forward a genuine question to the human with the issue and resume condition.
Do not answer a child's protected-action approval on the user's behalf.
Where human takeover is available, ask the user to open the named child;
record the resulting decision/evidence back in the supervisor state.

Continue the same child by its session ID, reserving a worker slot again if
the earlier turn had stopped and released it. Use `sys_cancel_task` only with
the cancellation identifier documented/returned by that runtime. A request
to cancel is not proof of termination: some harnesses are best-effort. Keep
its reservation until runtime evidence confirms it has stopped. A boot
failure removes that worker from this run's roster rather than triggering
repeated dispatch to the same unavailable harness.

**Default handoff or denied commit, push or PR.** The child reports its diff
and checks, plus the denied command if any, and leaves its edits in the
worktree. To finish or fix implementation, continue the same child with
`sys_session_send(session_id=…, args=…)` (with `purpose`, e.g. `implement`),
under its worker claim: reuse the claim if the child still holds one (a
claim cannot be taken twice, and a second token would use a second slot), and
reserve a new token only if the earlier claim was released. Do not ask it to
retry the denied action.
If the remaining step is only commit/push/PR, the supervisor runs
`skills/software-factory/scripts/finish_child.py` from its own shell, as
[publishing.md](publishing.md#supervisor-publication) describes. A supervisor
without a shell reports the outstanding steps and the exact script command for
the human instead.

**Runner notes: activation denials.** A validator runs `task validate:<host>`
as its packet's **Expensive steps** command, under the `build` and
`validation` claims the supervisor holds (the factory skill's [Build
claim](build-claim.md)). A worker's own permission layer can refuse a command
the user's grant covers. The Claude Code auto-mode classifier can deny
`task --exit-code validate:hpp-1 -- --switch …` as a remote shell write or a
production deploy; the batch grant does not change its verdict, and rewording
the command or switching transport to get past it is not permitted. Record each
denial in `plan` runner notes (harness, the exact command, the category it
reported) and pass those notes to every later validator packet as its
pre-approval list. Do not dispatch an activation to a runner recorded as
denying it: hand the switch to the user through the factory skill's
[denied-activation handoff](validation.md#denied-activation) and let the
validator run only the stages its runner allows.

**Budget errors.** A model whose budget is exhausted fails the dispatch (or
the child's first turn) with a 403 whose body carries `BUDGET_EXCEEDED`, e.g.
`{"error_code": "BUDGET_EXCEEDED", …}`; permission errors look similar with a
different code. `sys_advise_models` does not know about the budget and may
keep recommending that model. Read it from the `sys_session_send` result or
`sys_session_get_history`, record the model unavailable for the run, and
redispatch on a model that worked earlier. This is a task failure, not a boot
failure. A 401 or 403 without `BUDGET_EXCEEDED` whose message concerns
authentication is a sign-in loss instead.

**Sign-in and gateway loss.** The factory skill's [Sign-in or connectivity
loss](failures.md#sign-in-or-connectivity-loss) rule applies when Omnigent
shows any of:

- `claude_sdk_auth_failed` (a 403 from the `claude_code` harness), or another
  401/403 whose body names authentication, in the `sys_session_send` result,
  a failed `sys_read_inbox` item, or the child's `sys_session_get_history`;
- a harness whose `configured_harnesses` value in `sys_session_get_info({})`
  is `needs-auth`;
- a refused or timed-out connection to the model gateway in those same
  places on two consecutive dispatches to one harness.

The remedy for an auth signal is to sign that harness in again on the bound
host through Omnigent; for a gateway timeout or refusal it is restoring the
VPN or network route. To re-check after the user reports it done, confirm
`configured_harnesses` reports the harness `true`, then send one bounded
dispatch to it before resuming the waiting tasks.

Completion wakes cover children, not arbitrary external events. If only a
human answer, hardware change or upstream release can unblock work, leave a
durable waiting state and an explicit resume instruction. This workflow does
not install timers, recurring tasks, change model providers or grant access.
