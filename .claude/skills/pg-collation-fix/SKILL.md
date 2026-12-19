---
name: pg-collation-fix
description: Repair PostgreSQL collation version mismatches on the server hosts after a glibc bump — check every database in the shared cluster, reindex and refresh on hpp-1 first, verify the apps, then prod with approval. Use when a host or app reports "collation version mismatch" (PostgreSQL WARNING, BookOrbit's database.collation warning) or when asked to fix or check postgres collation versions ("bookorbit warns about collation on amos1", "/pg-collation-fix").
---

@../../../skills/pg-collation-fix/SKILL.md
