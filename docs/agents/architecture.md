# Architecture and authored-source boundaries

These rules decide where behaviour, metadata, contracts, and executable source
belong when adding or changing a cross-cutting feature. Follow them so new
work does not recreate central app-name lists, parallel inventories, or
private cross-module reads.

They don't ban the deliberate co-locations already in place — the
multi-context NixOS/HM [aspects](../../README.md#module-system) in `ssh.nix` /
`sops.nix`, the `myAuthentik.*` surface hosted beside the IDP. A *new* exception needs a stated reason.

1. **App-owned behaviour and metadata live with the app.** An app module owns
   its service, state declaration, app-specific observability contribution,
   recovery metadata, and app-specific network attachment. Profiles compose
   apps; generic infrastructure owns mechanisms, not app-name exceptions (e.g.
   Bambuddy's Virtual Printer wiring lives in its own module, not a host
   schema).
2. **Platforms aggregate additive, typed contributions.** When several apps
   feed one platform — alerts and monitored units into observability
   (`myObservability.metricRuleGroups` / `logRuleGroups` /
   `monitoredSystemdUnits` / `scrapeJobs` / `redisScrapeTargets`), routes into
   caddy, tiles into homepage — the platform declares a narrow typed option
   beside the code that renders it and each app fills it in. Never add a
   central app-specific list or regex.
3. **One authoritative declaration.** State, backup, preservation, recovery,
   and similar metadata are declared once beside the service and rendered for
   every consumer. `myAppState` renders the preservation entry, restic path,
   and `expectedPreservedDirs` guard; `myRecovery.apps` generates the recovery
   dispatcher manifest. No parallel Taskfile or profile inventory: a task's
   host inventory comes from `hostSpecs` or flake evaluation
   (`nixosConfigurations`), not a hand-maintained host list; default host
   lists and ssh users come from
   [`flake.lib.hostInventory`](testing-and-bootstrap.md#host-inventory).
4. **Cross-module consumers use a published contract, not a private read.** A
   producer publishes only what a consumer needs — `myServiceEndpoints` for a
   URL + readiness unit (plus `containerUrl`, never loopback, when containers
   on the podman bridge can reach it, and `publicUrl`, derived from the
   producer's own registered `myCaddy.apps.<app>.host`, when others link to
   it), `myContainerNetwork.default` for the
   default podman bridge's subnet, interface and host alias,
   `myObservability.nodeExporterTextfileDirectory` for
   the textfile drop directory. No consumer reads another module's
   `services.*` / container attrset, and no shared literal is copied between
   producer and consumer; the contract owner does duplicate/conflict checking.
   A consumer picks the view it needs — `url` for host processes,
   `containerUrl` for containers, `publicUrl` for links, `authority` for a
   `host:port` target, `unit` for ordering — and appends API paths (`/v1`,
   `/insert/elasticsearch/`) itself, so they stay visible where they are
   used. `myServiceEndpoints` is host-local: a fact another host needs comes
   from a producer-host or fleet-level contract (checklist item 2), never
   from reading that host's configuration.
5. **Keep executable source inspectable.** Nix owns dependencies, environment,
   and unit wiring; executable Python or shell goes in a colocated tracked
   file read with `builtins.readFile` (`modules/<tier>/_<app>/<script>.py`).
   A branch (`if`, `case`, a conditional expression), a loop, or more than
   about ten lines of executable shell/Python is a concrete trigger to
   extract; below it, inline wiring (an `ExecStart` line, a one-step
   `ExecStartPre`) stays in Nix. The threshold forces extraction but doesn't
   license inlining: a shorter snippet that is an independently
   understandable program also moves out. Split a large module by concern
   into a private `_<app>/` directory behind a stable public file (see
   `modules/apps/valheim.nix`). App-local operational notes and active
   why-nots go in a nearby `README.md`, not atop the module — same
   current-state rules as [comments-and-docs.md](comments-and-docs.md).
6. **Keep an option surface navigable.** Public option declarations and the
   implementation blocks consuming them run in the same order, unless a local
   comment explains a stronger dependency ordering.
7. **Retire an integration completely.** Removing an app removes its profile
   import, routes and identity, state / recovery / monitoring metadata, static
   users, docs and examples, and now-unused secrets. A half-removed app is
   worse than none.
8. **Separate organization from behaviour.** A boundary or extraction refactor
   preserves rendered configuration and is proved by a generated-config or
   closure comparison (`task compare:configs BASE=<rev>`; see
   [proving an organization-only change](testing-and-bootstrap.md#flake-checks-task-check-and-ci));
   behaviour changes are separate work unless inseparable for correctness.

Before introducing or changing a cross-cutting feature, be able to name:

- the **owner** — the single module the behaviour and metadata live in;
- the **public contract** — the typed option or published endpoint others use;
- the **single source of truth** — the one declaration everything downstream
  is generated from;
- every **generated downstream consumer** — profile guards, manifests, alerts,
  routes; and
- the **rendered configuration** that proves an organization-only change moved
  no behaviour.

## Anti-pattern checklist

Walk this when authoring or reviewing a change. Each hit needs the stated fix
in the change, or an explicitly linked issue that owns it.

1. **Escape hatch without a typed common case.** An option typed
   `types.lines`, `attrsOf` with unspecified values (`attrs`, `anything`,
   `unspecified`), or `listOf attrs` needs a typed field for the common case,
   and its `description` states when the escape hatch is allowed instead. A
   plain reverse proxy is such a common case: `myCaddy.apps.<app>.upstream`
   declares it, and a raw `routeConfig` (or forward-auth `proxyConfig`) that
   is only `reverse_proxy <target>` fails evaluation.
2. **Copied literal.** For each host, port, CIDR, URL or unit name copied
   from another module or host, name the published contract it comes from
   (rule 4), or add the missing contract or an explicitly linked issue.
   Cross-host facts need a producer-host or fleet-level published contract
   that Taskfile tasks and client tables read rather than mirror; a
   host-local contract alone leaves every consumer on another host
   duplicating it.
3. **Second implementation mirroring a surface.** A second implementation of
   a role never re-declares another `my*` surface's attributes "for
   compatibility". Extract and publish the shared contract and make both
   implementations adapters to it; consumers read the contract, not either
   implementation's surface.
4. **App knowledge in infrastructure.** An app or unit name in an
   infrastructure renderer (a special case, a regex, a hardcoded list) moves
   into that app's typed contribution (rules 1 and 2); if the platform lacks
   the option, add it.

## Engine/app swap sweep

When one engine or app replaces another behind the same role, or a `my*`
surface is renamed, the same change sweeps every reference to the old one
(`rg -n '<old option or name>'`):

- skills and runbooks that `nix eval` a specific `my*` surface;
- Taskfile host defaults and task variables;
- client tables on other hosts, such as `modules/programs/vibes.nix`;
- flake checks naming the old option;
- `_<x>/README.md` contract sections; and
- comments describing the old engine or app.

Each surviving engine-specific reference needs an actual engine-specific
purpose; anything else reads the shared contract.

The `option-refs` hook fails on a `my*` path in Markdown or a Taskfile that
the option reference no longer documents; [architecture guards](architecture-guards.md)
lists what it cannot see.

## Cross-cutting option surfaces

Declared inline next to the service that consumes them (no separate platform
directory). Each option's owning file, type, default and description are in the
generated [option reference](../reference/options.md) (`task docs:options`),
grouped by surface; don't restate them here. A new top-level `my*` option must
be classified into a group in `modules/flake/options-reference.nix`, or
evaluation fails. For `myAppState` and `myRecovery.apps` see
[app-state.md](app-state.md).

An app's alerts go in `myObservability.metricRuleGroups.<app>.groups` (vmalert
against VictoriaMetrics) or `logRuleGroups.<app>.groups` (VictoriaLogs, with
`type = "vlogs"`). Both are typed: a group needs `name` and `rules`; a rule
needs `alert`, `expr`, `labels.severity` (`warning` or `critical`) and
`annotations.summary` and `.description`. `interval` and `for` are optional
Prometheus durations, left out of the YAML when unset. Labels and annotations
take further string keys. An unknown key, a missing field or a wrong type fails
evaluation with the contributor's option path. The option reference has the
schema; `checks.observability-rule-groups` holds its fixtures.

Group names have one owner. To preserve an existing platform group's identity
and position, contribute a group of the same name with `extend = { }` and
matching interval and datasource type. Its rules append to that group;
`extend.beforeRule = "PlatformAlert"` inserts them before that platform alert.
An unknown group or anchor, mismatched metadata, a second group owner, or
duplicate alert identities (name, expression and labels) within the composed
group fails evaluation naming the contributor. Rules may share a name when
their expressions or labels differ. Extensions follow contributor-key order,
then list order; they cannot anchor to another extension. Empty platform group
slots are omitted.
Keep names, intervals and rule order stable during organization-only changes
because vmalert uses group and rule identity to retain alert state.

An app contributes `myObservability.scrapeJobs.<job>` beside its service,
gated on the service's enable flag. The key is the rendered job name, with one
definition and no collision with platform job names. `targets` uses an owned
listener value or `myServiceEndpoints.<name>.authority`; never copy another
module's port. Optional scrape settings inherit global defaults when unset.
`relabelConfigs` and `metricRelabelConfigs` use typed camelCase fields
(`sourceLabels`, `targetLabel`, `regex`, `action`, `replacement`, `separator`,
`modulus`); the renderer supplies Prometheus field names and preserves step
order. Jobs append in key order unless `before` names a platform job, which
keeps an existing scrape's position stable. A missing anchor fails evaluation.
For example, an app-local contribution can drop an unwanted metric family:

```nix
myObservability.scrapeJobs.example = lib.mkIf config.services.example.enable {
  targets = [ config.myServiceEndpoints.example.authority ];
  metricRelabelConfigs = [
    {
      sourceLabels = [ "__name__" ];
      regex = "example_debug_.*";
      action = "drop";
    }
  ];
};
```

Gate rule contributions on the same enable flag. The focused
`checks.observability-composition` fixtures cover the typed scrape schema,
ordering and collision failures; `checks.app-owned-observability-<host>`
compares full scrape and rule compositions with each app disabled. Refactors
also compare the enabled hosts' full rendered scrape YAML and both vmalert
rule files against the base revision.

An app contributes `myObservability.monitoredSystemdUnits` beside its service,
gated by the service's enable flag so a disabled app adds no alternatives.
Use regular-expression alternatives without the common `.service` suffix;
the collector adds the suffix and anchors the complete expression. For example,
`lib.mkIf config.services.gatus.enable [ "gatus" ]` monitors `gatus.service`
only when Gatus is enabled. Keep app names out of the core collector regex.

A Redis/Valkey server is scraped only through
`myObservability.redisScrapeTargets.<app> = { url; instanceLabel; }`,
contributed beside the app's `services.redis.servers` declaration and gated on
that server being enabled with a TCP port (`redis.enable && redis.port != 0`),
so a disabled or socket-only server adds no target. `instanceLabel` becomes
the target's `redis_instance` label and stays stable for the server's life.
The VictoriaMetrics `redis` job renders the contributions and never scans
`services.redis.servers`; a label or URL two contributions share fails
evaluation naming both. `checks.redis-scrape-targets-<case>` holds the
enabled, disabled, socket-only and collision fixtures.

App monitoring is contributed through these `myObservability.*` options only.
Registering an app never edits `victoriametrics.nix` or `log-alerts.nix`;
those files change only for the generic renderers and platform rules.

`myRuntimeCredentials` differs in shape: an app that generates its own API key
(the *arrs, sabnzbd, jellyfin) declares `myRuntimeCredentials.readers.<VAR>`
beside the service that writes it; a consumer declares
`myRuntimeCredentials.consumers.<name> = { vars; units; }` and reads
`.envFile`. Nothing chose these keys, so they can't live in sops — they're read
off disk at boot into a tmpfs env file instead of the store. Consumers today:
homepage (`HOMEPAGE_VAR_` prefix) and shelfmark (prowlarr + sabnzbd).
Decluttarr reuses the readers' `readScript`/`sourceUnit` directly instead,
because it must block on a missing key and re-read keys on every container
start, which the tolerant once-per-boot consumer oneshot does not do.

`myContainerNetwork.default = { subnet; interface; hostAlias; gateway; }` is
the read-only contract for the default podman bridge, declared beside the
Podman renderer in `modules/system/oci-containers.nix`. Proxy-trust lists and
database access rules read `subnet`, firewall trust reads `interface`, a
container's URL or connection string to a host service uses `hostAlias` (or
the producer's `myServiceEndpoints.<name>.containerUrl` when one is published),
and an exact source-address trust check (an app's `REMOTE_ADDR` whitelist)
reads `gateway`. The values are
the defaults the pinned nixpkgs Podman module renders, not a pin this flake
sets: Podman's network settings stay `dns_enabled` only, and an assertion fails
evaluation if `defaultNetwork.settings` overrides the subnet or interface
without the contract changing too. Pinning, renaming or recreating the network
is a separate behaviour change, not something publishing the contract
authorizes. The bridge is host-local, so a consumer on another host never uses
it; that needs a cross-host contract (checklist item 2).
`checks.container-network-contract-<case>` holds the consumer and override
fixtures.

`flake.lib.inferenceFleet` is the fleet-level contract for cross-host
inference facts (checklist item 2): each publishing host's
`myInference.published` plus its hostSpec `lanAddress`. The dependency runs
from producer to fleet only; nothing that feeds `published` reads the fleet.
See [the fleet view](../../modules/system/_inference/README.md#the-fleet-view).

### Site inventory

The router, NAS, switches and access points are site facts, not any one
server's: `sites.<site>.devices.<name>` (schema `hostSpecs/_site-inventory.nix`,
the home site's data `hostSpecs/_site-home.nix`) declares each device once,
and a host selects its site with `hostSpecs.<host>.site` (default `home`).
Consumers read `hostSpec.siteInventory`'s validated views — `router`, `nas`
and `snmpTargets.<role>` — never a device literal:

- `address` is what a client dials: the SNMP target and `instance` label,
  the NFS server;
- `ipv4` is the literal source address an address-matching rule needs
  (Vector's syslog firewall accept and ICMP drop);
- `logHost` is the hostname the device writes into its syslog, which log
  selectors match as `host` (`log-alerts.nix`);
- `smbHost` is the short server name in `//<smbHost>/<share>` CIFS sources;
- `webUrl` is the device's admin UI URL, independent of its dial address;
- `photosUrl` is the NAS photo app's URL, which can use a separate vhost.

Keep these identities apart even where two values coincide today, so changing one
cannot move a label or resolution path. `snmp = { enable; modules;
authProfile; }` places a device in its role's VictoriaMetrics job; every
enabled device of a role shares `modules` and `authProfile`, and
`authProfile` names an snmp.yml auth entry whose credentials sops supplies,
never a credential. Job names, per-job scrape settings and the prod-only
schedule stay in `victoriametrics.nix`, so adding or readdressing a device is
one inventory edit. Exactly one `router` and one `nas` per site, the router's
`ipv4` and `logHost`, the NAS's `smbHost`, and complete SNMP selections are
checked when a view is read; `checks.site-inventory` holds the fixtures.

The optional HTTP(S) fields `webUrl` and `photosUrl` extend this site-level
device contract: the inventory owns the facts, and homepage reads them for
appliance links. They are not host-local service endpoints or additive app
contributions. Site and hostSpec options are outside the generated `my*`
option reference's scope.
