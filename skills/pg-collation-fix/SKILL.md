---
name: pg-collation-fix
description: Repair PostgreSQL collation version mismatches on the server hosts after a glibc bump — check every database in the shared cluster, reindex and refresh on hpp-1 first, verify the apps, then prod with approval. Use when a host or app reports "collation version mismatch" (PostgreSQL WARNING, BookOrbit's database.collation warning) or when asked to fix or check postgres collation versions ("bookorbit warns about collation on amos1", "/pg-collation-fix").
---

# Fix PostgreSQL collation version mismatches

[docs/runbooks/postgresql-collation.md](../../docs/runbooks/postgresql-collation.md)
holds the procedure, the commands and why it is safe. This skill orders the
steps and the approvals around them.

**Read `skills/_shared/host-access.md` first.** It covers fleet roles, SSH
masters and the read-only probe. Approvals come from the **Authorization**
section of `AGENTS.md`.

## 1. Check both server hosts

A glibc bump arrives with a nixpkgs update on every host, so check them all
even when only one host or one app reported it:

```sh
task maintenance:pg-collation-fix HOST=hpp-1 CHECK=true
task maintenance:pg-collation-fix HOST=amos1 CHECK=true
```

This is read-only and needs no approval. Report what it finds: the mismatched
databases, the version change, and any `UNDECLARED` database.

## 2. Get approval

The fix stops and restarts app units and rewrites indexes, which is a live
mutation. Name the hosts and the downtime (seconds per app, a few minutes in
all, SSO down while the IdP restarts). Ask for approval for each host. An
approval for the dev host does not cover prod unless the user says so.

## 3. Fix hpp-1, then verify

Run the task without `CHECK`. Then confirm the apps are healthy before you go
on: `systemctl --failed` is empty, the units the run restarted are active
with `NRestarts=0`, the reporting app's health URL answers, and
`journalctl --since -5min -p err` shows nothing new beyond the apps' normal
startup noise.

If the run stops partway, it leaves that database's units stopped on purpose.
Report the error and stop. Never restart the units by hand, and never run
`REFRESH COLLATION VERSION` without the reindex.

## 4. Fix prod

Only with the approval from step 2, run the task for amos1 and repeat the
step 3 checks there.

## 5. Report

Report the databases fixed on each host and the result of the health checks.
Give the dump directory to delete. List `UNDECLARED` databases as candidates
to drop. Dropping one is a separate destructive action that needs its own
approval.
