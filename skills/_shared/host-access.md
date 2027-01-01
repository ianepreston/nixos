# Reaching hosts and repos from an agent session

Shared by the skills in this directory. Read this before running commands
against a host or `origin`.

## The fleet

| Host | Role |
| --- | --- |
| `hpp-1` | **dev** server — `serverEnvironment = dev`, `dnix.ipreston.net`. Validate server-side changes here first. |
| `amos1` | **prod** server — the user-facing homelab. |
| `terra`, `luna` | workstations. |
| `behemoth` | pfSense router. Out-of-band; not a NixOS host. |
| `laconia` | Synology NAS. `ssh laconia` needs `-o RemoteCommand=none`. |
| `tests-server`, `tests-desktop` | quickemu VM targets (`taskfiles/vm.yaml`). |

`hostSpecs/<host>.nix` is the authority if this table and the repo disagree.

## Authorization

The **Authorization** section of [AGENTS.md](../../AGENTS.md) decides what
needs approval, including the `hpp-1` exception for `resolve-issue` and
`add-app` invocations. This file adds no rules and grants nothing beyond it.
Dev activation targets `hpp-1`; the fleet table above says which hosts are
production or workstations. For a disko change on a live host, the operator
runs `task bootstrap:reinstall` themselves, following the
[documented reinstall workflow](../../docs/agents/testing-and-bootstrap.md).

## Inspection workers (scouts)

A scout granted host inspection through the manifest's `inspect` section
reads this file as its procedure. It may query only a host that is listed in
`inspect.hosts`, allowed by repo authorization and named in its packet;
without all three, it runs no host command.

The scout's limits:

- **Production hosts use only the restricted account.** On `amos1` or any
  other production host, use only the `<host>-agent-observe` alias from
  **Read-only inspection with agent-observe**, never the administrator login,
  even over an open master. Anything the broker refuses or does not cover, or
  any case where the alias is unavailable, is a deferred query. The
  administrator SSH recipes over an operator-opened master remain available
  for `hpp-1`.
- **Read-only only.** No `sudo`, writes, restarts, activation, forwarding or
  secret reads, and no files or redirection created on the host.
- **No interactive authentication.** Every query has a timeout and bounded
  output, runs non-interactively, and starts no PIN or touch prompt. The
  conductor asks the operator before dispatch when access needs one; if
  access stays unavailable, the query is deferred and the scout continues
  with repo evidence.
- **Record the evidence.** For each host runtime claim, record the host, the
  exact command, the UTC time it ran, the query window and the deployed
  revision when available, saying when it differs from the researched SHA.
  Read declared configuration from the repo or its evaluator; the host
  supplies runtime state only. If a host is unreachable or unreadable, report
  it as an unreadable source and list the deferred query.
- **Keep excerpts small.** Host output reaches the scout's model provider and
  must be checked before it enters a public issue.

## Host access preflight

Identify the host, operation, and connection options each live step needs.
Check access before starting that step or a build that depends on it. Read-only
SSH needs a route to the effective host and port, a trusted host key, and usable
authentication. That can be an existing authenticated connection or credentials
that work in this runner. Some fleet identities use FIDO2 keys that require
a touch or PIN. Use the operator handoff below when authentication needs
interaction.

The probes need a recent OpenSSH client with `ForkAfterAuthentication` and
`SSH_ASKPASS_REQUIRE` support. An older client that rejects a probe option
fails immediately. The examples use GNU coreutils `timeout` on Linux and
macOS (`gtimeout` on some macOS installations). The repo's transport helper
specifically requires `timeout` on its PATH. Use a wall-clock deadline for
the whole unattended probe, including any proxy or key provider.
`ConnectTimeout` only covers connection establishment.

### Read-only inspection with agent-observe

On the workstations (`terra`, `luna`), prefer the `agent-observe` SSH aliases
for read-only server inspection. `hpp-1-agent-observe` and
`amos1-agent-observe` use a dedicated, passphraseless Ed25519 key from
`nix-secrets` that is authorized only for the host's `agent-observe` account,
so they need neither the administrator login (wheel with passwordless sudo,
where read-only is only a request to the model) nor a FIDO2 PIN or touch.

```sh
ssh hpp-1-agent-observe failed
ssh hpp-1-agent-observe 'status caddy.service'
ssh hpp-1-agent-observe 'logs nixos-upgrade.service --since 12h --lines 50'
ssh hpp-1-agent-observe 'history nixos-upgrade.service --since 24h --lines 100 --match error'
ssh hpp-1-agent-observe metrics <<< 'up{job="node"}'
ssh hpp-1-agent-observe system
```

The aliases come from each host's `myAgentObserve.manifest`, rendered by the
`agent-observe-client` home-manager module (`modules/system/agent-observe.nix`).
A host publishes a target only when it enables `myAgentObserve.enable`.

What each verb returns:

- `failed` — `systemctl list-units --state=failed --no-legend --no-pager`.
- `status <unit>` — `systemctl show` for the fixed property list `Id`,
  `Description`, `LoadState`, `ActiveState`, `SubState`, `Result`,
  `NRestarts`, `ExecMainStatus`, `ActiveEnterTimestamp` and
  `StateChangeTimestamp` (no command line or environment). Available for
  every unit, including withheld ones.
- `logs <unit> [--since <N>s|m|h|d] [--lines <N>]` — `journalctl
  --output=short-iso`; default last 1h / 200 lines, `--since` at most 7d,
  `--lines` at most 1000.
- `history <unit> [--since ...] [--lines <N>] [--match <word>...]` — a
  VictoriaLogs `/select/logsql/query` query built by the broker against the
  host's fixed loopback endpoint: `_time:<since>s unit:="<unit>"` (exact
  field match) plus an optional quoted literal phrase from the safe `--match`
  words. Default last 1h / 200 lines, `--since` at most the configured
  VictoriaLogs retention, `--lines` at most 1000. `--match` filters message
  text; results are NDJSON like the LogsQL recipe below.
- `metrics [--since <N>s|m|h|d] [--step <N>s|m|h|d]` — one PromQL query read
  from stdin (at most 8192 bytes), passed to the host's VictoriaMetrics
  `/api/v1/query_range`; default last 1h with 60s step, `--since` at most the
  configured VictoriaMetrics retention. Feed it with a here-string or pipe;
  the query never reaches the audit record.

`logs` and `history` require a full unit name ending in an allowed suffix
(`.service`, `.timer`, `.socket`, `.mount`, `.target`, `.path`,
`.automount`); bare names, `.slice` and `.scope` are refused.
- `system` — JSON with the `/run/current-system` store path, the generation
  from `/nix/var/nix/profiles/system`, uptime in seconds from
  `CLOCK_BOOTTIME`, and filesystem usage for `/`, `/nix`, `/var` and `/boot`
  (paths sharing a device are reported once).

`logs` and `history` refuse units in the host's `myAgentObserve.withheldUnits`
(SSH, Caddy access logs, authentication, databases, observability, agent/LLM
services, native apps and app containers whose logs can carry credentials,
client addresses or user content). `status`, `failed`, `metrics` and `system`
still work for those units. The account has no shell, TTY, forwarding, file
access, container, Nix or database access: sshd runs the broker client as both
its login shell and `ForceCommand`, and the broker runs only the fixed commands
above. Every allowed or denied request leaves one metadata-only record
(target, key fingerprint, verb, unit, result; never the query, literal or
output):

```sh
ssh hpp-1 'journalctl -t agent-observe --since today'
```

Keep the administrator SSH recipes below for deployments, restarts, file reads
and other operations outside this fixed read-only surface.

### Read-only SSH

Use the intended SSH alias or destination and the same user, port and
connection options as the planned operation. For example:

```sh
target=hpp-1
timeout -k 1s 5s ssh -G "$target" </dev/null
```

Inspect the effective hostname, user, port, jump/proxy, and identity/agent
locally. Before checking a master, compare the `controlpath` from `ssh -G`
with the expected socket path for that exact destination, user, and port.
Use the socket only if the path matches and is specific to that destination.

```sh
timeout -k 1s 5s ssh -o BatchMode=yes -O check "$target" </dev/null
```

The master check only shows that a socket is listening. A missing master
blocks tools that require one. Use the hostname probe to establish
reachability and verify the destination:

```sh
timeout -k 1s 15s env SSH_ASKPASS_REQUIRE=never \
  ssh -nT -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=yes \
    -o UpdateHostKeys=no -o AddKeysToAgent=no -o ClearAllForwardings=yes \
    -o PermitLocalCommand=no -o ForkAfterAuthentication=no -o ControlMaster=no \
    -o RemoteCommand=none "$target" hostname
```

For a NixOS host, require the returned name to match the intended host. The
probe can reuse the expected master or connect without one. For unattended
reads, carry forward the verified connection settings and use a deadline
appropriate to the query. Keep stdin available for commands that read a script.

### Deployment and operator handoff

Run `task ssh:preflight HOST=<host>` for the standard single-host deployment.
For custom options, a separate builder, or a local input override, run
`scripts/activate-nixos.sh --preflight` with the same target, SSH, build and
input options as the planned operation. The helper checks the effective
agent, Nix store transport, configured builders and target hostname with
bounded probes. A standard single-host deploy requires a usable master.
Bootstrap rebuild probes can continue in BatchMode after a missing-master
warning. Split-host deployments use fresh authentication for the separate
connections. Keep target and builder SSH options separate as described below.

Use the probe's result to identify what is missing (for example network access,
host trust, an effective agent, a usable master or interactive authentication).
Before starting an agent or asking the operator to open another, check
`SSH_AUTH_SOCK` and the systemd user agent socket at
`${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/ssh-agent`: when the socket exists but
`SSH_AUTH_SOCK` is unset or empty, export `SSH_AUTH_SOCK` to it (or run the
step with that assignment) rather than starting another agent.
Ask the operator to authenticate in their own terminal with the same
destination, user, port, and connection settings. When a tool requires a
master, set `target` in that terminal to the verified SSH destination. The
operator can then run this command with the expected host-specific
`ControlPath` (or supply that path with `-S`):

```sh
timeout --foreground -k 1s 60s ssh -o BatchMode=no -fMN "$target"
```

The operator completes the touch or PIN within the deadline. After successful
authentication, `-f` backgrounds the master so it stays available. When a
step needs fresh authentication, the operator runs it in their terminal if
the runner cannot authenticate unattended. The agent's part is the bounded
recheck from the runner, which must be able to access the same socket if one
is required.

An agent may start interactive authentication or a foreground master only
with the operator present, their explicit agreement, and a wall-clock
deadline. An unanswered touch or PIN at the deadline is a missing reply.
Stop and report the unmet prerequisite. A missing reply is never approval.

When access is unavailable, report the unmet prerequisite and the exact
operator step or check to run from a capable environment. Defer the dependent
live steps and continue independent work. Record those validations as
deferred until they run and produce evidence. A passing access probe confirms
transport prerequisites. Record build and behavioral results when those
checks run.

## Reading state off a host

Bound the window, count, then excerpt:

```sh
timeout -k 1s 30s ssh -nT -o BatchMode=yes -o ControlMaster=no "$target" \
  'journalctl -u <unit> --since "7 days ago" | grep -c "<pattern>"'
timeout -k 1s 30s ssh -nT -o BatchMode=yes -o ControlMaster=no "$target" \
  'journalctl -u <unit> --since "2026-09-18 16:40" --until "2026-09-18 17:00" -o short-iso'
```

Both server hosts run **VictoriaMetrics** on `127.0.0.1:8428` (**45 day
retention** — `retentionPeriod` in `modules/system/victoriametrics.nix`) and
**VictoriaLogs** on `127.0.0.1:9428` (**30 day retention** — the
`-retentionPeriod` extra option in `modules/system/victorialogs.nix`) —
loopback only, so the query has to run *on* the host. VictoriaLogs is the only
log history that outlives journald's ~4G cap, so it is what makes "has this
happened before?" answerable.

Take those two numbers from the modules, not from here, before resting an
argument on a window: this file said 15 days for both until 2026-09-20, which
understated what is actually answerable.

Two traps, each worth a wasted round:

1. **`ssh host -- curl ... 'promql'` does not work.** ssh joins argv into one
   string and the remote zsh re-parses it, so `(`, `{mode="idle"}` and `[2m]`
   get glob/brace-expanded — you get `zsh: no matches found` instead of JSON.
   Feed a script with this command. Single-quote the PromQL inside the script
   and pass it via `--data-urlencode "query=$q"`.

   ```sh
   timeout -k 1s 30s ssh -T -o BatchMode=yes -o ControlMaster=no "$target" bash -s < script.sh
   ```
2. **No `python3` on the server hosts.** Fetch raw JSON over ssh, parse locally.

LogSQL: `_time:30d "some phrase"` works, but adding
`_stream:{_SYSTEMD_UNIT="foo.service"}` silently returns nothing — filter on the
phrase instead. `/select/logsql/query` returns NDJSON with `_msg` before
`_time`, and `_msg` truncates at the first escaped quote, so grep both fields
and re-pair them. Timestamps are UTC; convert before comparing against a
local-time incident window.

## Deploying to a host

Use the repo helper, `scripts/activate-nixos.sh` (what `task deploy:<host>`,
`task rebuild[:<host>]` and `task bootstrap:rebuild` all call). Its bounded,
read-only preflight runs before building, including for `--action check` and
`bootstrap:rebuild`. It then builds, copies when needed, and activates through
**one** connection that runs
`scripts/_activate-nixos/activate.sh` as root. Before anything is copied, and
again on the target in the same process as `switch-to-configuration`, it
requires:

- the closure path to be exactly
  `/nix/store/<32-char hash>-nixos-system-<host>-<version>` (so
  `…-custom-nixos-system-hpp-1-…` and `…-nixos-system-hpp-1-lab-…` fail);
- the closure's own `etc/hostname` to equal `<host>` exactly — the real guard,
  since a hyphenated host makes the name alone ambiguous;
- on the target, `hostname` to equal `<host>`.

The target script prints two nonce-bearing sentinel lines; unless both come
back, the run fails even if ssh exited 0 (so an ssh that never fed it the script
cannot pass as success). The activation's own stdin is `/dev/null` and its
stdout goes to stderr, so it can neither swallow the script nor fuse its output
with a sentinel. No retries, no fallback host. The target `hostname` is checked
again after the copy (copy only needs the connection; the check runs in the same
process as the switch). Before activating, the target script also waits (up to 60s, no wait when
there is none) for the `nix-ssh` store-copy session to end, so the switch's user-unit reload
cannot race its teardown (#1076); if it never ends the run fails before activating and is
safe to retry. `task bootstrap:rebuild` always switches; use
the helper directly with the synced `--remote-flake` path and
`--action check|test|boot` for another action.

```sh
# from any checkout or worktree; nix-secrets comes from flake.lock by default.
# --local-secrets (bootstrap, VM and recovery drills only; routine secrets
# changes are pinned with `task secrets:publish`) uses NIX_SECRETS_PATH if set.
# Otherwise the helper looks beside the current checkout, then beside the
# primary checkout when run from a linked worktree.
scripts/activate-nixos.sh --host hpp-1 --dest hpp-1 --dry-run  # eval + print plan only
scripts/activate-nixos.sh --host hpp-1 --dest hpp-1 --preflight  # transport and identity probes only
scripts/activate-nixos.sh --host hpp-1 --dest hpp-1 --action check  # preflight, build, assert identity
scripts/activate-nixos.sh --host hpp-1 --dest hpp-1            # switch
```

Only the operator may decide to skip the probes with `--skip-preflight`
on the helper or `SKIP_PREFLIGHT=true` with deploy, rebuild, or bootstrap
rebuild tasks. A failed probe requires resolving or reporting the unmet
prerequisite. Never use either flag to get past a failed probe. Record an
operator-directed bypass as skipped preflight.

With `--local-secrets`, the preflight compares the checkout's HEAD with the
locked revision and reports uncommitted changes. A builder failure stops
the run before the build.

What each probe proves:

- **Agent.** `ssh-add -l` against the effective agent, with a deadline. The
  preflight reports the effective socket and its cases separately. When no
  effective agent resolves (for example `SSH_AUTH_SOCK` is unset or empty and
  `IdentityAgent` is unset or `SSH_AUTH_SOCK`), the message names
  `SSH_AUTH_SOCK` and the systemd user agent socket
  `${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/ssh-agent` and whether it exists;
  when it exists, export `SSH_AUTH_SOCK` to that socket rather than starting
  another agent. Check `SSH_AUTH_SOCK` and that socket before starting an
  agent or asking the operator to open another. A hang means the agent is
  unresponsive (look for a pending touch or PIN prompt). An empty identity
  list means no keys are loaded. A locked OpenSSH agent (`ssh-add -x`)
  normally reports an empty list too, so unlock it before loading keys again.
  In single-host mode, when the master check just passed, an empty agent or
  a missing effective agent socket is only a note: the master carries
  authentication, and an `sk` key's agent entry caches nothing
  (`modules/system/ssh.nix`), so an empty agent is the normal state between
  sessions (#1150). Without a verified master (the bootstrap warning path)
  and in split-host mode a missing socket or empty agent still fails. A hung
  or refusing agent fails in every mode. A signing or authentication failure
  in a later leg (`agent refused operation`, `Permission denied`) is reported
  per leg; when the agent was missing or empty under a verified master, that
  failure also names `SSH_AUTH_SOCK` and the expected socket path.
- **Store transport.** `nix store info` through Nix's own ssh, with BatchMode,
  strict host keys and a deadline. The plain probes' `PermitLocalCommand=no`
  is left out of this leg. Nix puts `NIX_SSHOPTS` first and appends its own
  `PermitLocalCommand=yes` and `LocalCommand=echo started`, and OpenSSH keeps
  the first value, so that option would break the handshake on a fresh
  connection after a successful authentication. A warm master hides this,
  because multiplexed sessions never run `LocalCommand`.
- **Builders.** A bounded `ssh … <builder> true` from the caller's context
  (your ssh config, agent and `known_hosts`), not the Nix daemon's, which
  makes the real distributed-build connection. A warm master for the builder
  satisfies the probe and can mask a host-key or authentication failure.
  A pass shows the builder is reachable from here. It does not prove the
  daemon can build there.

`task deploy:hpp-1` is the same thing (`LOCAL_SECRETS=true task deploy:hpp-1`
adds `--local-secrets`); `ACTION=check|test|boot` selects the action. Task passes host and action as explicit `shellQuote`d arguments, never
`env:` (an inherited `ACTIVATE_HOST` would override it), and the helper
validates host, action, user, port and destination.

SSH options are per host and explicit. The helper discards an inherited
`NIX_SSHOPTS`; a separate `--build-host` gets only `--build-ssh-opt`s while the
target gets only `--target-ssh-opt`s (the closure is pulled from the build host,
then pushed to the target, as two single-host commands). With a build host,
every connection to either host (including the `nix copy` transports) is forced
to `-oControlMaster=no -oControlPath=none -oProxyJump=none -oProxyCommand=none`,
ahead of any option you pass, regardless of the effective SSH configuration.
In split-host mode every leg authenticates afresh (nothing is shared,
whether or not Nix starts a private master for a copy), so a hardware key
needs a touch per leg. Single-host mode instead reuses your pre-opened master:
the closure is copied over the `ssh://` store (one plain `ssh` per
command, picking up the effective `ControlPath`) with only
`-oControlMaster=no` added, never `ControlPath=none`. That is the path that
works with no touch (#1039), so `ssh-ng://` is not used there. Whether
`ssh-ng://` reuses a pre-opened master depends on the Nix version and store
options. Upstream Nix 2.24-2.34 starts its own master on a private `-S`
socket, which bypasses yours, only when the store's `max-connections` is
above 1. At the default of 1, each store connection is a plain `ssh` that
honours `NIX_SSHOPTS` and the configured `ControlPath`. Check the Nix source
for the version in use before relying on either behaviour. When `ssh -O check`
with the same options finds no master, Nix opens a fresh connection and waits
for its fixed `-oLocalCommand=echo started` handshake. A failed touch or that
handshake shows as `failed to start SSH connection` (or `... SSH master
connection` when Nix owns a master). A jump host is a separate ssh client that never sees those
options, so with `--build-host` an explicit `-J`/`-oProxyJump` is rejected and
configuration-supplied jumps and proxies are disabled. Single-host mode
accepts `-J`/`-oProxyJump`. Every target ssh also passes `-T`, so a
`RequestTTY force` in client config cannot merge stderr into the activation
transcript (`-t`/`-tt`/`RequestTTY` are not allowlisted).

Each `--*-ssh-opt` is one whitespace-free token from an allowlist of connection
settings: `-oKey=value` for `ForwardAgent`, `ControlPath`, `ControlMaster`,
`ControlPersist`, `IdentityFile`, `ProxyJump` and similar, plus `-iFILE`,
`-JJUMP`, `-4`, `-6`, `-A`, `-C`, `-q`, `-v`. Anything that changes what runs,
where stdin goes, or which config/socket is used (`-n`, `-N`, `-f`, `-W`, `-O`,
`-S`, `-F`, `-l`, `RemoteCommand`, `ProxyCommand`, `User`, …) is rejected. Use
`--port` and `--user` rather than `-p`/`-l`. The helper opens plain `ssh`
connections, so (single-host only) an existing master from the effective SSH
configuration is reused for both the closure copy and activation. To pin the
verified socket, pass `--target-ssh-opt="-oControlPath=$control_path"` and
`--target-ssh-opt=-oControlMaster=no`, where `control_path` is the absolute
path for that destination. Do not share that option across hosts.

### Validating a dev host in one command

`task validate:<host>` (`scripts/validate-host.py`) runs the whole live
validation sequence through this helper: inputs (source SHA, locked
nix-secrets rev, overrides, expected closure from `--dry-run`), `--preflight`,
a read-only pre-change read (running closure, generation, failed units as the
baseline, next `nixos-upgrade` run), `--action check`, then with `-- --switch`
the switch, post-switch checks (expected closure running, no failed unit that
is new or changed state since the baseline, `is-system-running` = running or,
with only tolerated pre-existing failures, degraded; each `--probe` command
exits 0 on the target) and an optional `--observe <duration>` window. The
stage decides on one clock that keeps counting while the runner sleeps:
`CLOCK_BOOTTIME` on Linux, `CLOCK_MONOTONIC_RAW` on macOS. `time.monotonic`
is not used because it stops during sleep. If that clock is unavailable, or
a read of it fails mid-stage, the wall clock (`time.time`) is used for the
rest of the stage and recorded as `clock: wall` (`clock_fallback: true` when
the switch happened mid-stage). The wall clock also counts sleep, but a clock
step (NTP or manual) moves it too, so on that fallback a forward step can
fail a run and a backward step can hide a late check. The clock is read once
at each check's start and end. A check that starts more than
`max(interval, 2s)` (interval capped by the window) after it was due fails
the stage before it runs: the host went unsampled, for example because a
laptop slept. A slow check only pushes the schedule.

Two trade-offs come with using a single clock. First, the guarantee is that
no check starts more than the tolerance after its due time, not that every
suspend is detected: a suspend during a wait is absorbed by the time still
left before the due time, so one slightly longer than the tolerance can pass.
Second, an awake scheduling delay reads the same as a suspend, so a delay of
more than the tolerance (2s minimum) during a wait fails closed, which is the
intended direction. A suspend entirely inside one check is not detected; it
shows up only as a long check (`max_check_s`, `slow_check`). A wait can end
up to 1s after a resume.

The `observe` record (evidence schema `nixos-validate-host/3`) carries
wall-clock `started_at`/`finished_at`, sampled at the first and last clock
reads. `wall_step` is set only when the last sample is earlier than the first;
`finished_at` is then clamped to `started_at`. A backward step that still ends
after the start is not flagged. The record also carries `elapsed_s`,
`max_gap_s`, `max_late_s`, `tolerance_s`, `max_check_s`, the
`slow_check`/`cadence_warning` flags, and `failed_check`. A check counts in
`iterations`, `max_gap_s` and `cadence_warning` from its start; `failed_check`
names one that raised before it finished.

A unit
already failing before the run is tolerated but reported as a warning and in
the evidence's `failed_units`; `-- --require-clean` fails on any failed unit
or a non-running system instead (already at pre-state, before check or
switch). Each stage logs to its own file under
`$XDG_STATE_HOME/nixos-validate/<host>/` and the run ends with one JSON
evidence record whose path it prints. It only accepts hosts whose hostSpec has
`validationTarget = true` and `serverEnvironment = "dev"` (today only
`hpp-1`; `tests-server`, unmarked and unknown hosts are refused before any
ssh), has no option that skips the helper's checks, and stops at the first failure with no retry,
rollback or kill; a switch past its deadline is left running and reported as
unknown (exit 3). A failed or empty required host read, an ssh that fails or
drops, and a failing probe (run under `pipefail`) each stop the stage with no
further connection. The record stores probes only as index, short sha256 id
and exit code, scrubs `$HOME`, URL userinfo, query strings and token-like
strings from messages and input values, and records the effective
`--local-secrets` checkout (home-relative path, HEAD, dirty counts). A run
directory inside any Git repository is refused. Go Task reports a failed
command as exit 201; run `task --exit-code validate:<host> -- …` (or `-x`) to
get the driver's own status (checked with go-task 3.48.0). Arguments go after
`--`:

```sh
task -x validate:hpp-1                   # check only
task -x validate:hpp-1 -- --switch --observe 3m \
  --probe 'systemctl is-active caddy.service'
```

`system.autoUpgrade` is the one accepted exception: it activates without the
helper, but it only ever activates the local host from `main`, so there is no
remote target and no cross-host identity risk.

Do not call `nixos-rebuild --target-host` or `switch-to-configuration` by hand:
that bypasses the assertions (a test fails if any Taskfile does).

A closure copy waiting on authentication can show a live `ESTAB` socket
and transfer ~0 bytes. During read-only diagnosis from a verified connection,
inspect the target:

```sh
timeout -k 1s 15s ssh -nT -o BatchMode=yes -o ControlMaster=no "$target" \
  'ps -eo pid,etime,args | grep -E "[s]shd-session|[n]ix-store --serve"'
```

A stuck session sits in `[priv]` (pre-auth) with no `nix-store --serve`.

If an activation errors or the target stops answering, stop and report. Do not
retry or re-run the activation: first establish which host received the command
and what state it is in.

Don't pipe a deploy into `tail`/`head` — it hides the exit status and a failed
deploy reads as success. Check `PIPESTATUS`, or don't pipe.

## Git against origin

Inspect the effective fetch and push URLs with `git remote get-url origin`
and `git remote get-url --push origin`. Check `gh auth status --hostname
github.com` before relying on the GitHub CLI or its credential helper. Use the
configured remote when its transport and credentials work. Bound unattended
Git operations with a wall-clock deadline. Disable Git prompts and use SSH
BatchMode in case a rewrite selects SSH. With the standard OpenSSH client:

```sh
timeout -k 1s 15s env GIT_TERMINAL_PROMPT=0 SSH_ASKPASS_REQUIRE=never \
  GIT_SSH_COMMAND='ssh -o BatchMode=yes' git ls-remote origin HEAD </dev/null
```

Carry forward any custom SSH options the remote requires. Use the operator's
terminal if authentication needs a touch or PIN. A read probe can establish
fetch access. Confirm publication after a push using the remote SHA.

On a workstation (anything importing the `yubikey` module), the user's ssh
offers github.com only the operator's FIDO keys
([yubikey.nix](../../modules/hardware/yubikey.nix), #1227). An unattended
call cannot supply the PIN or touch, so a BatchMode github.com connection
works only by riding a live master. This covers `git fetch`/`push` through
the `insteadOf` rewrite and the user-level nix-secrets fetches behind
`task secrets:*` and `nix flake lock`. Check first:

```sh
timeout -k 1s 5s ssh -o BatchMode=yes -O check git@github.com </dev/null
```

With no master, the call fails with `Permission denied (publickey)` and
leaves nothing behind. Ask the operator to open one with the master command
under "Deployment and operator handoff", with `target=git@github.com`, then
recheck. Never work around it by offering the host's `~/.ssh/id_ed25519`
explicitly. That key is the read-only nix-secrets deploy key. A master
opened with it authenticates every later push in the session as that key,
and those pushes fail with "marked as read only".

### HTTPS fallback

The flake's [Git config](../../modules/system/_hm-core/git.nix) installs a
global `url."git@github.com:ianepreston/".insteadOf` rule for
`https://github.com/ianepreston/`. It can send an explicit HTTPS URL over
SSH. `insteadOf` applies to fetch and push. For push, a matching
`pushInsteadOf` can override it. A configured remote with an explicit
`pushurl` ignores `pushInsteadOf`. `-c url.<base>.insteadOf=<junk>` adds
another value to the multi-valued setting, so the existing rewrite still applies.

Before fetching or pushing to an explicit HTTPS URL, check its effective
URL and the applicable push rules using the same configuration as the transfer:

```sh
https_url=https://github.com/ianepreston/nixos.git
timeout -k 1s 5s git ls-remote --get-url "$https_url" </dev/null
timeout -k 1s 5s git config --show-origin --get-regexp '^url\..*\.pushinsteadof$' </dev/null
```

Require the first command to return the intended HTTPS URL. Before pushing,
also confirm no `pushInsteadOf` prefix matches that URL. Exit 1 from the
config query with no output means no such rules are set.

If a confirmed global rewrite is the blocker and HTTPS is authorized, set
`GIT_CONFIG_GLOBAL=/dev/null` only on the individual URL checks and transfer
for this fallback. Repeat the checks before transferring. Carry forward any
settings the transfer needs, including the effective `core.hooksPath` for a
push if suppression would change it. Read it with
`git config --get core.hooksPath` before suppression and pass
`-c core.hooksPath="$hooks_path"` to Git when set. Keep local and system
configuration in effect. If the effective URL cannot be verified or required
hooks or credentials cannot be preserved, use a capable operator terminal.

Once those checks confirm HTTPS, run the needed operation with the checked
configuration. Fetch can use anonymous HTTPS. For push, this example uses
an authenticated GitHub CLI and `branch` set to the task branch:

```sh
timeout -k 1s 120s env GIT_TERMINAL_PROMPT=0 SSH_ASKPASS_REQUIRE=never \
  GIT_SSH_COMMAND='ssh -o BatchMode=yes' \
  git fetch "$https_url" refs/heads/main:refs/remotes/origin/main </dev/null
timeout -k 1s 120s env GIT_TERMINAL_PROMPT=0 SSH_ASKPASS_REQUIRE=never \
  GIT_SSH_COMMAND='ssh -o BatchMode=yes' \
  git -c credential.helper= -c credential.helper='!gh auth git-credential' \
  push "$https_url" "HEAD:refs/heads/$branch" </dev/null
```

Keep tokens out of URLs and command arguments.

Commit normally with the configured identity and installed hooks. A failed
push citing email privacy needs a commit created with the configured public
identity. Changing push flags cannot change the author already in the commit.

Verify the remote SHA even if no local tracking ref was updated:

```sh
gh api repos/ianepreston/nixos/branches/<branch> --jq .commit.sha
```
