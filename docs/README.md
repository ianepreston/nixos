# Documentation index

Each kind of documentation has one home. Before writing something down, find
its kind below and put it there; link to it from anywhere else instead of
restating it.

| Kind | Home | Holds |
| ---- | ---- | ----- |
| Onboarding | [`README.md`](../README.md) | what this repo is, hosts, layout, the module and server-app patterns, the Task entry points, links onward |
| Extension guidance | [`docs/server-apps.md`](server-apps.md) | conventions an app module follows (runtime, networking, NFS UIDs, volumes, secrets) |
| Option contracts | [`docs/reference/options.md`](reference/options.md) | **generated** reference for the `my*` options the server configuration declares: type, default, description, declaring file. Covers the server configuration plus `myLlamaCpp` and `myLlmMetrics`; plus `myBambuddy` and the home-manager `myPi`/`myOpenCode`/`myVibes`/`myAgentMcp` (see [Option reference scope](#option-reference-scope)) |
| Operations | [`docs/runbooks/`](runbooks/) | operator procedures: restore, upgrades, bootstrap, activation, per-subsystem setup and their rationale |
| Agent constraints | [`docs/agents/`](agents/), indexed from [`AGENTS.md`](../AGENTS.md) | rules agents must follow; short, imperative, linking to runbooks for procedure |
| Agent workflows | [`skills/`](../skills/) | canonical multi-step workflows (`add-app`, `resolve-issue`, …); adapters under `.claude/` and `.agents/` only point at them |
| App operational notes | `modules/<tier>/_<app>/README.md` beside the module | one app's current wiring constraints and why-nots (e.g. [`_valheim`](../modules/apps/_valheim/README.md), [`_llama-cpp`](../modules/system/_llama-cpp/README.md)); see [comments-and-docs.md](agents/comments-and-docs.md) |

## Ownership rules

- **One authoritative location per procedure.** A runbook owns its commands.
  README, agent guides and skills link to the runbook section instead of
  copying the steps, so a change is made once.
- **Option facts come from declarations.** An option's type, default and
  description live in its `mkOption` beside the code that renders it. The
  option reference is generated from those declarations by
  `task docs:options`; do not edit it by hand, and do not copy field
  definitions into prose. Prose explains *when* and *why* to use an option and
  links to the reference for *what* it accepts.
- **Agent guides state constraints, not tutorials.** Keep `AGENTS.md` short;
  put topic rules in `docs/agents/` and leave procedures to the runbooks.
  `CLAUDE.md` stays a one-line import of `AGENTS.md`.
- **App-specific operational notes stay with the app.** A constraint that
  explains one module's odd wiring goes in that module's `_<app>/README.md`,
  not in a runbook and not atop the `.nix` file. Write present-tense why-nots;
  do not narrate finished incidents (see [comments-and-docs.md](agents/comments-and-docs.md)).

## Runbooks

| Runbook | Covers |
| ------- | ------ |
| [Backups and restore](runbooks/backup-restore.md) | backup layout, catastrophic rebuild, per-app restore recipes, cross-host recovery testing |
| [PostgreSQL major-version upgrades](runbooks/postgresql-upgrade.md) | `pg_upgrade` procedure and rollback |
| [PostgreSQL collation mismatches](runbooks/postgresql-collation.md) | reindex after a glibc bump: `task maintenance:pg-collation-fix` |
| [Activating a host](runbooks/activation.md) | what `scripts/activate-nixos.sh` asserts, preflight probes, SSH multiplexing |
| [Bootstrapping a new host](runbooks/bootstrap.md) | nixos-anywhere install, secrets setup, reinstall, VM testing |
| [Recovering from a sops decryption failure](runbooks/sops-recovery.md) | re-running decryption and role-password units |
| [Fetch hashes](runbooks/fetch-hashes.md) | why CI regenerates fixed-output hashes |
| [Authentik (SSO)](runbooks/authentik-sso.md) | blueprints, adding an OIDC app, forward-auth |
| [Jellyfin](runbooks/jellyfin.md) | LDAP authentication via authentik, hardware transcoding |
| [Home Assistant](runbooks/home-assistant.md) | native deployment, adding devices, declarative vs stateful config |
| [Local LLM inference](runbooks/local-llm.md) | llama.cpp and Basalt hosts, sizing, routing, coding agents |
| [Paperless lookup for agent sessions](runbooks/paperless-lookup.md) | `paperless-lookup` CLI, the read-only reader account and token, moving to prod |
| [Vault-scoped MCP servers](runbooks/vault-scoped-mcp.md) | `myAgentMcp` server declarations, per-client vault files, runtime credentials, Wealthfolio read-only PAT |
| [Vault search (QMD)](runbooks/vault-search.md) | keyword and semantic search over the Obsidian vault on terra, refresh, GPU use |
| [UPS monitoring (NUT)](runbooks/ups-nut.md) | topology, pfSense NUT setup, the self-heal watchdog, the `debug_min` driver setting, manual repair |
| [Coding sandboxes](coding-sandbox.md) | the sandboxed coding-agent runtime |

## Checks

`task check` (via `scripts/flake-checks.sh`; see
[flake checks](agents/testing-and-bootstrap.md#flake-checks-task-check-and-ci))
keeps this layout honest:

- the `doc-links` pre-commit hook fails on a relative Markdown link whose file
  or `#heading` does not exist, so moving a section breaks the build until its
  inbound links follow it;
- the `options-reference` flake check fails when
  `docs/reference/options.md` differs from what the declarations generate.
  Regenerate with `task docs:options` and commit the result;
- the `option-refs` pre-commit hook fails on a `my*` option path in Markdown
  or a Taskfile that the option reference does not document, so renaming an
  option breaks the build until the prose naming it follows
  ([architecture guards](agents/architecture-guards.md)).

## Option reference scope

`docs/reference/options.md` is generated from the declarations of two
fixtures, each with its own classify-every-option guard, so it never needs a
secret, a live host or a heavy package:

- the `tests-server` module set plus the `llama-cpp`, `llm-metrics` and
  `bambuddy` modules the server profiles do not import (the NixOS surfaces,
  including `myBambuddy`), and the declaration-only `github-runner-options`
  for `myGithubRunner` (the runner module itself is live on import);
- a stub home-manager user with `vibes` (which imports `pi` and `opencode`)
  and `agent-mcp`, for the home-manager `myPi`, `myOpenCode`, `myVibes` and
  `myAgentMcp`.

A new top-level `my*` option in any of them fails evaluation until it is
classified in a group in `modules/flake/options-reference.nix`.
