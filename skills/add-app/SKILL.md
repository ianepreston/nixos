---
name: add-app
description: Add a new self-hosted server app to ianepreston/nixos end to end — choose native module vs upstream flake vs container, write modules/apps/<app>.nix, wire caddy, postgres, SSO, secrets, state/backup, recovery, observability and homepage, then validate on hpp-1. Use only on an explicit request to add, deploy or set up a new app/service ("add wallabag", "set up bookorbit on hpp-1", "/add-app <name>"); asking about or exploring an app ("what is bookorbit", "would wallabag fit?") is research-and-report, not this workflow.
---

# Add an app

Argument: the app name (and optionally an upstream URL). Validate on **hpp-1**
(dev) before anything reaches amos1 (prod).

What needs approval is set by the **Authorization** section of `AGENTS.md`.
A user's explicit request to add, deploy or set up the app authorizes this
workflow, including the `hpp-1` deploy and non-destructive validation there;
an agent dispatched by a supervisor holds only what its packet grants.
Exploring or asking about an app is research and a report: no module, commit
or live switch.

## 1. Choose the packaging

Read [docs/agents/app-packaging.md](../../docs/agents/app-packaging.md) and
decide, in order: nixpkgs `services.<app>` → upstream flake NixOS module →
container. Check stable and unstable versions with the commands there. When
the guide's order settles the choice, follow it and note why in the hand-off.
When it leaves a genuine trade-off open (for example a container despite a
usable module, or a new flake input with a real maintenance cost), **tell the
user what you found and ask**.

## 2. Plan the integration

List what the app needs, then copy the closest existing module as a template:

| Need                        | Surface                                    | Template                         |
| --------------------------- | ------------------------------------------ | -------------------------------- |
| Native + postgres + OIDC    | `myPostgresApp`, `myAuthentik.oidcApps`    | `modules/apps/tandoor.nix`       |
| Multi-unit native app       | list every unit in `appRestartUnit`        | `modules/apps/paperless-ngx.nix` |
| Authentik-gated, own API key | `myAuthentik.forwardAuthApps` + `bypassAuthPaths` | `modules/apps/radarr.nix`  |
| Authentik-gated static site | `myAuthentik.forwardAuthApps` + `static`   | `modules/apps/acb.nix`           |
| NFS media access            | run as `server-${env}:servers`             | `modules/apps/jellyfin.nix`      |
| Upstream flake module       | flake input, `myPostgresApp`               | `modules/apps/sparkyfitness.nix` |

Read the surfaces' docs as you touch them:
[authentik.md](../../docs/agents/authentik.md),
[app-state.md](../../docs/agents/app-state.md),
[architecture.md](../../docs/agents/architecture.md).

## 3. Secrets

`task secrets:*` (creating and publishing) is ask-first under `AGENTS.md`
**Authorization**, even though the app needs it. If a user grant or the packet
already covers those exact operations, proceed under it. Otherwise list the
secrets and key names, ask, and defer the dependent deploy until approved.
Once covered, follow [docs/agents/secrets.md](../../docs/agents/secrets.md): `task secrets:oidc`,
`task secrets:dbpw`, `task secrets:secret` as needed, with the standard key
names. Before a deploy that needs them, publish them on a `nix-secrets` branch
with `task secrets:publish`, which pins the input to that commit; restore the
`main` pin with `task secrets:pin-main` before the PR (the secrets.md workflow).

## 4. Write `modules/apps/<app>.nix`

Everything the app owns lives in this one file, with scripts that meet rule
5's extraction threshold in
[architecture.md](../../docs/agents/architecture.md) in a private
`modules/apps/_<app>/` read with `builtins.readFile`. Walk that guide's
[anti-pattern checklist](../../docs/agents/architecture.md#anti-pattern-checklist)
over the module as well. Checklist:

- [ ] Service / container, with any sops env via
      `sops.templates."<app>.env"` — `restartUnits` on the template only
- [ ] Container networking through published contracts: host services at
      `myContainerNetwork.default.hostAlias` or a producer's
      `myServiceEndpoints.<name>.containerUrl`, proxy trust or DB access from
      `myContainerNetwork.default.subnet`. Never restate a CIDR, interface,
      host alias or service port; the contract publishes Podman's default
      network and doesn't authorize pinning or recreating it
      ([architecture.md](../../docs/agents/architecture.md#cross-cutting-option-surfaces))
- [ ] Choose the gate, then declare the route once
      ([route ownership](../../docs/agents/authentik.md)). If Authentik gates
      the edge, write only `myAuthentik.forwardAuthApps.<app>` (`radarr.nix`,
      `acb.nix`). If the app logs users in itself, or the host is
      deliberately anonymous, write `myCaddy.apps.<app>` (`miniflux.nix`,
      `jellyfin.nix`, gatus's `status`). Declare the backend with the typed
      fields ([server-apps.md](../../docs/server-apps.md)); raw `routeConfig`
      only for routing they can't express (`sparkyfitness.nix`)
- [ ] Integration through `myServiceEndpoints`: publish what another module
      reaches (`url` + `unit`, `containerUrl` if containers can reach it,
      `publicUrl` from this app's own `myCaddy.apps.<app>.host` if others
      link to it), and read other apps the same way: their endpoint's
      host/container/public view and readiness `unit`, never a copied port,
      URL or unit name. The contract is host-local; a cross-host fact needs a
      fleet-level one
      ([architecture.md](../../docs/agents/architecture.md) rule 4)
- [ ] Local LLM access through the gateway: read the backend's
      `myLlmGateway.routes.<host>` (route `url`, its `aliases` and their
      context) and `myLlmGateway.credential` (the key's sops file and key),
      never a typed `llm*.<serverDomain>` URL. LLM front doors come from
      `myLlmGateway.backends`, never a hand-written `forwardAuthApps` entry
      ([local LLM runbook](../../docs/runbooks/local-llm.md#fronting-a-workstation-from-a-server))
- [ ] `myPostgresApp.<app>` ([field reference](../../docs/reference/options.md#mypostgresapp)):
      `auth = "password"` for TCP (the app's env template reads the password
      as `config.sops.placeholder.${pg.secretName}`), or `auth = "peer"` for
      the Unix socket when the service runs as a user named `dbName` (no
      secret). Declare extensions, `roleAttributes`, `schemas` and
      `secondaryRoles` there, never in an app-owned SQL oneshot, and read the
      database, user, host, port, socket and readiness units from
      `connection` instead of restating them. List every unit that opens a
      connection in `consumerService`; the app still owns its own ordering on
      `connection.readinessUnits` and its env template's `restartUnits`
- [ ] For an OIDC app, `myAuthentik.oidcApps.<app>` under the route's name
      with typed `slug`, `displayName`, `authentikGroup`, `clientType` /
      `publicClient`, `grantTypes`, `propertyMappings`, `emailVerified` and
      `redirectUris`; read the published `issuerUrl` / `discoveryUrl` /
      `jwksUrl` / `logoutUrl` (and shared `authorizeUrl` / `tokenUrl` /
      `userInfoUrl`) instead of constructing `/application/o/...` paths. Set
      `emailVerified = true` when the app rejects or mis-links unverified
      emails: it generates the app's `scope-<name>-email` mapping and requires
      exactly one `propertyMappings` entry with `managed = "email"`. Add
      `extraEntries` YAML sequences only for other custom scope mappings or
      `state: absent` migration records, keeping their custom tags and
      ordering intact. Optional homepage tile via the entry's `homepage`
      attr, or `myHomepage.tiles` for a direct non-OIDC route; its optional
      `widget` block is checked against the closed, typed key set of
      `myHomepage.tiles.<name>.widget` (unknown or mistyped keys fail
      evaluation), and any API key is a `{{HOMEPAGE_VAR_<NAME>}}` reference
      backed by a `myRuntimeCredentials.readers.<NAME>` entry, never a literal
      key. For forward-auth, verified `bypassAuthPaths` and any bearer policy
      ([authentik.md](../../docs/agents/authentik.md))
- [ ] `myAppState.<app>` (preservation + backup; per-app restic excludes
      through its `backup` policy)
- [ ] `myRecovery.apps.<app>` with the right `kind`, `order`, `health.url`
      and `stateRefs` naming the app's `myAppState` / `myContainerApp` state
      (`[ ]` when database-only); never restate the state path in `paths`
      ([app-state.md](../../docs/agents/app-state.md#recovery-metadata-declare-it-beside-the-app))
- [ ] Monitoring through `myObservability.*` only:
      `monitoredSystemdUnits`, alert `metricRuleGroups` / `logRuleGroups`,
      `scrapeJobs` for app-owned metrics and relabel policy, and
      `redisScrapeTargets` for an app-owned Redis with a TCP port. Gate
      contributions on the app's enable flag, consume published endpoints,
      and preserve existing group identity/order when extending a group
      ([observability options](../../docs/agents/architecture.md#cross-cutting-option-surfaces)).
      Never edit `victoriametrics.nix` or `log-alerts.nix` to register an app.
      Generic renderer maintenance belongs in infrastructure.
      Router, NAS, switch or AP facts (addresses, syslog host, SMB name, SNMP
      selections) come from the
      [site inventory](../../docs/agents/architecture.md#site-inventory)
      (`hostSpec.siteInventory`), never a copied literal
- [ ] sops ordering edge on any unit that reads a sops file but isn't in an
      aggregator list
- [ ] Header comment explaining non-obvious departures from module defaults
- [ ] Import in `modules/profiles/server-apps.nix`
- [ ] `git add -N` new files (module, blueprints, scripts) before eval

## 5. Validate

1. Run `task check` and verify the app's recovery entry with a read-only eval.
   Replace `<app>` with its name in
   `nix eval --json .#nixosConfigurations.hpp-1.config.myRecovery.manifest | jq -e --arg app '<app>' '.[$app]'`.
   Never run `task recovery:app` to test it. That performs a real restore.
2. Use `task ssh:preflight HOST=hpp-1` for the standard deployment, or the
   helper with matching custom options. See
   [host-access](../_shared/host-access.md) for bounded access checks and operator
   handoff. A user's request for this workflow authorizes deploying to
   `hpp-1` and non-destructive validation there (`AGENTS.md`
   **Authorization**); a dispatched agent deploys only if its packet grants
   it, and any other host needs its own grant. With working transport, deploy with
   `task deploy:hpp-1`, which enforces the identity checks in `AGENTS.md`.
3. Check that the unit is active, the Caddy route answers, SSO login works,
   and the `myAppState` directory exists with the right owner.
4. Note anything that needed manual first-run setup (admin bootstrap, library
   creation) in the module header for later use on `amos1`.
5. **Comments and docs sweep** — read the diff; every new or touched comment
   and doc describes current behaviour only (why, not what; no history
   narration). Paths, options, tasks and scripts cited in the module header
   or docs still exist. See
   [comments-and-docs.md](../../docs/agents/comments-and-docs.md).

If access is unavailable, continue independent implementation and local
checks. Defer the deploy and on-host checks until their prerequisites are
met, and keep them required before production rollout.

## 6. Hand off

Report what was wired, which checks passed, and any failed or deferred
checks. For each deferral, include the unmet prerequisite and the commands or
manual steps still needed. Commit / PR only when asked.
