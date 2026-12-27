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
a periodic Celery task and on startup). No terraform, no UI clicks. Two starter
blueprints live under `modules/apps/authentik-blueprints/`:

- `groups.yaml` — homelab groups (Home, Infrastructure, Users).
- `users.yaml` — the `ian` admin user (in `authentik Admins`, Home,
  Infrastructure, Users) plus a few "Pattern A" onboarding users that have no
  `password` attr yet and authenticate after running through the recovery flow.
  `ian`'s password reads from `!Env IAN_PASSWORD`, which is rendered into the
  systemd `EnvironmentFile` from sops.
- `hardening.yaml` / `recovery.yaml` — bundled hardening and recovery flow
  tweaks.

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
provider/application/policy blueprint from the typed fields, generates the sops
secret pair, and stacks one merged worker-side env file onto authentik so
blueprint `!Env` placeholders resolve.

Miniflux, Komga, and Actual Budget use the aggregator's generated client-ID and
client-secret env vars. Tandoor and Paperless-ngx instead set
`clientCredsInAppEnv = false` and supply OIDC credentials in JSON settings
through `extraEnvLines`; they still consume the rendered per-app env file.
Tandoor remains a native env-file OIDC example. Apps that configure OIDC in
their own DB/UI (BookOrbit, Bindery, Seerr) also set
`clientCredsInAppEnv = false`, with no OIDC env file consumed by the app.
BookOrbit has a separate env template for its non-OIDC secrets.

Blueprint secrets must reference `!Env <APP>_OIDC_CLIENT_ID` /
`<APP>_OIDC_CLIENT_SECRET` (uppercased app name with hyphens → underscores) so
they never land in `/nix/store`.

Each registration owns its provider/application/policy fields:

- `slug` (defaults to the attribute name), `displayName`, `authentikGroup`,
  `clientType` and `publicClient`;
- `grantTypes`, `propertyMappings` (`managed` stock scopes or `keyOf` ids of
  custom scopes from `extraEntries`), `emailVerified` (emit the app's
  `scope-<name>-email` mapping asserting `email_verified: true`, referenced in
  place of the managed `email` entry), `redirectUris` (`matchingMode` + `url`),
  the three flow slugs, `signingKey` and validity fields;
- `extraEntries` — raw YAML entry files for other custom scope mappings or
  `state: absent` migration records, prepended before the generated entries in
  the same `<name>.yaml` blueprint so `!KeyOf` and delete-before-create order
  work;
- read-only `issuerUrl`, `discoveryUrl`, `jwksUrl`, `logoutUrl`,
  `authorizeUrl`, `tokenUrl` and `userInfoUrl`, derived from `slug` and the
  host's Authentik domain with the provider's trailing slashes. Consumers read
  those fields, never a hand-built `/application/o/...` path.

Abridged aggregator wiring from
[`modules/apps/tandoor.nix`](../../modules/apps/tandoor.nix). The module also
declares the native service and its `myPostgresApp` connection; its env
template reads `config.myAuthentik.oidcApps.tandoor.discoveryUrl` instead of
constructing an Authentik URL.

```nix
# Excerpt from modules/apps/tandoor.nix
myAuthentik.oidcApps.tandoor = {
  grantTypes = [
    "authorization_code"
    "refresh_token"
  ];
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

The generated `tandoor.yaml` blueprint has the repeated records:

```yaml
version: 1
metadata:
  name: tandoor
entries:
  - model: authentik_providers_oauth2.oauth2provider
    id: prov-tandoor
    identifiers: { name: tandoor }
    attrs:
      client_type: confidential
      client_id: !Env TANDOOR_OIDC_CLIENT_ID
      client_secret: !Env TANDOOR_OIDC_CLIENT_SECRET
      authentication_flow:
        !Find [authentik_flows.flow, [slug, default-authentication-flow]]
      authorization_flow:
        !Find [
          authentik_flows.flow,
          [slug, default-provider-authorization-implicit-consent],
        ]
      invalidation_flow:
        !Find [authentik_flows.flow, [slug, default-provider-invalidation-flow]]
      property_mappings:
        - !Find [
            authentik_providers_oauth2.scopemapping,
            [managed, "goauthentik.io/providers/oauth2/scope-openid"],
          ]
        - !Find [
            authentik_providers_oauth2.scopemapping,
            [managed, "goauthentik.io/providers/oauth2/scope-email"],
          ]
        - !Find [
            authentik_providers_oauth2.scopemapping,
            [managed, "goauthentik.io/providers/oauth2/scope-profile"],
          ]
      signing_key:
        !Find [
          authentik_crypto.certificatekeypair,
          [name, "authentik Self-signed Certificate"],
        ]
      grant_types: [authorization_code, refresh_token]
      redirect_uris:
        - matching_mode: strict
          url: https://tandoor.@serverDomain@/accounts/oidc/authentik/login/callback/
      # ... validity, sub_mode, issuer_mode
  - model: authentik_core.application
    id: app-tandoor
    identifiers: { slug: tandoor }
    attrs:
      name: Tandoor
      provider: !KeyOf prov-tandoor
      group: Users
      # ... launch URL, icon, policy_engine_mode
  - model: authentik_policies.policybinding
    identifiers:
      target: !KeyOf app-tandoor
      order: 0
    attrs:
      group: !Find [authentik_core.group, [name, Users]]
      enabled: true
```

**Set `grantTypes` explicitly for a provider on authentik 2026.x.** On
authentik 2026.x, `OAuth2Provider.grant_types` defaults to an empty list and the
authorize view rejects any flow whose grant isn't listed
(`Invalid grant_type for provider` → the app sees a malformed-request error and
bounces back to its login page). Omitting the field looks fine until a provider
is created **fresh** — a new app, a new host, or a `recovery:all` /
`bootstrap:reinstall` rebuild (which recreates every provider at once and would
otherwise break all SSO simultaneously). `[authorization_code, refresh_token]`
is authentik's own UI default and the right value for every app here, including
`public`/PKCE clients. The option's `null` default omits the
attribute; **Grafana deliberately leaves `grantTypes` unset** to preserve its
existing blueprint, and deciding whether to set it for Grafana is a separate
compatibility change. See
[authentik.md](../agents/authentik.md#authentik-sso) for the full constraints.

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
pyyaml's safe loader, so `modules/apps/authentik-blueprints/` is excluded from
the `check-yaml` pre-commit hook in `modules/flake/git-hooks.nix`. Add new
blueprint paths under that prefix or extend the excludes list.
