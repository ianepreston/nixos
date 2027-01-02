# PostgreSQL collation version mismatches

The shared cluster's databases use the glibc locale provider
(`en_CA.UTF-8`). Each database records the glibc collation version it was
created or last refreshed under (`pg_database.datcollversion`). A nixpkgs
update that bumps glibc can change how text sorts, and every database then
carries a stale version. Text b-tree indexes built under the old order can
then return wrong results or let duplicates past a unique constraint.

## Symptoms

- On every connection, PostgreSQL logs `WARNING: database "<db>" has a
  collation version mismatch`, with a DETAIL naming the recorded and actual
  versions.
- Apps that check for it say so: BookOrbit logs
  `[database.collation] … stored="…" actual="…"` and shows an admin
  warning in its UI.

A glibc bump changes every database in the cluster at once, so expect the
whole cluster to be affected, not just the app that reported it.

## Check

```sh
task maintenance:pg-collation-fix HOST=hpp-1 CHECK=true
```

This lists each mismatched database with its recorded and actual versions and
the units that write to it. `UNDECLARED` marks a database that no
`myRecovery.apps` entry declares. That is usually one a retired app left
behind. It gets repaired like the rest, but consider dropping it separately.
A declared entry with no local writer units shows `no local writer units`; it
still gets repaired with nothing stopped. `template0` records no version and
is never touched.

## Fix

Run on the dev host first, check its apps, then prod:

```sh
task maintenance:pg-collation-fix HOST=hpp-1
task maintenance:pg-collation-fix HOST=amos1
```

The script (`scripts/pg-collation-fix.sh`) handles one database at a time:

1. It stops the database's writer units, taken from the host's
   `myRecovery.apps` entries with `kind = "postgres"`. PostgreSQL keeps
   running.
2. It runs `pg_dump -Fc` into `/var/backup/postgresql/collation-fix-<date>/`,
   then reads the dump back with `pg_restore --list`.
3. It runs `REINDEX DATABASE`, then `ALTER DATABASE … REFRESH COLLATION
   VERSION`, then checks from a fresh connection that the versions match.
4. It starts the units again.

Databases no app declares go first, since they have no units to stop. Declared
entries then run in reverse recovery `order`, so providers that other apps
need at startup, such as the IdP, restart last. A declared database with no
local writer units (such as an OpenTofu state database, which only
workstations write to) stops and starts no local units. Remote `tofu` clients
are writers the script cannot stop, so do not run `tofu` during a repair. Each
app is down for seconds; the whole cluster takes a few minutes. While the IdP
is down, SSO logins fail.

Never run `REFRESH COLLATION VERSION` without the reindex. It clears the
warning and leaves the misordered indexes in place.

If any step fails, the run stops. That database's units stay stopped and its
dump stays in place. Fix the cause and run the task again: databases already
repaired no longer show as mismatched, so it carries on where it stopped. A
run with nothing to fix changes nothing.

After the run, check app health: `systemctl --failed` should be empty and
each app's health URL should respond. Then delete the dump directory. The
nightly `postgresqlBackup` dumps and restic snapshots remain the long-term
copies.

## Why not pin glibc or use the C locale

Pinning glibc would hold back every package in the closure. Switching the
cluster to a provider without versioned collation (`C`, or the builtin
provider) changes how text sorts for every app, and needs a dump and restore
into a new cluster. A reindex after each glibc bump is cheaper.
