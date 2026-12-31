# Authentik (SSO)

Deployed via `nix-community/authentik-nix` (flake input `authentik-nix`), not
containers — see the [Authentik runbook](../runbooks/authentik-sso.md) for
rationale and the per-app onboarding pattern. The `myAuthentik.{oidcApps,forwardAuthApps}` surface lives
in `modules/apps/authentik.nix` beside the IDP.

- **Route ownership: one route per host, declared by whoever gates it.**
  A host Authentik gates is declared only as
  `myAuthentik.forwardAuthApps.<name>`, which generates `myCaddy.apps.<name>`,
  the proxy provider, outpost membership and an optional homepage tile. Every
  other host (app-native OIDC, LDAP or local login, deliberately anonymous) is
  a direct `myCaddy.apps.<name>`, and an anonymous one says why in a comment;
  the IdP's own host is a direct route too. A forward-auth backend is the
  platform's typed `upstream` (`port` and `host`, or a published `url`, with
  its settings: omada's self-signed HTTPS `upstream.transport`) or a `static`
  root (acb), and one module may
  declare several entries (`victoriametrics` and `vmalert`). Never also declare a generated forward-auth route directly: distinct route
  names sharing a host fail Caddy's host checks, while same-name definitions
  follow Nix merge rules (a second `upstream` or `static` body fails the
  exactly-one-body check, a differing `host` conflicts, and the forward-auth
  route-owner check fails on any other change to the generated route,
  including a concatenated raw `routeConfig`). One backend behind two gates uses two names (`gatus` gated,
  `status` public). A forward-auth `host` is one literal hostname: it becomes
  the provider's `external_host`, and anything but a single plain ASCII name
  fails evaluation. Authentik reads `myCaddy.apps` (the OIDC
  tile href); Caddy reads nothing from Authentik, and generating routes from
  `myCaddy.apps` itself would be an evaluation cycle. LLM front doors come
  from `myLlmGateway.backends`; never hand-write their entries.
- **App-native OIDC is not an edge gate.** `myAuthentik.oidcApps.<name>`
  provisions the client (provider, credentials, env, readiness gate) and
  renders no route; the app's own login enforces access, so configure it
  to refuse anonymous use. Name it after the app's `myCaddy.apps` route. The
  entry generates its provider/application/policy blueprint from typed fields
  (`slug`, `displayName`, `authentikGroup`, `clientType`, `grantTypes`,
  `propertyMappings`, `emailVerified`, `redirectUris`); provider flows, signing
  key and validity fields are fixed defaults in the renderer. Do not hand-write
  the provider YAML. `emailVerified = true`
  emits the app's `scope-<name>-email` mapping asserting `email_verified: true`
  after `extraEntries` and immediately before the provider, and renders the
  single `managed = "email"` entry as `!KeyOf scope-<name>-email`; it is safe
  only because users are admin-provisioned. Use `extraEntries` for other custom
  scope mappings or `state: absent` migration records: entries are spliced
  before the generated records in the same `<name>.yaml` blueprint so `!KeyOf`
  references and delete-before-create ordering hold, and a custom mapping's id
  is referenced with `propertyMappings.keyOf`. A malformed rendered blueprint
  (unparsable YAML, unknown tag, or bad entry id/`!KeyOf`) fails the build.
  `grantTypes` defaults to both
  grants (`[ "authorization_code" "refresh_token" ]`), which is right for every
  app and should not be restated; narrow it only for an app that needs fewer
  grants.
  Each entry also publishes read-only `issuerUrl`, `discoveryUrl`, `jwksUrl`,
  `logoutUrl`, `authorizeUrl`, `tokenUrl` and `userInfoUrl` derived from its
  `slug` and the host's Authentik domain, with trailing slashes matching the
  provider endpoints; consumers read those fields instead of constructing
  `/application/o/...` paths. Its `launchUrl` follows the app's
  `myCaddy.apps.<name>.host` (falling back to `<name>.<serverDomain>`) and
  `metaIcon` defaults from `homepage.icon` or the attribute name, so neither
  follows a `slug` override. A non-null
  `homepage` requires a matching `myCaddy.apps.<name>` route: the tile's href
  is `https://` plus that route's `host`, including host overrides. Set
  `homepage = null` (the default) to opt out of the tile without requiring a
  route for it. The
  `authentik-oidc-homepage` flake check exercises an overridden Caddy host,
  and `authentik-oidc-contract` checks the published endpoints and typed
  option validation.
- **Homepage widget.** A `homepage` block on `forwardAuthApps.<name>` or
  `oidcApps.<name>` accepts an optional `widget`, passed through to the
  generated tile's `myHomepage.tiles.<name>.widget`. That option's key set is
  closed and typed, so a misspelt, mistyped or unknown key fails evaluation; a
  widget type that needs another field gets it declared in
  `modules/system/homepage.nix` first. Never put a literal API key in it: use
  `{{HOMEPAGE_VAR_<NAME>}}` with the matching
  `myRuntimeCredentials.readers.<NAME>` entry beside the app that generates the
  key, since option values land in the world-readable Nix store.
- **`bypassAuthPaths` for key-gated APIs.** When registering
  `myAuthentik.forwardAuthApps.<app>`, declare `bypassAuthPaths` for routes the
  app gates with its own API key (`/api/*`, healthchecks, feeds), with a
  rationale comment like `modules/apps/radarr.nix`. Never bypass routes that
  serve data unauthenticated (gatus, pinchflat feeds) — omit the option and
  leave everything gated. Verify by curling the bypassed routes without a key:
  an app whose auth endpoint hands out its API key when no UI password is set
  must NOT bypass `/api/*`. Path lists differ per app (sabnzbd is exactly
  `/api`; prowlarr has no `/feed`), so keep them per-module.
- **Bearer policy on bypassed paths** (`_authentik/forward-auth-route.nix`).
  Path-only `bypassAuthPaths` hand those paths to the upstream's own auth.
  `upstreamBearerEnvVar` additionally requires an `Authorization` header for
  the bypass (a browser without one goes to Authentik) and injects the
  upstream's token on the gated branch, so a logged-in session needs no key;
  a bypassed client's own header passes through unchanged.
  `bypassBearerEnvVars` (which needs both of those) makes Caddy validate the
  client token itself: an accepted token reaches the upstream with
  `upstreamBearerEnvVar`'s token substituted, any other `Authorization` on a
  bypassed path gets a 401 from Caddy, and no header goes to Authentik. Use
  it when the upstream accepts one key but clients need separately revocable
  ones. Typed `upstream` settings apply to gated and bypassed proxies alike; raw
  `proxyConfig` applies only to the gated branch (it rewrites `X-authentik-*`
  headers). Static entries take none of these. The app module stacks the env
  file holding these variables onto caddy.
- **Don't use `pkgs.symlinkJoin` for `blueprints_dir`.** Authentik's
  `retrieve_file` rejects paths resolving outside `blueprints_dir`, and
  symlinkJoin's entries dereference to other store paths ("Invalid blueprint
  path"). Use `pkgs.runCommandLocal` + `cp -rL`, as `authentik.nix` does.
- **Domain placeholder substitution happens per contributor, not at merge.**
  OIDC blueprints are rendered by `renderedOidcBlueprintDir` (typed generator
  plus raw extra entries) and `fwBlueprintDir` interpolates the domain
  directly; the merge step is a plain `cp -rL` (a merge-time `sed` mangled
  unrelated YAML, #154). A new way of contributing blueprints must substitute
  at the contribution site. Rendering substitutes whole-file, comments
  included, so never spell the placeholder in blueprint prose — write
  "per-host domain placeholder" instead (#743).
- **Blueprint refactors prove behaviour with
  `task authentik:compare-blueprints BASE=<rev> HOST=<host>`.** It builds the
  host's merged `blueprints_dir` from `BASE` and from the checkout, then
  compares every `*.yaml` file recursively as composed nodes, ignoring
  comments, quoting style and formatting while counting key order, duplicate
  keys, list order, tags and scalar types. It prints file names, the first
  differing node path and a compared-file count, never values (`users.yaml`
  comes from private nix-secrets), and exits non-zero on any difference with
  no allow-list. `git add -N` new blueprint files first so the checkout
  evaluation sees them.
- **Blueprint secrets** (`password`, `client_secret`, token `key`) use
  `!Env VAR_NAME`. The var must be in the *worker's* `EnvironmentFile` (the
  worker applies blueprints); authentik-nix wires one `environmentFile` to all
  three units, so adding it to `sops.templates."authentik.env"` suffices.
- **Don't override `authentik-nix`'s `nixpkgs`** via `inputs.follows` — it
  breaks its pinned python deps.
- **Blueprint YAML uses custom tags** pyyaml can't safe-load.
  `modules/flake/git-hooks.nix` excludes `^modules/(apps|system)/[^/]*-blueprints[^/]*/`
  from `check-yaml`.
- **Database:** `services.authentik.createDatabase = true` (default) uses the
  shared postgres over the unix socket with peer auth. Don't add a
  `db_password` secret for it.
- **Migrating an app from `forwardAuthApps` to `oidcApps`** leaves a stale
  ProxyProvider that hijacks the new OIDC provider and clobbers its
  redirect URIs; remove it with a `state: absent` entry contributed through
  `oidcApps.<name>.extraEntries` before the generated provider in that app's
  blueprint (or in `authentik-blueprints/stale-objects.yaml` once the app is
  retired everywhere) (#428).
- Reference:
  [model fields](https://docs.goauthentik.io/customize/blueprints/v1/models),
  [YAML tags](https://docs.goauthentik.io/customize/blueprints/v1/tags).
