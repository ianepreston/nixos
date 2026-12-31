# Testing, bootstrap, and disk-layout changes

## Disko changes need a reinstall, never `task deploy`

Disko-managed subvolumes/partitions only appear at install time, when
nixos-anywhere runs disko. `task deploy:<host>` does an in-place
`nixos-rebuild switch`, which still adds the `fileSystems.*` entries disko
generates; systemd then tries to mount paths that don't exist,
`local-fs.target` fails, dependent units (sshd among them) cascade, and the
host goes dark until a console rollback. Rollback doesn't always clear the
runtime job queue, so a second deploy afterwards can re-trigger it.

Any change touching `modules/hosts/_<host>-disks.nix` goes through
`task bootstrap:reinstall HOST=<host> DEST=<ip>` (or `bootstrap:new`), with
`IMPERMANENT=true` if preservation is involved. That flag seeds the SSH host
key into `/persist/etc/ssh/`; without it sshd can't load a host key after the
first rollback (preservation bind-mounts an empty file) and the host comes up
unreachable.

Reinstalling **hpp-1** without `SSH_HOST_KEY_FILE` gives it a new host key, and
`hostKey` in `modules/system/nix-cache.nix` has to follow. Otherwise
amos1/terra/luna quietly stop substituting from it and go back to building
everything locally. Adding a new cache consumer means adding its
`ssh/ed25519` public key to `consumerKeys` in the same file. The client's
assertion names the fix.

## Flake checks: `task check` and CI

`scripts/flake-checks.sh` is the one implementation of flake-validation
orchestration (#1021). `task check` runs its `local` preset; the CI
`check.yml` stages call its individual modes. The workflow keeps scheduling,
the fork guard, runner selection and the split between the public `lint` job
and the deploy-key jobs. The driver decides what to evaluate and build, in
what order, and reports what it did not run; output-shape validation is nix's
own (`nix flake check`), not re-implemented. It needs `nix`, `bash` and `jq` on
`PATH` (the NixOS runner and ubuntu-latest have all three; on a Mac `jq` comes
from the home-manager profile or Homebrew).

To prove an organization-only change preserves rendered configurations, run
`task compare:configs BASE=origin/main -- --expect-same-all` (or assert selected
names with `--expect-same amos1 hpp-1`). This evaluates base/head drvPaths one
at a time, without building. The comparison pins `nix.registry.self.to` because
[the base profile](../../modules/profiles/base.nix) embeds the flake source in
registry JSON and `NIX_PATH`; otherwise even a comment changes every NixOS
toplevel. All configuration kinds pin only an existing `self` registry via
`extendModules`, leaving configurations without one unpinned; Darwin also skips
the pin when `nix.enable` is false. The summary names each configuration and
revision side evaluated unpinned. Differences are informational unless
asserted; evaluation failures and added/removed configurations always fail.
`--flake REF` selects a different head; `BASE` resolves in its local repository,
or in the script's checkout for a remote head. Merge/rebase worktrees are refused.
Keep the head tree unchanged throughout the run. Blueprint refactors have a
semantic comparison: `task authentik:compare-blueprints BASE=origin/main HOST=<host>`
(see [authentik.md](authentik.md)).

Modes:

| Mode | Does | CI job |
| --- | --- | --- |
| `lock` | `nix flake metadata --no-update-lock-file`; a stale lock fails, nothing re-locks | `flake-check` |
| `eval-configs [--exclude-config H]` | drvPath of every `nixosConfigurations`/`darwinConfigurations` toplevel and `homeConfigurations` activationPackage, discovered and evaluated one at a time; `--exclude-config` skips `nixosConfigurations.H` (reported DEFERRED; an unknown name fails) | `flake-check` (excludes the four `build` matrix hosts, which their `build <host>` jobs evaluate) |
| `eval-outputs` | `nix flake check --no-build --all-systems`: nix's own derivation, overlay, module, app and system-name checks for every system, evaluated but not built | local only |
| `lint --system S` | builds `checks.S.pre-commit^*`, the git-hooks.nix hooks | `lint` |
| `build-checks --system S [--exclude N] [--shard I/N] [--list]` | evaluates each selected `checks.S.<name>.drvPath` in a separate sequential `nix eval` process, then builds the collected `<drv>^*` paths in one `nix build --keep-going` invocation; `--shard` keeps every N-th check left after `--exclude` (round-robin in name order, so shards 1..N cover each check exactly once); `--list` prints the selection and builds nothing | `checks-shard` matrix (`--exclude pre-commit --shard I/3`), gated by the `checks` aggregate |

The CI checks run as shards (`checks-shard`, one job per `--shard`) because
nearly all of their time is evaluation and each shard evaluates its checks
sequentially; eval-heavy checks are therefore one derivation per case
(`registry-conflicts-<case>`, `download-contracts-<case>`), so a failure names
its case and the cases spread across shards. The required check
`build Linux flake checks` is the `checks` job, which passes only when every
shard succeeded, so resharding needs no branch-protection change. `task check`
and `task check:linux` take no `--shard` and still build every check. Separate
evaluation processes bound the evaluator peak by the heaviest single check.
An evaluation failure is reported against that check alone; the other checks'
derivations still build together, including through a declared remote builder.
On a combined build failure, Nix emits no usable per-check results, so the
driver retries each successfully evaluated check by drv path without evaluating
it again. The run remains failed if the combined failure does not recur during
those retries.

`eval-outputs` stays out of CI: its parallel evaluation is what raced on
concurrent `addToStore` on the Linux runner (see `check.yml`), which is why CI
evaluates configurations sequentially. Locally it is the evaluation the old
`nix flake check --all-systems` gate ran, minus the native builds that `lint`
and `build-checks` run separately.

The `[self-hosted, nixos]` jobs run on a pool of ephemeral runners on hpp-1,
sized by `myGithubRunner.instances` in `modules/hosts/hpp-1.nix` (#1307). Each
is its own unit (`github-runner-hpp-1`, `github-runner-hpp-1-2`, ...), user and
registration, capped by the resource guard in `modules/system/github-runner.nix`,
and `GithubRunnerDown` fires per instance. Jobs from one run, and from
concurrent runs, therefore execute side by side against the same nix daemon
and store.

hpp-1 has no remote `builders`, so every derivation a CI job builds runs
locally, in `nix-daemon.service`'s cgroup rather than the runner unit's. With
more than one runner, the same guard therefore also sets `CPUWeight = 50` on
`nix-daemon`, which no Nix client can override: under contention a dev service
(weight 100) gets twice the share of the whole daemon cgroup, all its builds
together. `cores` and `max-jobs` stay at their defaults. Two threads per build
cost about 9% on the CI critical path (80.6 min of the build job's 120-minute
budget), without improving app latency; `max-jobs` bounds one `nix build`, not
the daemon, so it cannot cap several runners together. The measurements are in
the daemon guard note in `modules/system/github-runner.nix`.

That store stays warm across hpp-1's weekly `nix-gc` because each successful
`build <host>` job records its toplevel as a new generation of the profile
`$CI_PROFILE_DIR/ci-<host>` (#1349). Each runner unit exports `CI_PROFILE_DIR`,
its own directory `/nix/var/nix/profiles/per-user/<runner user>` (declared in
`modules/system/github-runner.nix`, writable through the unit's
`ProtectSystem = "strict"` and nothing else), so one host's history is spread
across the instances' profiles. Profiles under `/nix/var/nix/profiles` are GC
roots. A `nix-gc` run (`--delete-older-than 30d`,
`modules/system/nix-maintenance.nix`) deletes a generation only if it is older
than 30 days, is not the profile's current one and is not the newest one older
than 30 days. That is no age cap: a generation survives until the profile's
next one is also older than 30 days, however long that takes, and the current
one survives indefinitely. An unchanged expensive package therefore stays in
the store while any generation the rule keeps still contains it. Successive generations share
almost every path: a run whose packages are unchanged adds only the per-commit
paths (the flake source, about 5 MiB, plus at most ~1.3 MiB of toplevel, `etc`
and unit files per host). The real cost is package churn: a lock bump or an
abandoned branch's changed packages stay at least 30 days, and longer in a
profile whose later generations are sparse.

Inspect every runner instance's CI profiles as the operator, without sudo:

```sh
ssh hpp-1 'for d in /nix/var/nix/profiles/per-user/github-runner*; do
  for p in "$d"/ci-*; do
    case "$p" in *-link) continue;; esac; [ -L "$p" ] || continue
    printf "== %s (current: %s)\n" "$p" "$(readlink "$p")"
    find "$d" -maxdepth 1 -type l -name "${p##*/}-*-link" \
      -printf "%f  %TY-%Tm-%TdT%TH:%TM%Tz  %l\n" | sort -k1,1V
  done
done'
```

This read-only listing shows generation numbers in the link names, link dates
and store paths, oldest generation first within each profile; the header names
its current generation. Do not use `nix-env --list-generations` here: it takes
the profile's write lock, which requires the runner user or root.

The directory persists across ephemeral jobs, and a job can leave any files
there. Tmpfiles ages inactive non-`ci-*` entries out after about 30 days;
a `ci-*`-named stray still persists and can root store paths indefinitely.
This is disk hygiene, not a trust boundary; see the
[CI closure roots note](../../modules/system/github-runner.nix) for why that
costs disk but not trust. On a runner without `CI_PROFILE_DIR` the step warns
and roots nothing; with it set, a failed write fails the job.

Rules the driver enforces:

- **One flake identity**: every stage passes the `--flake` reference to nix
  verbatim (git metadata, `?dir=` and all). Without `--flake` the driver uses
  the checkout that holds it, resolved with every step checked; if that
  cannot be established it refuses (exit 2) rather than check another
  directory.
- **All outputs**: every build requests `^*`, as `nix flake check` did,
  locally and in CI (a superset of CI's former default-output builds).
- **Required sets**: each of the three configuration kinds must exist and have
  at least one usable name, and a system selected for `build-checks` must
  have at least one check left after `--exclude`.
- **Names**: every attribute name, including the deferred listing, goes
  through one validator. It is decoded from JSON without rewriting and must
  contain no escape and match `[A-Za-z0-9_][A-Za-z0-9_+.-]*` as a whole
  string; anything else (empty, trailing newline, spaces, quotes, non-ASCII)
  fails, reported JSON-escaped, and the whole list it came from is then not
  used (`NOT-RUN`): no partial list is ever evaluated, built or deferred.
- **Exit status**: a result is recorded only after the exit status of every
  command producing it (nix, jq, cat) was checked; output is never trusted on
  its own. Lists live in bash arrays filled from those checked commands, never
  in temporary files, so no unchecked write or read can truncate one. A failed
  item fails the run (exit 1) but the rest of its stage still runs, so one run
  reports every failure.

**Platform policy.** `lint` and `build-checks` default to this machine's
`nix config show system`; `extra-platforms` also count as native. Any other
system is refused (exit 2) unless `--remote-builder` is given *and* a
successful `nix config show builders` declares a machine for that system with
at least one build slot. The `builders` value is read as Nix's own parser
does: per line, `#` to end of line is a comment first, then `;` separates
entries, `@FILE` includes are expanded. Only a genuinely nonexistent file
(ENOENT) is skipped, as Nix does; every other error refuses, because Nix fails
on it too: a path beneath a regular file, an unsearchable parent directory, an
unreadable file, a directory or a symlink loop. A dangling symlink is refused
too, which is stricter than Nix. Zero-slot and malformed entries are ignored. That is all it verifies: Nix chooses the
machine per build, reachability is not probed, and an output already in the
store or a substituter is not rebuilt, so a pass shows the check's output
exists, not that the builder ran it.

**On a Mac**, `task check` runs locally: the lock check, every configuration
evaluation (including the Linux hosts, which evaluate fine on Darwin),
`nix flake check --no-build --all-systems`, `checks.aarch64-darwin.pre-commit`
and every other `aarch64-darwin` check. It builds no Linux derivation:

- the **x86_64-linux** checks (VM tests, Linux-only runtime suites) are
  evaluated and listed as `DEFERRED`; build them with `task check:linux`
  (delegated to the remote builder declared in `/etc/nix/machines`, here
  `terra`) or leave them to the CI `checks-shard` jobs. One check:
  `nix build .#checks.x86_64-linux.<name> --no-link`;
- the **aarch64-linux** and **x86_64-darwin** checks are evaluated and stay
  `DEFERRED`: no local task or CI job builds them.

When `nix flake check --no-build` fails, every non-native system is reported
`NOT-RUN` (a failure), never `DEFERRED`. Host toplevel builds stay out of
`task check`; use `task build HOST=<host>`.

## Host inventory

Task wrappers that need a default set of hosts, or a host's ssh user, read
`flake.lib.hostInventory` (`lib/hostInventory.nix`) instead of keeping their
own list. Building it evaluates no configuration and contacts no host: it
reads hostSpecs, the *names* of the flake's configurations and typed
external-target contributions.

- `hosts.<name>`: every hostSpecs host, with `configurationKind` (`nixos`,
  `darwin`, `home`, or null without a configuration), `username`, and whether
  it is in each default list.
- `buildAll`: `task build-all`'s targets, the hostSpecs that set
  `buildAllOrder`, lowest first. Only a `nixosConfiguration` may set it.
- `sshAudit`: `task ssh:verify-keys`'s default `HOSTS`, the hostSpecs that
  set `sshAuditOrder` plus `myHostInventory.externalSshTargets` (machines
  outside the flake, declared beside their ssh client block in
  `modules/system/ssh-homelan.nix` and `modules/system/ssh.nix`), all in one
  `sshAuditOrder` sequence. A hostSpec host may not also be an external target.

Membership is opt-in per host: a new configuration (a test VM, the installer,
a retired machine) joins no default list until its hostSpec sets the order
field, and a shared order, an ineligible host or a bad name fails evaluation
naming the fix. An explicit `HOSTS` still replaces the SSH default.

`task recovery:*` defaults `TARGET_USER` to `hosts.<host>.username` of the
target's flake host: `MANIFEST_HOST`, which defaults to `HOST`, never `DEST`
(an IP or a forwarded VM port). A name the inventory does not list as a
NixOS host stops the run before any connection; pass `TARGET_USER` or
`MANIFEST_HOST`. An explicit `TARGET_USER` always wins. The
`recovery:test:full` drill reads tests-server's username the same way and
keeps its VM transport (`127.0.0.1`, `SSH_PORT`). `checks.host-inventory`
holds the contract and its negative fixtures.

## Local VM sandbox (`task vm:*`)

`taskfiles/vm.yaml` drives one quickemu VM at a time under `~/vms/nixos-vm/`,
with an SSH host key (and matching age identity) preserved across
`vm:down`/`vm:up`.

- `task vm:up` — boot on the installer ISO (rebuilds `latest.iso` only if
  absent or `FORCE_ISO=true`).
- `task vm:sops-authorize [HOST=<flake-host>]` — per session: regenerates
  `../nix-secrets/.sops.yaml` with the VM's age key (`tests-vm`) added to
  every sops file `HOST` (default `tests-server`) reads, and rekeys those
  files. The edit stays uncommitted, and `vm:install` builds it with the
  default `LOCAL_SECRETS=true`. No test VM is a committed recipient (#510),
  so never publish it: the `sops-policy` flake check fails on a committed VM
  grant.
- `task vm:sops-revoke` — regenerates to the committed policy and rekeys,
  taking every VM grant out. `recovery:test:full` runs it on exit.
- `task vm:install HOST=<flake-host>` — `bootstrap:reinstall` against the VM
  reusing the persistent key. HOST must be on the allow-list (`tests-server`,
  `tests-desktop`); real hosts' disk layouts won't boot under quickemu.
- `task vm:down` — kill quickemu, delete the qcow2, keep the host key.
- `task vm:reset HOST=<flake-host>` — `down` → `up` → `install`.

To add a VM-compatible flake host, add it to the `case` allow-list in
`vm.yaml`'s `install` task and import `modules/hosts/_vm-disks.nix`.

## `LOCAL_SECRETS`

`task bootstrap:{install,reinstall,new,rebuild}` and `task vm:install` take
`LOCAL_SECRETS=true|false` (default `true`). True builds with the local
nix-secrets checkout, picking up uncommitted edits; false uses `flake.lock`.
Use false only to test against published secrets. Local bootstrap pre-builds,
`bootstrap:secrets`, `bootstrap:sync` and `LOCAL_SECRETS=true task hashes` use
the nix-secrets checkout `scripts/secrets-dir.sh` resolves, including from a
linked worktree (see [checkout selection](secrets.md#which-checkout)).
`bootstrap:sync` copies the current NixOS checkout to `~/src/nixos/` and that
secrets checkout to `~/src/nix-secrets/` on the target; `bootstrap:rebuild`
uses this target layout.

`vm:sops-authorize` and `vm:sops-revoke` use `../nix-secrets` beside the
checkout they run from, not `SECRETS_DIR`, so run those tasks from the primary
checkout with an up-to-date sibling. When installing the VM from another
checkout, select that same secrets checkout through the resolver.

That default exists for the cases a published pin cannot serve: first-time
bootstrap (the new host's recipients are not published yet, and the target
may lack credentials for the private input), disposable VM authorization, and
recovery drills that need unpublished sops recipient changes. Fast-forward the
resolved checkout first: a checkout behind the lock breaks every secret on the
target. After a bootstrap, push the host's keys (committed by
`bootstrap:secrets`) and pin them with `task secrets:publish`, so routine
rebuilds use the lock.

Routine `task deploy:<host>`, `task rebuild[:<host>]` and `task hashes` are the
opposite: they default to `flake.lock` (the revision `task build` and CI use;
auto-upgrade reads the lock from the GitHub flake, which can differ from your
local checkout). To test unpublished secrets on a real host, publish them on a
`nix-secrets` branch and deploy the resulting pin
([secrets.md](secrets.md#workflow-for-a-change-that-needs-new-or-updated-secrets)).
`LOCAL_SECRETS=true task deploy:<host>` still opts into the local checkout,
for the explicit cases above only.

For deployment access checks and operator handoff, see the
[host access preflight](../../skills/_shared/host-access.md#host-access-preflight).
