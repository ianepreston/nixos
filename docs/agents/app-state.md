# App state, backups, and recovery

## `myAppState`: preservation + backup from one declaration

`myAppState.<app>` in the owning module renders the preservation entry, the
restic path (unless `backup = false`), and the `expectedPreservedDirs` guard in
`modules/profiles/server-apps.nix`. There is no profile edit to make.

`backup` is also the one owner of what restic leaves out of the state
directory and of how recovery restores around it. `backup = false` is
shorthand for `backup.enable = false`. Since recovery restores with restic's
`--delete`, an exclusion must say what happens to the excluded live data;
evaluation fails otherwise:

```nix
myAppState.jellyfin = {
  stateDir = "/var/lib/jellyfin";
  backup = {
    exclude = [ "metadata" ]; # rendered into restic's exclude list
    restoreSubset = [ "data" "config" "plugins" "root" ]; # restore around it
  };
};
myAppState.paperless-ngx.backup = {
  exclude = [ "llm_index" ];
  restoreDeletesExcluded = true; # a whole restore removes it; the app rebuilds it
};
```

Don't add `services.restic.backups.server.exclude` for one app's state: a
literal exclude under a restored path fails the recovery assertions.
Cross-app container globs stay in `modules/system/server-backups.nix`.

## Two state checks, and what each catches

Both run only where preservation is enabled (the server hosts).

- **`expectedPreservedDirs`** (`modules/profiles/server-apps.nix`) is derived
  from `myAppState`, so it catches a *declared* directory that was later
  dropped from `preservation.preserveAt` (a `mkForce`, a filter). It cannot see
  state nobody declared.
- **`myAppStateAudit`** (`modules/system/app-state.nix`, path rules in
  `modules/system/_app-state/state-directory-audit.nix`) is the independent
  check (#1024). It reads every enabled unit's systemd `StateDirectory=` and
  fails eval naming `<unit>: <dir>` for any directory nothing preserved covers.
  - Parsing follows systemd: within one assignment, spaces and tabs separate
    entries; entries accumulate across assignments (a list renders one
    assignment per element); an empty `StateDirectory=` assignment clears
    earlier ones; `:<symlink>` suffixes are dropped.
  - Unsupported syntax fails eval with the unit and value named rather than
    being guessed at: quoting, `%` specifiers (`%N`, `%i`, ...), backslash
    escapes, a newline inside a value (NixOS writes it verbatim, which ends
    the assignment; use a list instead), and absolute or `..` paths.
  - Directories become `/var/lib/<dir>`, or `/var/lib/private/<dir>` when
    `DynamicUser` is true; the `/var/lib/<dir>` symlink is not storage.
    `DynamicUser=` accepts systemd's boolean spellings case-insensitively,
    with surrounding whitespace stripped, and the last assignment wins. An
    empty or unparsable `DynamicUser=` assignment fails eval, since systemd
    rejects it too.
  - Coverage counts what preservation actually preserves: every
    `preserveAt.*.directories` and `preserveAt.*.users.*.directories` entry
    except `how = "_intermediate"` ones, which only create a parent. An entry
    covers itself and its descendants on a path-component boundary:
    `/var/lib/foo` covers `/var/lib/foo/bar`, not `/var/lib/foobar`.

The audit only sees `StateDirectory=` declared through `systemd.services`. It
does not see state an app writes elsewhere, `CacheDirectory=`, bind mounts, or
directories set only in an upstream unit file shipped via `systemd.packages`;
those still depend on the owner declaring `myAppState`.

### Fixing an audit failure

Preserve it: declare `myAppState.<app>` in the owning module (with
`dynamicUser = true` and the private path for a DynamicUser unit). That also
backs it up unless `backup = false`, which is for state that must survive
reboots but not host loss, such as queued jobs, journal cursors and DHCP
leases.

Or, if the owner decides the state may be lost on every reboot, declare an
exemption **beside the service**, never in a central list:

```nix
myAppStateAudit.exemptions.<owner> = {
  unit = "<unit>.service";
  directories = [ "/var/lib/<dir>" ]; # exactly as the audit names it
  disposition = "disposable";
  reason = "Why losing this on every reboot is fine.";
};
```

`disposition = "pending"` is time-boxed audit debt, not an enduring
exemption. Use it only while the preserve-or-discard decision for an
uncovered directory is open. Every pending entry requires:

- `issue`: the positive GitHub issue number tracking the decision; eval
  fails when a pending exemption leaves it null;
- an accountable owner: the exemption key is declared beside the service in
  the owning module and carries no personal data; and
- `reason`: the review deadline and exit condition for the decision.

With a linked issue, a pending entry passes eval and prints a warning on
every build naming the owner, issue and reason. Find declarations with
`rg -n 'myAppStateAudit.exemptions' modules`: `disposable` entries record a
durable owner decision, while `pending` entries are short-lived audit debt
that must not become an enduring exemption.

Gate an exemption on the evaluated unit, the way the audit sees it
(`lib.mkIf (config.systemd.services.<unit>.enable or false)`), not on the
options that usually produce the unit, or turning the unit off another way
leaves a stale exemption.

Gate a `myAppState` declaration with its `enable` option when its unit can be
disabled, so it leaves no preservation entry. What it may gate on depends on
`backup`:

- Backed-up state (the default) must gate on a value that does not read
  `systemd.services`, for example `enable = config.services.<app>.enable`. The
  restic module defines its units from the backed-up paths, so a gate that
  reads any unit fails the whole host's eval with infinite recursion.
- Only `backup = false` state may gate on the evaluated unit
  (`enable = config.systemd.services.<unit>.enable or false`).

`checks.x86_64-linux.state-directory-audit-hosts` exercises the evaluated-unit
gates of the dhcpcd exemption and NetworkManager state on hpp-1. Eval also
fails on an exemption with an empty `reason`, a pending entry without
`issue`, one that names a directory that unit no longer leaves uncovered
(renamed, removed or already preserved), and when two owners claim the same
unit and directory, so exemptions cannot outlive or duplicate what they
excuse.

`nix build .#checks.x86_64-linux.state-directory-audit --no-link` runs the
synthetic compositions and `.#checks.x86_64-linux.state-directory-audit-hosts`
the host gate cases (both in `modules/flake/checks-state-directory-audit.nix`).

## Recovery metadata: declare it beside the app

`scripts/recovery.sh` and `scripts/_recovery/remote.sh` hold the generic
restore mechanics behind the `task recovery:*` entry points in
`taskfiles/recovery.yaml`; app modules contribute `myRecovery.apps.<app>`.
`task recovery:app APP=<app> HOST=<host>` evaluates the generated manifest,
and `recovery:all` runs enabled entries sorted by their `order`. Don't add a
Taskfile registry entry or an aggregate list. An app that is preserved and
backed up but has no `myRecovery.apps` entry is restorable only by hand.
`task maintenance:pg-collation-fix` reads the same manifest. A `kind =
"postgres"` entry's `units` are the writers it stops before reindexing the
entry's `database`, so list every unit that writes to it. An entry with no
local writer units declares `units = [ ]`; the script stops and starts no
local units for it. Remote `tofu` clients are writers the script cannot stop,
so do not run `tofu` during a repair.

Restore paths derive from the state owner. `stateRefs` has no default, so
every entry names what it restores:

- `{ kind = "native"; name = "<app>"; }` restores `myAppState.<app>.stateDir`,
  or only its `backup.restoreSubset`.
- `{ kind = "container"; name = "<app>"; }` restores the minimal roots of
  `myContainerApp.<app>.stateDirs` (children of a listed parent are dropped).
- `stateRefs = [ ];` for a database-only app (miniflux) with no on-disk state.

`paths` is only for extra data no state declaration owns. Evaluation fails,
naming the fix, on a reference that resolves to nothing or to state that is
not backed up, on one state claimed by two entries, on an explicit path that
duplicates or overlaps a derived one or another owner's state, and on the
SQLite staging root in `paths`.

Every entry must also satisfy the restore invariant written above
`appProblems` in `modules/system/recovery.nix`, checked against everything
the template passes to `restic restore --delete` (derived paths, subset,
`paths`, SQLite staging, the postgres dump directory) and every restic
exclusion line (each list element split into the lines restic's exclude
file holds):

- every exclusion line, restore path and policy subpath is printable ASCII
  (bytes 0x20-0x7E, checked against an explicit allowlist): restic trims
  with Go's `strings.TrimSpace`, which also strips Unicode spaces such as
  U+00A0, so no non-ASCII byte is accepted anywhere;
- every exclusion line is one restic uses verbatim: no `$` (environment
  expansion), `.` or `..` components, `//`, trailing `/`, surrounding
  whitespace, control characters or `#` comments, since recovery does not
  emulate restic's trimming, expansion and path cleaning;
- each restore path is a literal path (no restic pattern syntax `*?[\$`,
  whitespace, `.` or `..`) inside a restic backup path; policy subpaths are
  held to the same rule;
- a `volume` entry restores at least one path, since no `--include` means
  the whole snapshot;
- no exclusion may match a restore path or an ancestor of one;
- an exclusion that may match below a restore path needs its owner's
  acknowledgement: the referenced state's `restoreDeletesExcluded`, or
  `myRecovery.deletableExcludes` (the shared container cache globs in
  `server-backups.nix`).

Pattern exclusions are matched conservatively: any pattern syntax in a
component matches every name. `nix eval` of `myRecovery.manifest` fails on
the same assertions, and on any backup-policy assertion of a state it
references, since it skips system assertions.

| Shape                                              | `kind`       | Metadata to declare                                                                                                                                                                |
| -------------------------------------------------- | ------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Container, no postgres                             | `"volume"`   | `units = [ "podman-<app>.service" ]`; container `stateRefs`                                                                                                                        |
| Container + `myPostgresApp.<app>`                  | `"postgres"` | Container unit, `database` from `myPostgresApp.<app>.connection.database`, container `stateRefs`                                                                                   |
| Container + shared MariaDB                         | `"mariadb"`  | Container unit, `database` naming the database on the shared instance, container `stateRefs`                                                                                      |
| Native + `myPostgresApp.<app>`                     | `"postgres"` | Every consumer service, `database` from `myPostgresApp.<app>.connection.database`, native `stateRefs` (or `[ ]` when database-only)                                                |
| Native + `mySqliteQuiesce.apps.<app>`              | `"sqlite"`   | Unit and native `stateRefs`. The staging directory and staged-to-live swaps come from `mySqliteQuiesce.apps.<app>.stagingDir` / `.staged`; `sqliteOwner = "@env@"` is the default |
| Native, no postgres or quiesce                     | `"volume"`   | Unit and native `stateRefs`                                                                                                                                                        |
| Timer-driven oneshot container (e.g. spierscraper) | `"volume"`   | Empty `units` and container `stateRefs`                                                                                                                                            |

`checks.<system>.recovery-contract` (`modules/flake/checks-recovery.nix`,
cases in `modules/flake/_recovery-contract/cases.nix`) covers the derivation,
every rejection above (each surface with wildcard, ancestor and staging
variants), and a `--delete` model showing jellyfin's excluded
artwork survives a subset restore while paperless' index is removed only
because its policy says so.

For apps with an HTTP endpoint, set `health.url` so the dispatcher fails a
botched restore. Override the default 200 / 30 retries / 2 s only when needed
(jellyfin uses 60 retries for its longer warm-up).

Every listed unit must reach `inactive` after `systemctl stop`; anything else,
`failed` included, aborts the restore (#1017). If a clean stop leaves the
unit `failed`, fix it in the app module: let the stop signal reach the app,
and declare its clean-stop exit code. For a container that is
`myContainerApp.<app>.capabilities` and `.cleanStopExitStatus`; bookorbit
(#1122) needs `KILL` for its root tini and accepts 143.

## `restartUnits` goes on the template, not the secret

When an app declares its own `sops.templates."<app>.env"` (not threaded
through `myAuthentik.oidcApps`), put `restartUnits` on the **template only**.
sops-nix re-renders the template whenever any referenced placeholder changes,
so one declaration covers every rotation; splitting it across secret and
template invites drift.

Exceptions:

- Aggregators (`myPostgresApp`, `myAuthentik.oidcApps`) already attach
  `restartUnits` to the secrets they own — leave those.
- A secret consumed directly (`config.sops.secrets.<k>.path` in an
  `ExecStart`, oneshot, or config-file reference) has no template, so the
  trigger goes on the secret (e.g. `grafana/bootstrap_password`, read via
  `$__file{}` from grafana.ini).

`pinchflat.nix` still has it on both; converge to template-only on a drive-by.

## Startup ordering

`EnvironmentFile=` and `restartUnits` add no ordering against sops. Units
listed in `myPostgresApp.<app>.consumerService` or
`myAuthentik.oidcApps.<app>.appRestartUnit` inherit an edge from the
aggregator; any other unit that reads a sops file at startup races it (#580).
Declare the edge on the unit itself:

```nix
systemd.services.<svc> = {
  after = [ "sops-install-secrets.service" ];
  wants = [ "sops-install-secrets.service" ];
};
```

When adding or pinning a module, check *every* generated unit that reads the
file (`systemctl show <unit> -p After`), not just the ones you listed.
