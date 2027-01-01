# Authentik (SSO)

`modules/apps/authentik.nix` deploys Authentik as native systemd units via the
[`nix-community/authentik-nix`](https://github.com/nix-community/authentik-nix)
flake input — _not_ containers. The module's `services.authentik` runs three
units (`authentik`, `authentik-worker`, `authentik-migrate`) under
`DynamicUser=true`, and talks to the shared postgres over the unix socket via
peer auth (so no role password is needed). Caddy fronts it at
`authentik.${hostSpec.serverDomain}`.

## Declarative configuration via blueprints

Groups, users, applications, OAuth/proxy providers, and group bindings are all
managed as Authentik **blueprints** (YAML, applied idempotently by the worker on
a periodic Celery task and on startup). No terraform, no UI clicks. Four
starter blueprints live under `modules/apps/authentik-blueprints/`:

- `groups.yaml` — homelab groups (Home, Infrastructure, Users).
- `hardening.yaml` / `recovery.yaml` — bundled hardening and recovery flow
  tweaks.
- `stale-objects.yaml` — `state: absent` records for objects left behind by
  retired or renamed apps.

User blueprints (the admin user and onboarding users) come from the private
`nix-secrets` input through `myAuthentik.extraBlueprints`, not from this
public flake; `ian`'s password reads from `!Env IAN_PASSWORD`, rendered into the
systemd `EnvironmentFile` from sops.

The module merges its blueprints with the upstream-bundled set into a single
`blueprints_dir` via `pkgs.runCommandLocal` + `cp -rL`. **Do not use
`pkgs.symlinkJoin`** here: authentik's `retrieve_file` calls
`Path(...).resolve()` and rejects anything that resolves outside
`blueprints_dir`, so symlink-joined entries (which dereference back to their
original store paths) all fail with "Invalid blueprint path". Real files via
`cp -L` are required.

## Adding an OIDC app to Authentik

Apps that speak OIDC natively register via the `myAuthentik.oidcApps` aggregator
from `modules/apps/authentik.nix`. The aggregator generates the entry's
provider/application/policy blueprint from the typed fields listed under
[`myAuthentik.oidcApps`](../reference/options.md#myauthentikoidcapps),
generates the sops secret pair, and stacks one merged worker-side env file onto
authentik so blueprint `!Env` placeholders resolve. The generator references
the client credentials with `!Env`, so they stay out of `/nix/store`.

Apps that read OIDC credentials from inline JSON settings (via `extraEnvLines`)
or configure OIDC in their own DB/UI set `clientCredsInAppEnv = false`; the
per-app env file then omits the client credentials, and an app configuring OIDC
in its DB/UI consumes no OIDC env file at all. Such an app still gets a
separate env template for its non-OIDC secrets where it needs one.

Abridged aggregator wiring from
[`modules/apps/tandoor.nix`](../../modules/apps/tandoor.nix). The module also
declares the native service and its `myPostgresApp` connection; its env
template reads `config.myAuthentik.oidcApps.tandoor.discoveryUrl` instead of
constructing an Authentik URL.

```nix
# Excerpt from modules/apps/tandoor.nix
myAuthentik.oidcApps.tandoor = {
  redirectUris = [
    {
      matchingMode = "strict";
      url = "https://tandoor.@serverDomain@/accounts/oidc/authentik/login/callback/";
    }
  ];
  appRestartUnit = [ unit ];
  clientCredsInAppEnv = false;
  displayName = "Tandoor";
  extraEnvLines = ''
    SOCIALACCOUNT_PROVIDERS=...${config.myAuthentik.oidcApps.tandoor.discoveryUrl}...
  '';
  homepage = {
    group = "Home";
    icon = "tandoor-recipes";
    description = "Recipe manager";
  };
};
```

**`grantTypes` defaults to both grants.** `[authorization_code, refresh_token]`
is authentik's own UI default and the right value for every app here,
including `public`/PKCE clients, so the option renders `grant_types` on every
blueprint without restating the list; narrow it only for an app that needs
fewer grants. On authentik 2026.x, `OAuth2Provider.grant_types` defaults to an
empty list when omitted from the blueprint and the authorize view rejects any
flow whose grant isn't listed (`Invalid grant_type for provider` → the app sees
a malformed-request error and bounces back to its login page). A provider
created **fresh** — a new app, a new host, or a `recovery:all` /
`bootstrap:reinstall` rebuild — gets the rendered default for the same reason.
See [authentik.md](../agents/authentik.md#authentik-sso) for the full
constraints.

Other custom scope mappings and delete-before-create migration entries stay as
explicit YAML under the app's `*-blueprints/extra.yaml` and are spliced into
the generated blueprint in order: reference a custom scope's `id` from
`propertyMappings = [ { keyOf = "scope-example"; } ]`. Apps that need a
verified email claim set `emailVerified = true`; this generates the app's
`scope-<name>-email` mapping and requires exactly one `managed = "email"`
`propertyMappings` entry. Global retired-app deletions live in
`authentik-blueprints/stale-objects.yaml`.

Reference:
[model fields](https://docs.goauthentik.io/customize/blueprints/v1/models),
[YAML tags](https://docs.goauthentik.io/customize/blueprints/v1/tags).

## Forward-auth via Caddy

For apps with no login worth exposing (AlertManager, VictoriaMetrics-style
admin UIs), gate them via Authentik's embedded outpost + Caddy's
`forward_auth`. Register the app via `myAuthentik.forwardAuthApps.<name>` — the
aggregator emits the proxy provider + application + policy binding into a single
merged blueprint per host (so two forward-auth apps don't clobber the embedded
outpost's global `providers` list) **and** wires a Caddy route that imports the
reusable `(authentik_forward_auth)` snippet:

```nix
myAuthentik.forwardAuthApps.alertmanager = {
  upstream.port = 9093;
  displayName = "Alertmanager";
  authentikGroup = "Infrastructure";   # default
  homepage = {                          # optional
    group = "Infrastructure";
    icon = "alertmanager";
    description = "Alert routing";
  };
};
```

The snippet (defined in `modules/apps/authentik.nix`) handles both the
`forward_auth` directive (auth check on every request) and the
`handle /outpost.goauthentik.io/*` block (callback routes).

The backend is declared with the caddy platform's typed fields, rendered by
`modules/apps/_authentik/forward-auth-route.nix`, which also owns the order of
the gate, `bypassAuthPaths` and bearer handling:

- `upstream` for a proxied app, the same option `myCaddy.apps.<name>.upstream`
  takes: `port` with `host` (default `localhost`), or a complete `url` such as
  a producer's `myServiceEndpoints` entry, plus `headerUp`, `flushInterval` and
  `transport` for its `reverse_proxy` settings. Those settings apply to every
  proxy the route generates, bypassed paths included; omada's self-signed HTTPS
  controller is
  `upstream.transport = { tls = true; insecureSkipVerify = true; versions = [ "1.1" ]; }`.
- `static` (`root`, `spaFallback`, `encodings`) for files served after the gate,
  as `modules/apps/acb.nix` does.
- `proxyConfig` and `staticRouteConfig` are raw escape hatches for what those
  can't express (a `header_up` with a modifier, several roots). `proxyConfig`
  reaches only the gated branch, so it suits rewriting `X-authentik-*` headers.

Two checks guard the entry itself. `host` must be one plain ASCII hostname
(Punycode for an internationalized one), since it becomes the provider's single
`external_host`: whitespace, quotes, a `*` label, a trailing dot, a port or a
placeholder fails evaluation. And the generated `myCaddy.apps.<name>` route is
the entry's alone: a definition that changes the generated route fails
evaluation, including a raw `routeConfig` that would otherwise concatenate onto
the generated one.

## YAML lint exclusion

Authentik's custom YAML tags (`!Env`, `!Find`, `!KeyOf`) aren't accepted by
pyyaml's safe loader, so the `check-yaml` pre-commit hook in
`modules/flake/git-hooks.nix` excludes any `modules/<tier>/*-blueprints*/`
directory (`^modules/(apps|system)/[^/]*-blueprints[^/]*/`), covering every
app's blueprint directory without per-path additions.
