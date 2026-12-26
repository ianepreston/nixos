# Authentik - identity provider / SSO
# Uses the nix-community authentik-nix module: native systemd units
# (server, worker, migrate) running under DynamicUser, talking to
# postgres over the unix socket via peer auth and to a localhost Redis.
# Configuration (groups, users, applications, OAuth/proxy providers,
# group bindings) is managed declaratively via authentik blueprints —
# upstream's bundled blueprints plus everything under
# ./authentik-blueprints (and any paths added by other app modules via
# `myAuthentik.extraBlueprints`) are merged into a single dir that
# authentik scans on startup and reconciles periodically.
#
# This module also owns the `myAuthentik` option namespace that app
# modules contribute to. Aggregators:
#   * extraBlueprints   — list of blueprint dirs merged into authentik
#   * forwardAuthApps   — apps gated by the embedded outpost via Caddy
#                         forward_auth
#   * oidcApps          — apps that speak OIDC against authentik directly
#
# `oidcApps` also orders each app's `appRestartUnit` and
# `startupProbeUnits` after a per-app `authentik-blueprint-ready-<app>`
# gate (see the gate unit below). An app with neither must order itself
# if it probes OIDC discovery at startup.
#
# Forward-auth specifics: the embedded outpost has a single global
# `providers` list. To avoid two blueprints clobbering it, this module
# renders one merged blueprint per host that owns every registered
# forward-auth app's provider/application/policy-binding *and* the
# outpost's providers list, then contributes the dir via
# `myAuthentik.extraBlueprints`.
#
# OIDC specifics: each registered OIDC app gets its generated provider/
# application/policy blueprint from the typed `oidcApps` fields (plus any
# extra blueprint entries it contributes) and one sops secret pair
# (oidc_client_id / oidc_client_secret unless `publicClient`).
# Worker-side env vars (consumed by `!Env` in the per-app blueprint)
# are merged into a single env file stacked once onto authentik's
# units, regardless of how many OIDC apps are registered. Each app also
# gets its own env file: the generated client-ID/secret vars when
# `clientCredsInAppEnv`, plus any `extraEnvLines` (e.g. credentials an
# app reads from inline-JSON settings). Apps configured through their
# own DB/UI set `clientCredsInAppEnv = false` and may leave it empty.
#
# `oidcApps.<name>` publishes read-only provider endpoint URLs
# (issuerUrl, discoveryUrl, jwksUrl, logoutUrl and shared authorizeUrl,
# tokenUrl, userInfoUrl) derived from the entry's `slug` and this host's
# Authentik domain.
#
# Secrets in blueprints (user passwords, OAuth client secrets, token
# values) are passed via `!Env VAR_NAME`; the `VAR_NAME` is rendered
# into the systemd EnvironmentFile from sops, so the secret never lands
# in /nix/store. Add the corresponding env line to
# `sops.templates."authentik.env"` whenever a new `!Env` reference is
# introduced.
{ inputs, ... }:
{
  flake.modules.nixos.authentik =
    {
      config,
      hostSpec,
      lib,
      pkgs,
      ...
    }:
    let
      authentikHost = "authentik.${hostSpec.serverDomain}";
      authentikPort = 9000;

      # Journald stores Authentik's JSON as opaque _msg text. Parse only
      # the keys these rules need after selective word filters; indexing
      # every Authentik field at ingest would widen the log schema for two
      # queries. Unknown usernames use invalid_identifier, wrong passwords
      # use login_failed; action is the deciding field in both cases.
      authentikLoginFailures = ''
        unit:="authentik.service" ("login_failed" or "invalid_login")
          | unpack_json fields (action, client_ip)
          | filter action:in("login_failed", "invalid_identifier")'';
      sopsSecretNames = [
        "secret_key"
        "bootstrap_email"
        "bootstrap_password"
        "bootstrap_token"
        "ian_password"
      ];
      restartAuthentik = [
        "authentik.service"
        "authentik-worker.service"
        "authentik-migrate.service"
      ];

      # Blueprint-applied poll, source in ./_authentik/blueprint-ready.sh.
      blueprintReady = pkgs.writeShellApplication {
        name = "authentik-blueprint-ready";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.curl
          pkgs.jq
        ];
        text = builtins.readFile ./_authentik/blueprint-ready.sh;
      };

      # Rendered blueprint file for each registered OIDC app. The filename
      # stays `<app>.yaml` at the root of the merged dir, which is what the
      # API reports as `path` for the per-app blueprint-ready gate.
      oidcBlueprintFileName = appName: "${appName}.yaml";
      blueprintFiles = appName: [ (oidcBlueprintFileName appName) ];

      blueprintGateName = appName: "authentik-blueprint-ready-${appName}";

      fwApps = config.myAuthentik.forwardAuthApps;
      # The caddy platform's typed route fields and renderers, so a gated
      # upstream or static root is declared and rendered exactly as a direct
      # `myCaddy.apps` route is.
      caddyRoutes = import ../system/_caddy/routes.nix { inherit lib; };
      # The route each forward-auth app gets, and what makes an entry invalid.
      forwardAuthRoute = import ./_authentik/forward-auth-route.nix { inherit lib caddyRoutes; };
      fwAppNames = lib.attrNames fwApps;

      inherit (config.myAuthentik) oidcApps;
      oidcHomepageApps = lib.filterAttrs (_: app: app.homepage != null) oidcApps;
      oidcHomepageRouteMessage =
        name:
        "myAuthentik.oidcApps.${name}.homepage requires myCaddy.apps.${name}: register a matching Caddy route or set homepage = null to skip the tile.";

      ldapEnabled = config.myAuthentik.ldap.enable;
      ldapPort = 3389;

      # One YAML entry block per forward-auth app: provider, application,
      # policy binding. `id:` anchors are used inside this same blueprint
      # by `!KeyOf` so the application can reference its own provider
      # without a managed-name lookup. Entries are indented two spaces
      # so they slot directly under the top-level `entries:` key.
      perFwAppEntries = name: app: ''
        - model: authentik_providers_proxy.proxyprovider
          id: prov-${name}
          identifiers:
            name: ${name}
          attrs:
            mode: forward_single
            external_host: https://${app.host}
            authentication_flow: !Find [authentik_flows.flow, [slug, default-authentication-flow]]
            authorization_flow: !Find [authentik_flows.flow, [slug, default-provider-authorization-implicit-consent]]
            invalidation_flow: !Find [authentik_flows.flow, [slug, default-provider-invalidation-flow]]

        - model: authentik_core.application
          id: app-${name}
          identifiers:
            slug: ${name}
          attrs:
            name: ${app.displayName}
            provider: !KeyOf prov-${name}
            group: ${app.authentikGroup}
            open_in_new_tab: true
            meta_launch_url: https://${app.host}
            meta_icon: ${app.iconUrl}
            policy_engine_mode: all

        - model: authentik_policies.policybinding
          identifiers:
            target: !KeyOf app-${name}
            order: 0
          attrs:
            group: !Find [authentik_core.group, [name, ${app.authentikGroup}]]
            enabled: true'';

      # The separator must match the column the first item lands at
      # after the indented-string strip. `${outpostProviders}` sits at
      # column 6 in the rendered output, so subsequent items need six
      # leading spaces to share that column — using anything else makes
      # the second item parse as a child of the first.
      outpostProviders = lib.concatMapStringsSep "\n      " (
        n: "- !Find [authentik_providers_proxy.proxyprovider, [name, ${n}]]"
      ) fwAppNames;

      # `config.authentik_host` is the base URL the outpost uses to reach
      # the authentik server; `authentik_host_browser` is the base URL
      # the outpost emits in 302 Location headers for unauthenticated
      # requests. With both unset, the outpost falls back to its bind
      # address (http://0.0.0.0:9000), which a browser can't resolve
      # and which leaks an HTTP hop into otherwise-HTTPS auth flows.
      # Fresh installs leave both unset, so set them here.
      outpostEntry = ''
        - model: authentik_outposts.outpost
          identifiers:
            name: authentik Embedded Outpost
          attrs:
            type: proxy
            providers:
              ${outpostProviders}
            config:
              authentik_host: https://authentik.${hostSpec.serverDomain}
              authentik_host_browser: https://authentik.${hostSpec.serverDomain}'';

      fwBlueprintContent = ''
        version: 1
        metadata:
          name: forward-auth-apps
        entries:
        ${lib.concatStringsSep "\n\n" ((lib.mapAttrsToList perFwAppEntries fwApps) ++ [ outpostEntry ])}
      '';

      fwBlueprintDir = pkgs.writeTextDir "forward-auth-apps.yaml" fwBlueprintContent;

      # The application tile icon follows the homepage tile icon when one is
      # declared (a dashboard-icons slug becomes its PNG URL; a full URL is
      # used as-is), otherwise the attribute name's dashboard-icons PNG.
      # `metaIcon = null` omits the attribute (Omnigent's blueprint does not
      # declare one).
      oidcDefaultMetaIcon =
        name: appConfig:
        let
          icon = if appConfig.homepage != null then appConfig.homepage.icon else name;
        in
        if lib.hasPrefix "https://" icon || lib.hasPrefix "http://" icon then
          icon
        else
          "https://raw.githubusercontent.com/homarr-labs/dashboard-icons/main/png/${icon}.png";

      # The application launch URL follows the app's Caddy route host when one
      # is registered (the same source the homepage tile href uses, including
      # host overrides); otherwise the attribute name's host under the server
      # domain. It never follows `slug`.
      oidcDefaultLaunchUrl =
        name:
        if builtins.hasAttr name config.myCaddy.apps then
          "https://${config.myCaddy.apps.${name}.host}"
        else
          "https://${name}.${hostSpec.serverDomain}";

      # Typed provider/application/policy records rendered by the colocated
      # Python generator. `extraEntries` are raw YAML entry sequences spliced
      # before the generated records in the same blueprint file, preserving
      # custom scope mappings (`!KeyOf` references) and delete-before-create
      # ordering.
      oidcBlueprintSpec = appName: app: {
        name = appName;
        inherit (app)
          slug
          displayName
          authentikGroup
          clientType
          publicClient
          grantTypes
          authenticationFlow
          authorizationFlow
          invalidationFlow
          signingKey
          accessCodeValidity
          accessTokenValidity
          refreshTokenValidity
          subMode
          issuerMode
          openInNewTab
          metaIcon
          launchUrl
          ;
        propertyMappings = map (m: { inherit (m) managed keyOf; }) app.propertyMappings;
        redirectUris = map (u: { inherit (u) matchingMode url; }) app.redirectUris;
      };

      # Pre-render one app's blueprint dir at the contribution site: generate
      # the provider/application/policy YAML from the typed options, splice in
      # any raw extra entries, then substitute `@serverDomain@` →
      # `hostSpec.serverDomain`. Merging is a plain `cp -rL`; a merge-time sed
      # pass would mangle unrelated YAML (#154). Extra entry files are spliced
      # before generation so their comments and expressions stay untouched.
      renderedOidcBlueprintDir =
        appName: app:
        let
          spec = pkgs.writeText "${appName}-oidc-blueprint-spec.json" (
            builtins.toJSON (oidcBlueprintSpec appName app)
          );
          extraArgs = lib.concatMapStringsSep " " (p: "${p}") app.extraEntries;
        in
        pkgs.runCommandLocal "${appName}-blueprints-rendered"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            mkdir $out
            python3 ${./_authentik/render-oidc-blueprint.py} ${spec} \
              $out/${oidcBlueprintFileName appName} ${extraArgs}
            chmod -R u+w $out
            substituteInPlace $out/*.yaml \
              --replace-quiet '@serverDomain@' '${hostSpec.serverDomain}'
          '';

      homepageSubmodule = lib.types.submodule (_: {
        options = {
          group = lib.mkOption {
            type = lib.types.str;
            description = ''
              Homepage layout group this app appears under. Required:
              no implicit default — set this per app so tiles land in
              the right group instead of all defaulting to one place.
            '';
          };
          icon = lib.mkOption {
            type = lib.types.str;
            description = "homepage icon slug (resolves against dashboard-icons).";
          };
          description = lib.mkOption {
            type = lib.types.str;
            description = "Short blurb shown beneath the app on the homepage tile.";
          };
          widget = lib.mkOption {
            type = lib.types.nullOr (lib.types.attrsOf lib.types.unspecified);
            default = null;
            description = ''
              Optional homepage widget block. Passed through to the
              generated tile via `myHomepage.tiles.<name>.widget`. See
              https://gethomepage.dev/widgets/ for per-type fields.
            '';
          };
        };
      });

      # Restart units for an app's OIDC sops secret. Always bounces
      # authentik (so the worker sees the new placeholder when the
      # blueprint is re-applied); also bounces the app's own service
      # iff the app reads creds from its env file.
      oidcSecretRestartUnits =
        app: restartAuthentik ++ lib.optionals app.clientCredsInAppEnv app.appRestartUnit;

      mkOidcSecret = _appName: app: {
        inherit (hostSpec) sopsFile;
        restartUnits = oidcSecretRestartUnits app;
      };

      # Worker-side env lines for one OIDC app: `<APP>_OIDC_CLIENT_*`, the
      # names every OIDC blueprint references via `!Env`.
      oidcWorkerEnvLines =
        appName: app:
        let
          upper = lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] appName);
          idLine = "${upper}_OIDC_CLIENT_ID=${config.sops.placeholder."${appName}/oidc_client_id"}";
          secretLine = "${upper}_OIDC_CLIENT_SECRET=${
            config.sops.placeholder."${appName}/oidc_client_secret"
          }";
        in
        if app.publicClient then idLine + "\n" else idLine + "\n" + secretLine + "\n";

      oidcAppEnvContent =
        appName: app:
        let
          idLine = "${app.clientIdVar}=${config.sops.placeholder."${appName}/oidc_client_id"}";
          secretLine = "${app.clientSecretVar}=${config.sops.placeholder."${appName}/oidc_client_secret"}";
          credsBlock =
            if !app.clientCredsInAppEnv then
              ""
            else if app.publicClient then
              idLine + "\n"
            else
              idLine + "\n" + secretLine + "\n";
        in
        credsBlock + app.extraEnvLines;

      oidcWorkerEnvContent = lib.concatStrings (lib.mapAttrsToList oidcWorkerEnvLines oidcApps);

      # Stack upstream blueprints + every contributed dir + this module's
      # local set into a single real-file directory. Copy with `-L` to
      # dereference: authentik's `retrieve_file` calls
      # `Path(...).resolve()` on every blueprint and rejects anything
      # that resolves outside `blueprints_dir`, so `symlinkJoin` (top-level
      # entries are symlinks back to source store paths) makes every
      # apply fail with "Invalid blueprint path".
      #
      # `@serverDomain@` substitution is not done here. Each contributor
      # that uses the placeholder renders its own files first: OIDC app
      # blueprints go through `renderedOidcBlueprintDir` above;
      # `fwBlueprintDir` interpolates the domain via Nix strings. This
      # module's local `./authentik-blueprints/*.yaml` files don't
      # reference the placeholder, so they cp in unmodified.
      mergedBlueprints = pkgs.runCommandLocal "authentik-blueprints-merged" { } ''
        mkdir -p $out
        cp -rL ${config.services.authentik.authentikComponents.staticWorkdirDeps}/blueprints/. $out/
        ${lib.concatMapStringsSep "\n" (p: "cp -rL ${p}/. $out/") config.myAuthentik.extraBlueprints}
        cp -rL ${./authentik-blueprints}/. $out/
        chmod -R u+w $out
      '';
    in
    {
      imports = [
        inputs.authentik-nix.nixosModules.default
      ];

      options.myAuthentik = {
        extraBlueprints = lib.mkOption {
          type = lib.types.listOf lib.types.path;
          default = [ ];
          description = ''
            Extra blueprint directories or files to merge into authentik's
            blueprints_dir alongside the bundled defaults. Each entry is a
            path containing one or more *.yaml blueprint files. Other app
            modules can append their own blueprints here so each app stays
            self-contained.
          '';
        };

        forwardAuthApps = lib.mkOption {
          default = { };
          description = ''
            Apps gated by authentik forward-auth via Caddy. Each entry
            generates an authentik proxy provider + application + policy
            binding (default group: Infrastructure), plus a Caddy route
            and (optionally) a homepage tile. One blueprint owns the
            embedded outpost's `providers` list, so every forward-auth
            app on the host must register through this option rather than
            emitting its own outpost block. Declare nothing in
            `myCaddy.apps.<name>` for these; the route is generated.
          '';
          type = lib.types.attrsOf (
            lib.types.submodule (
              { name, ... }:
              {
                options = {
                  host = lib.mkOption {
                    type = lib.types.str;
                    default = "${name}.${hostSpec.serverDomain}";
                    defaultText = lib.literalExpression ''"<name>.''${hostSpec.serverDomain}"'';
                    description = ''
                      External hostname Caddy matches and authentik
                      enforces: exactly one ASCII name (Punycode for an
                      internationalized one), since the provider holds a
                      single `external_host`. Whitespace, quotes, a `*`
                      label, a trailing dot, a port or a placeholder fails
                      evaluation.
                    '';
                  };
                  upstream = lib.mkOption {
                    type = lib.types.nullOr (lib.types.submodule { options = caddyRoutes.upstreamOptions; });
                    default = null;
                    example = lib.literalExpression ''
                      {
                        port = 8043;
                        transport = {
                          tls = true;
                          insecureSkipVerify = true;
                          versions = [ "1.1" ];
                        };
                      }
                    '';
                    description = ''
                      The proxied backend: the same fields as
                      `myCaddy.apps.<name>.upstream`, rendered by the same
                      code. `port` with `host` (default `localhost`), or a
                      complete `url` such as one a producer publishes in
                      `myServiceEndpoints`. Its `headerUp`, `flushInterval`
                      and `transport` settings apply to every proxy the
                      route generates, gated and bypassed alike, since they
                      describe the backend rather than the client.

                      A `host` on another machine gives a service with no
                      caddy or authentik of its own (for example a
                      workstation's llama-server) TLS and SSO without
                      replicating the server stack. That hop is plaintext
                      HTTP over the LAN unless the upstream speaks TLS, so
                      only point one at a backend with its own auth on the
                      paths you bypass.

                      Set exactly one of `upstream`, `static` and
                      `staticRouteConfig`.
                    '';
                  };
                  displayName = lib.mkOption {
                    type = lib.types.str;
                    description = "Human-facing app name (authentik tile + homepage label).";
                  };
                  iconUrl = lib.mkOption {
                    type = lib.types.str;
                    default = "https://raw.githubusercontent.com/homarr-labs/dashboard-icons/main/png/${name}.png";
                    description = "Icon URL used on the authentik application tile.";
                  };
                  authentikGroup = lib.mkOption {
                    type = lib.types.str;
                    default = "Infrastructure";
                    description = ''
                      Authentik group whose members can access this app via
                      the policy binding. Defaults to Infrastructure (admin
                      tools); set to Users for end-user-facing apps.
                    '';
                  };
                  proxyConfig = lib.mkOption {
                    type = lib.types.lines;
                    default = "";
                    description = ''
                      Raw directives spliced into the gated `reverse_proxy`
                      body after `upstream`'s typed settings, for what they
                      cannot express: header_up with a modifier or a deletion, or
                      a directive Caddy accepts that has no typed field.
                      Only the authentik-gated branch gets it, never
                      `bypassAuthPaths`, so it suits rewriting X-authentik-*
                      headers (which bypassed requests don't carry) into the
                      names an app expects. A value that is only
                      `reverse_proxy <target>` fails evaluation.
                    '';
                  };
                  static = lib.mkOption {
                    type = lib.types.nullOr (lib.types.submodule { options = caddyRoutes.staticOptions; });
                    default = null;
                    description = ''
                      Serve the app as files from a directory after
                      forward-auth, instead of proxying to `upstream`: the same
                      fields as `myCaddy.apps.<name>.static`. The generated
                      Authentik provider, application, policy binding and
                      homepage tile are those of a proxied app.
                    '';
                  };
                  staticRouteConfig = lib.mkOption {
                    type = lib.types.nullOr lib.types.lines;
                    default = null;
                    description = ''
                      Raw Caddy directives serving a static app after
                      forward-auth, for file serving `static` cannot
                      express (several roots, rewrites, response headers).
                      Set exactly one of `upstream`, `static` and
                      `staticRouteConfig`.
                    '';
                  };
                  bypassAuthPaths = lib.mkOption {
                    type = lib.types.listOf lib.types.str;
                    default = [ ];
                    example = [
                      "/api/*"
                      "/ping"
                    ];
                    description = ''
                      Caddy `path` patterns that skip forward_auth and reach
                      the upstream directly. Use for apps that ship their
                      own API-key auth on a sub-path (sonarr/radarr at
                      /api/*, RSS calendars at /feed/*) so non-browser
                      clients can authenticate with the app's native scheme
                      instead of getting redirected to the authentik login
                      flow. Empty (default) gates every path through
                      authentik. Patterns follow Caddy `path` matcher
                      semantics: `/foo/*` is a prefix match on `/foo/`,
                      anything without a trailing `*` is an exact match.
                    '';
                  };
                  upstreamBearerEnvVar = lib.mkOption {
                    type = lib.types.nullOr lib.types.str;
                    default = null;
                    example = "LLAMA_API_KEY";
                    description = ''
                      Name of an environment variable in caddy's
                      EnvironmentFile holding a bearer token for the
                      upstream. When set, two things change:

                      * `bypassAuthPaths` additionally require an
                        `Authorization` header to be present, so the
                        bypass only applies to genuine API clients; and
                      * the authentik-gated branch injects
                        `Authorization: Bearer $${env.<VAR>}` upstream.

                      Use it for an upstream that enforces its own bearer
                      auth on every route, where the browser would
                      otherwise be prompted for a shared key it has
                      already earned by logging into authentik. It also
                      tightens the bypass: an unauthenticated request to
                      a bypassed path lands on authentik instead of
                      reaching the upstream at all.

                      The app module is responsible for stacking the
                      env file onto caddy, as the app module that front-ends the
                      upstream does.
                    '';
                  };
                  bypassBearerEnvVars = lib.mkOption {
                    type = lib.types.listOf lib.types.str;
                    default = [ ];
                    example = [
                      "LLAMA_API_KEY"
                      "LLAMA_SANDBOX_API_KEY"
                    ];
                    description = ''
                      Environment variables in caddy's EnvironmentFile,
                      each holding a token an API client may present on
                      `bypassAuthPaths`. Empty (the default) leaves the
                      token to the upstream. Requires
                      `upstreamBearerEnvVar`.

                      When set, caddy checks the token itself: a bypassed
                      request carrying `Bearer <one of these>` reaches the
                      upstream with `upstreamBearerEnvVar`'s token in its
                      place, and one carrying any other `Authorization`
                      gets a 401 from caddy. Use it for an upstream that
                      accepts only one key, when more than one client key
                      has to stay separately revocable.
                    '';
                  };
                  homepage = lib.mkOption {
                    type = lib.types.nullOr homepageSubmodule;
                    default = null;
                    description = ''
                      Homepage tile metadata. Set to null (default) to
                      skip generating a tile. When set, `group` is
                      required so the tile lands in the right section
                      instead of defaulting to a catch-all.
                    '';
                  };
                };
              }
            )
          );
        };

        oidcApps = lib.mkOption {
          default = { };
          description = ''
            Apps that authenticate against Authentik via OIDC directly
            (the app speaks OIDC; we do not use the embedded outpost).
            Each entry generates its provider, application and policy-binding
            blueprint from the typed fields below, plus a sops client ID
            secret and, unless `publicClient` is true, a client secret. It
            contributes the generated blueprint and adds credentials to the
            merged worker env file so blueprint `!Env` placeholders resolve.
            Read-only `issuerUrl`, `discoveryUrl`, `jwksUrl`, `logoutUrl`,
            `authorizeUrl`, `tokenUrl` and `userInfoUrl` publish the
            provider's Authentik endpoints for consumers.

            Each entry also declares a per-app env template. Apps that
            read OIDC credentials from their own database or UI set
            `clientCredsInAppEnv = false` to omit those credentials from
            the template; `extraEnvLines` still contributes its content.
          '';
          type = lib.types.attrsOf (
            lib.types.submodule (
              { name, config, ... }:
              {
                options = {
                  slug = lib.mkOption {
                    type = lib.types.strMatching "[a-z0-9][a-z0-9-]*";
                    default = name;
                    description = ''
                      Provider name, application slug and provider URL path
                      segment. Defaults to the attribute name; one lowercase
                      label of letters, digits and hyphens.
                    '';
                  };
                  clientType = lib.mkOption {
                    type = lib.types.enum [
                      "confidential"
                      "public"
                    ];
                    default = "confidential";
                    description = ''
                      OAuth2 provider `client_type`. Independent of
                      `publicClient`: this field renders the provider
                      attribute, while `publicClient` controls whether the
                      sops secret and app env carry a client secret.
                    '';
                  };
                  grantTypes = lib.mkOption {
                    type = lib.types.nullOr (
                      lib.types.nonEmptyListOf (
                        lib.types.enum [
                          "authorization_code"
                          "refresh_token"
                        ]
                      )
                    );
                    default = null;
                    description = ''
                      OAuth2 provider `grant_types`. `null` (the default)
                      omits the attribute from the blueprint; set
                      `[ "authorization_code" "refresh_token" ]` explicitly
                      for providers on authentik 2026.x. Grafana deliberately
                      leaves it unset, and setting it for Grafana is a
                      separately decidable compatibility change.
                    '';
                  };
                  propertyMappings = lib.mkOption {
                    type = lib.types.listOf (
                      lib.types.submodule {
                        options = {
                          managed = lib.mkOption {
                            type = lib.types.nullOr (
                              lib.types.enum [
                                "openid"
                                "email"
                                "profile"
                              ]
                            );
                            default = null;
                            description = ''
                              Stock authentik managed scope mapping
                              (`scope-openid`, `scope-email` or
                              `scope-profile`) referenced with `!Find`.
                            '';
                          };
                          keyOf = lib.mkOption {
                            type = lib.types.nullOr (lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]*");
                            default = null;
                            description = ''
                              Entry id of a custom scope mapping contributed
                              through `extraEntries`, referenced with
                              `!KeyOf`; its entry must precede the provider
                              in the generated blueprint.
                            '';
                          };
                        };
                      }
                    );
                    default = [
                      {
                        managed = "openid";
                      }
                      {
                        managed = "email";
                      }
                      {
                        managed = "profile";
                      }
                    ];
                    description = ''
                      Ordered provider `property_mappings`. Set exactly one of
                      `managed` and `keyOf` on each entry.
                    '';
                  };
                  authenticationFlow = lib.mkOption {
                    type = lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]*";
                    default = "default-authentication-flow";
                    description = "Authentik flow slug (`!Find`) for provider `authentication_flow`.";
                  };
                  authorizationFlow = lib.mkOption {
                    type = lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]*";
                    default = "default-provider-authorization-implicit-consent";
                    description = "Authentik flow slug (`!Find`) for provider `authorization_flow`.";
                  };
                  invalidationFlow = lib.mkOption {
                    type = lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]*";
                    default = "default-provider-invalidation-flow";
                    description = "Authentik flow slug (`!Find`) for provider `invalidation_flow`.";
                  };
                  signingKey = lib.mkOption {
                    type = lib.types.str;
                    default = "authentik Self-signed Certificate";
                    description = "Authentik certificate keypair name (`!Find`) for provider `signing_key`.";
                  };
                  redirectUris = lib.mkOption {
                    type = lib.types.nonEmptyListOf (
                      lib.types.submodule {
                        options = {
                          matchingMode = lib.mkOption {
                            type = lib.types.enum [
                              "strict"
                              "regex"
                            ];
                            default = "strict";
                            description = "Authentik redirect URI `matching_mode`.";
                          };
                          url = lib.mkOption {
                            type = lib.types.strMatching "[A-Za-z][A-Za-z0-9+.-]*://[^[:space:][:cntrl:]]+";
                            description = ''
                              Redirect URI to register. Write `@serverDomain@`
                              for this host's domain placeholder; it is
                              substituted when the blueprint is rendered.
                            '';
                          };
                        };
                      }
                    );
                    description = "OAuth2 provider redirect URIs, in order.";
                  };
                  accessCodeValidity = lib.mkOption {
                    type = lib.types.strMatching "[a-z]+=[0-9]+";
                    default = "minutes=1";
                    description = "Provider `access_code_validity`.";

                  };
                  accessTokenValidity = lib.mkOption {
                    type = lib.types.strMatching "[a-z]+=[0-9]+";
                    default = "minutes=10";
                    description = "Provider `access_token_validity`.";
                  };
                  refreshTokenValidity = lib.mkOption {
                    type = lib.types.strMatching "[a-z]+=[0-9]+";
                    default = "days=30";
                    description = "Provider `refresh_token_validity`.";
                  };
                  subMode = lib.mkOption {
                    type = lib.types.str;
                    default = "hashed_user_id";
                    description = "Provider `sub_mode`.";
                  };
                  issuerMode = lib.mkOption {
                    type = lib.types.str;
                    default = "per_provider";
                    description = "Provider `issuer_mode`.";
                  };
                  authentikGroup = lib.mkOption {
                    type = lib.types.str;
                    default = "Users";
                    description = ''
                      Authentik group for both the application's UI `group`
                      and its policy binding, whose members may access the
                      app. Defaults to Users; set Home or Infrastructure for
                      those groups.
                    '';
                  };
                  openInNewTab = lib.mkOption {
                    type = lib.types.bool;
                    default = true;
                    description = ''
                      Render `open_in_new_tab: true` on the application. Set
                      false to omit the attribute, keeping Authentik's default.
                    '';
                  };
                  metaIcon = lib.mkOption {
                    type = lib.types.nullOr lib.types.str;
                    default = oidcDefaultMetaIcon name config;
                    defaultText = lib.literalMD "the `homepage.icon` dashboard-icon PNG URL (or full URL as-is), or the attribute name's dashboard-icon PNG URL when `homepage` is null";
                    description = ''
                      Application `meta_icon` URL. Defaults from `homepage.icon`
                      or the attribute name; set `null` to omit the attribute.
                    '';
                  };
                  launchUrl = lib.mkOption {
                    type = lib.types.str;
                    default = oidcDefaultLaunchUrl name;
                    defaultText = lib.literalMD "`https://` plus this app's `myCaddy.apps.<name>.host` when the route exists, otherwise `https://<name>.<serverDomain>`";
                    description = ''
                      Application `meta_launch_url`. Defaults to the app's
                      registered `myCaddy.apps.<name>.host`, including host
                      overrides, and falls back to `<name>.<serverDomain>` when
                      no route is registered; it does not follow `slug`.
                    '';
                  };
                  extraEntries = lib.mkOption {
                    type = lib.types.listOf lib.types.path;
                    default = [ ];
                    description = ''
                      Paths to YAML files containing a sequence of extra
                      blueprint entries (for example a custom scope mapping
                      referenced by `propertyMappings.keyOf`, or a
                      `state: absent` migration record) prepended before the
                      generated provider/application/policy entries in this
                      app's blueprint file. Entries stay in the same
                      blueprint so `!KeyOf` references and delete-before-create
                      ordering work.
                    '';
                  };
                  appRestartUnit = lib.mkOption {
                    type = lib.types.listOf lib.types.str;
                    default = [ ];
                    description = ''
                      Systemd units to restart when the rendered per-app
                      env file changes. Empty (the default) requests no app
                      restarts from that template, so running consumers may
                      keep stale environment values. List every unit that
                      consumes the file. OIDC secret rotation separately
                      requests restarts of Authentik's own units.
                    '';
                  };
                  startupProbeUnits = lib.mkOption {
                    type = lib.types.listOf lib.types.str;
                    default = [ ];
                    description = ''
                      Units that probe the OIDC discovery URL at startup but
                      are not restarted by the per-app env file (e.g. bindery,
                      which keeps its OIDC config in its own database and
                      latches a failed discovery). They are ordered after
                      this app's blueprint-applied gate exactly like
                      `appRestartUnit`, without being restart targets.
                    '';
                  };
                  publicClient = lib.mkOption {
                    type = lib.types.bool;
                    default = false;
                    description = ''
                      True for OIDC public clients (PKCE, no
                      client_secret). When true, only oidc_client_id
                      is provisioned; client_secret is omitted from
                      both sops and the env files.
                    '';
                  };
                  clientCredsInAppEnv = lib.mkOption {
                    type = lib.types.bool;
                    default = true;
                    description = ''
                      Whether the per-app env file should include the
                      OIDC client_id (and client_secret unless
                      `publicClient`). Set to false when the app reads
                      these from its own database/UI rather than env.
                    '';
                  };
                  envFileName = lib.mkOption {
                    type = lib.types.str;
                    default = "${name}.env";
                    description = ''
                      Name of the sops template the per-app env file is
                      registered under. Reference it in the upstream
                      service via `config.sops.templates."<name>".path`.
                    '';
                  };
                  clientIdVar = lib.mkOption {
                    type = lib.types.str;
                    default = "OIDC_CLIENT_ID";
                    description = "Env var name the upstream image reads for the OIDC client id.";
                  };
                  clientSecretVar = lib.mkOption {
                    type = lib.types.str;
                    default = "OIDC_CLIENT_SECRET";
                    description = "Env var name the upstream image reads for the OIDC client secret.";
                  };
                  extraEnvLines = lib.mkOption {
                    type = lib.types.lines;
                    default = "";
                    description = ''
                      Extra `KEY=value` lines appended to the per-app
                      env file. Use this for db passwords, secret keys,
                      or inline-JSON env vars whose values come from
                      other sops placeholders. Whatever placeholders
                      this string references must be declared via
                      `extraSecrets`.
                    '';
                  };
                  extraSecrets = lib.mkOption {
                    type = lib.types.attrsOf lib.types.attrs;
                    default = { };
                    description = ''
                      Additional sops secret declarations merged into
                      sops.secrets. Use this for db passwords, signing
                      keys, etc. that the per-app env file references
                      via `extraEnvLines`.
                    '';
                  };
                  homepage = lib.mkOption {
                    type = lib.types.nullOr homepageSubmodule;
                    default = null;
                    description = ''
                      Homepage tile metadata. Set to null (default) to
                      skip generating a tile.
                    '';
                  };
                  displayName = lib.mkOption {
                    type = lib.types.str;
                    default = name;
                    description = ''
                      Human-facing app name (authentik tile + homepage
                      label). Defaults to the attribute name.
                    '';
                  };
                  issuerUrl = lib.mkOption {
                    type = lib.types.str;
                    readOnly = true;
                    default = "https://${authentikHost}/application/o/${config.slug}/";
                    defaultText = lib.literalMD "this provider's Authentik issuer URL, with its trailing slash";
                    description = ''
                      Read-only OIDC issuer URL for this app's provider,
                      including the per-provider trailing slash.
                    '';
                  };
                  discoveryUrl = lib.mkOption {
                    type = lib.types.str;
                    readOnly = true;
                    default = "https://${authentikHost}/application/o/${config.slug}/.well-known/openid-configuration";
                    defaultText = lib.literalMD "the provider discovery document URL";
                    description = "Read-only OIDC discovery document URL for this app's provider.";
                  };
                  jwksUrl = lib.mkOption {
                    type = lib.types.str;
                    readOnly = true;
                    default = "https://${authentikHost}/application/o/${config.slug}/jwks/";
                    defaultText = lib.literalMD "the provider JWKS URL";
                    description = "Read-only provider JWKS URL, with its trailing slash.";
                  };
                  logoutUrl = lib.mkOption {
                    type = lib.types.str;
                    readOnly = true;
                    default = "https://${authentikHost}/application/o/${config.slug}/end-session/";
                    defaultText = lib.literalMD "the provider end-session URL";
                    description = "Read-only provider logout endpoint URL, with its trailing slash.";
                  };
                  authorizeUrl = lib.mkOption {
                    type = lib.types.str;
                    readOnly = true;
                    default = "https://${authentikHost}/application/o/authorize/";
                    defaultText = lib.literalMD "this host's shared Authentik authorize URL";
                    description = "Read-only shared Authentik OIDC authorize endpoint URL.";
                  };
                  tokenUrl = lib.mkOption {
                    type = lib.types.str;
                    readOnly = true;
                    default = "https://${authentikHost}/application/o/token/";
                    defaultText = lib.literalMD "this host's shared Authentik token URL";
                    description = "Read-only shared Authentik OIDC token endpoint URL.";
                  };
                  userInfoUrl = lib.mkOption {
                    type = lib.types.str;
                    readOnly = true;
                    default = "https://${authentikHost}/application/o/userinfo/";
                    defaultText = lib.literalMD "this host's shared Authentik userinfo URL";
                    description = "Read-only shared Authentik OIDC userinfo endpoint URL.";
                  };
                };
              }
            )
          );
        };

        ldap = {
          enable = lib.mkEnableOption ''
            authentik's LDAP outpost. Renders the LDAP provider /
            application / ldapservice user blueprint, wires the
            worker-side bind password, and starts `services.authentik-ldap`
            against a runtime env file. The `authentik-ldap-token-fetcher`
            oneshot fetches the outpost's API token from the admin API at
            boot and writes `/run/authentik-ldap-token/env` for the outpost.
            This supports same-credentials login for apps whose native
            clients cannot follow OIDC redirects. See
            docs/runbooks/jellyfin.md for the bind setup.
          '';
        };
      };

      config = lib.mkMerge [
        {
          myRecovery.apps.authentik = {
            kind = "postgres";
            order = 0;
            units = [
              "authentik.service"
              "authentik-worker.service"
              "authentik-migrate.service"
            ];
            stateRefs = [
              {
                kind = "native";
                name = "authentik";
              }
            ];
            database = "authentik";
          };
        }
        {
          sops.secrets = builtins.listToAttrs (
            map (n: {
              name = "authentik/${n}";
              value = {
                inherit (hostSpec) sopsFile;
                restartUnits = restartAuthentik;
              };
            }) sopsSecretNames
          );

          # Authentik uses DynamicUser; real on-disk state (UI-uploaded
          # icons, certs, branding assets) lives at /var/lib/private/authentik.
          # Postgres dump covers blueprint-managed objects; this covers the
          # rest. Restic doesn't follow symlinks, so /var/lib/authentik
          # (a symlink) would capture only the link.
          # dynamicUser pins the preservation entry to systemd's on-disk
          # sentinel (nobody:nogroup 0755) so a tmpfiles re-setup on switch
          # can't hand the top-level directory back to root under the
          # running stack.
          myAppState.authentik = {
            stateDir = "/var/lib/private/authentik";
            dynamicUser = true;
          };

          # authentik-nix hardcodes DynamicUser=true across server/worker/
          # migrate (and the optional outpost units) with no exposed user
          # override. We can't cleanly pin a static UID without `mkForce`-ing
          # every unit and tracking the set as the flake evolves.
          #
          # On systemd 258+, DynamicUser + StateDirectory mounts the state
          # dir with `idmapped` (visible in /proc/<pid>/mountinfo). The
          # on-disk uid stays at a fixed sentinel (nobody/65534); the
          # kernel translates that to the dynamic uid (currently 65454)
          # inside the unit's mount namespace, so authentik sees files as
          # its own and writes new ones that land back at 65534 on disk.
          # When the invariant holds, no chown is needed.
          #
          # The hazard is state rewritten outside the idmapped mount: files
          # literally owned by 65454 on disk (what a `chown -R authentik`
          # run from the host's mount namespace writes). uid 65454 on disk
          # has no reverse mapping, so the kernel surfaces it as the
          # overflow uid (nobody) inside the namespace, and authentik can't
          # write to its own prometheus counters and wedges.
          #
          # Heal it in ExecStartPre, which runs inside the unit's mount
          # namespace after systemd has set up the idmap and registered the
          # dynamic uid with nss-systemd: `chown authentik:authentik`
          # through the idmapped mount writes the on-disk sentinel uid back.
          # Don't move this into a separate `Before=authentik.service`
          # unit: there nss-systemd has no record of the dynamic user, so
          # `id authentik`/chown can't resolve it. The `+` prefix runs as
          # root so the chown can cross arbitrary ownership boundaries.
          # Migrate runs Before=server/worker, so healing here covers the
          # stack, and a chown failure fails the unit instead of letting
          # authentik come up wedged.
          systemd.services.authentik-migrate.serviceConfig.ExecStartPre = [
            "+${pkgs.writeShellScript "authentik-state-chown" ''
              ${pkgs.coreutils}/bin/chown -R authentik:authentik /var/lib/private/authentik
            ''}"
          ];

          # Real readiness boundary for the authentik stack. The three
          # native units (server / worker / migrate) are all Type=simple,
          # so systemd considers them "active" as soon as the process
          # execs — long before Django finishes loading and answers HTTP.
          # Apps that fetch the OIDC discovery URL once at startup hit
          # the Go front-end on :9000, which proxies to a not-yet-listening
          # Django worker and surfaces 502 Bad Gateway. /-/health/ready/
          # returns 200 only after Django can answer, so probing it gives
          # dependents a real readiness gate.
          systemd.services.authentik-ready = {
            description = "Wait for authentik to serve 200 on /-/health/ready/";
            after = [
              "authentik.service"
              "authentik-worker.service"
            ];
            wants = [
              "authentik.service"
              "authentik-worker.service"
            ];
            # RemainAfterExit keeps this oneshot "active" after its first
            # success, so a deploy that restarts authentik.service but leaves
            # this unit untouched would leave a *stale* ready gate active —
            # dependents (After=authentik-ready) then start immediately against
            # a mid-restart authentik and hit 503 "authentik starting" on the
            # OIDC discovery URL and can crash-loop.
            # PartOf propagates authentik's stop/restart here, so the gate is
            # torn down with authentik and re-runs its poll before dependents
            # that restart in the same transaction proceed.
            partOf = [
              "authentik.service"
              "authentik-worker.service"
            ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              TimeoutStartSec = "180s";
            };
            script = ''
              until ${pkgs.curl}/bin/curl -fsS -o /dev/null \
                -m 3 http://localhost:${toString authentikPort}/-/health/ready/; do
                sleep 2
              done
            '';
          };

          # authentik-ready (above) is HTTP readiness only; per-app
          # blueprint-applied gates are rendered from `oidcApps` below.

          sops.templates."authentik.env" = {
            content = ''
              AUTHENTIK_SECRET_KEY=${config.sops.placeholder."authentik/secret_key"}
              AUTHENTIK_BOOTSTRAP_EMAIL=${config.sops.placeholder."authentik/bootstrap_email"}
              AUTHENTIK_BOOTSTRAP_PASSWORD=${config.sops.placeholder."authentik/bootstrap_password"}
              AUTHENTIK_BOOTSTRAP_TOKEN=${config.sops.placeholder."authentik/bootstrap_token"}
              IAN_PASSWORD=${config.sops.placeholder."authentik/ian_password"}
            '';
            restartUnits = restartAuthentik;
          };

          # Authentik's Redis is a cache and Celery broker only; durable
          # identity, configuration and blueprints live in PostgreSQL and are
          # re-applied/synced idempotently. See myAppStateAudit in
          # modules/system/app-state.nix.
          myAppStateAudit.exemptions.authentik-redis = {
            unit = "redis.service";
            directories = [ "/var/lib/redis" ];
            disposition = "disposable";
            reason = "Redis is a cache and Celery broker; durable identity, configuration and blueprints live in PostgreSQL and are re-applied/synced idempotently.";
          };

          services = {
            authentik = {
              enable = true;
              environmentFile = config.sops.templates."authentik.env".path;
              # createDatabase = true (default) adds authentik to the shared
              # postgres via ensureDatabases/ensureUsers and points the app at
              # the unix socket; DynamicUser=authentik + peer auth means no
              # role password is required.
              settings = {
                disable_startup_analytics = true;
                avatars = "initials";
                blueprints_dir = "${mergedBlueprints}";
              };
            };

            # Authentik defaults to redis://localhost:6379. Use the unnamed
            # NixOS redis instance (services.redis.servers."") so the default
            # config works as-is.
            redis.servers."" = {
              enable = true;
              port = 6379;
            };

            # Reusable snippet for protected apps on this host: a route
            # block can `import authentik_forward_auth` and the embedded
            # outpost gates the request. The /outpost.goauthentik.io/*
            # routes are reverse-proxied with `handle` (not `handle_path`)
            # so the path prefix is preserved when forwarded to authentik
            # — the outpost serves its login flow at the original URI.
            caddy.extraConfig = ''
              (authentik_forward_auth) {
                forward_auth localhost:${toString authentikPort} {
                  uri /outpost.goauthentik.io/auth/caddy
                  copy_headers X-authentik-username X-authentik-groups X-authentik-entitlements X-authentik-email X-authentik-name X-authentik-uid X-authentik-jwt X-authentik-meta-jwks X-authentik-meta-outpost X-authentik-meta-provider X-authentik-meta-app X-authentik-meta-version
                  trusted_proxies private_ranges
                }
                handle /outpost.goauthentik.io/* {
                  reverse_proxy localhost:${toString authentikPort}
                }
              }
            '';
          };

          myObservability = {
            logRuleGroups.authentik = lib.mkIf config.services.authentik.enable {
              groups = [
                {
                  name = "security-auth";
                  type = "vlogs";
                  interval = "5m";
                  extend.beforeRule = "HostAuthenticationFailure";
                  rules = [
                    {
                      # Ten failures per source leaves room for human retries
                      # while detecting a sustained credential-stuffing run;
                      # the observed 30-day baseline is zero. Tighten this
                      # threshold once MFA is enforced and the rule stops
                      # carrying the brute-force load on its own.
                      alert = "AuthentikRepeatedLoginFailures";
                      expr = ''
                        ${authentikLoginFailures}
                          | stats by (client_ip) count() as failures
                          | filter failures:>10
                      '';
                      labels.severity = "warning";
                      annotations = {
                        summary = "{{ $value }} failed authentik logins from {{ $labels.client_ip }}";
                        description = "authentik rejected {{ $value }} login attempts from {{ $labels.client_ip }} in 5 minutes (unknown username or wrong password). Every user is still single-factor, so treat a sustained run as a credential-stuffing attempt: check Events → Logins in the authentik UI for which accounts were targeted.";
                      };
                    }
                    {
                      # Distinct sources catches distributed attempts that stay
                      # under the per-source threshold. Human retries normally
                      # come from at most one or two addresses.
                      alert = "AuthentikDistributedLoginFailures";
                      expr = ''
                        ${authentikLoginFailures}
                          | stats count_uniq(client_ip) as sources
                          | filter sources:>5
                      '';
                      labels.severity = "critical";
                      annotations = {
                        summary = "Failed authentik logins from {{ $value }} distinct sources";
                        description = "authentik rejected logins from {{ $value }} distinct client IPs in 5 minutes. Spread across sources rather than concentrated, which is the shape of credential stuffing rather than one wrong password. Check Events → Logins in the authentik UI.";
                      };
                    }
                  ];
                }
              ];
            };

            monitoredSystemdUnits = lib.mkIf config.services.authentik.enable [
              "authentik(-worker|-migrate)?"
            ];

            # Scrape the unnamed Redis server above while it listens on TCP;
            # `default` is its stable label.
            redisScrapeTargets.authentik =
              let
                redis = config.services.redis.servers."";
              in
              lib.mkIf (redis.enable && redis.port != 0) {
                url = "redis://127.0.0.1:${toString redis.port}";
                instanceLabel = "default";
              };
          };

          myCaddy.apps.authentik = {
            host = authentikHost;
            upstream.port = authentikPort;
          };

          # User blueprints (names, emails, group bindings) live in the
          # private nix-secrets repo rather than this public flake.
          # Their `!Env IAN_PASSWORD` resolves from sops.templates."authentik.env".
          myAuthentik.extraBlueprints = [ "${inputs.nix-secrets}/authentik-blueprints" ];

          myHomepage.tiles.Authentik = {
            group = "Infrastructure";
            href = "https://${authentikHost}";
            icon = "authentik";
            description = "SSO";
          };
        }

        (lib.mkIf (fwApps != { }) {
          assertions = lib.concatLists (
            lib.mapAttrsToList (
              name: app:
              map
                (message: {
                  assertion = false;
                  inherit message;
                })
                (
                  forwardAuthRoute.problems name app
                  ++ forwardAuthRoute.routeOwnerProblems name app config.myCaddy.apps.${name}
                )
            ) fwApps
          );

          myAuthentik.extraBlueprints = [ fwBlueprintDir ];

          myCaddy.apps = lib.mapAttrs (_name: app: {
            inherit (app) host;
            routeConfig = forwardAuthRoute.routeConfig app;
          }) fwApps;

          myHomepage.tiles = lib.mapAttrs (
            _name: app:
            {
              inherit (app.homepage) group icon description;
              inherit (app) displayName;
              href = "https://${app.host}";
            }
            // lib.optionalAttrs (app.homepage.widget != null) {
              inherit (app.homepage) widget;
            }
          ) (lib.filterAttrs (_: app: app.homepage != null) fwApps);
        })

        (lib.mkIf (oidcApps != { }) {
          # Guard the gate's start-rate-limit opt-out (see the gate unit):
          # a re-introduced limit would fail the gate before its script runs.
          assertions =
            lib.mapAttrsToList (appName: _: {
              assertion = config.systemd.services.${blueprintGateName appName}.startLimitIntervalSec == 0;
              message = "${blueprintGateName appName} must set startLimitIntervalSec = 0 (shared-gate start-limit-hit, #682).";
            }) oidcApps
            ++ lib.mapAttrsToList (name: _: {
              assertion = builtins.hasAttr name config.myCaddy.apps;
              message = oidcHomepageRouteMessage name;
            }) oidcHomepageApps
            ++ lib.concatLists (
              lib.mapAttrsToList (
                appName: app:
                lib.imap0 (i: mapping: {
                  assertion = (mapping.managed != null) != (mapping.keyOf != null);
                  message = "myAuthentik.oidcApps.${appName}.propertyMappings[${toString i}]: set exactly one of `managed` and `keyOf`.";
                }) app.propertyMappings
              ) oidcApps
            );

          # OIDC client_id/_secret per app, plus any extras the app declares.
          sops.secrets =
            (lib.foldl' lib.mergeAttrs { } (
              lib.mapAttrsToList (
                appName: app:
                {
                  "${appName}/oidc_client_id" = mkOidcSecret appName app;
                }
                // lib.optionalAttrs (!app.publicClient) {
                  "${appName}/oidc_client_secret" = mkOidcSecret appName app;
                }
              ) oidcApps
            ))
            // (lib.foldl' lib.mergeAttrs { } (lib.mapAttrsToList (_: app: app.extraSecrets) oidcApps));

          # Per-app env file. Always declared (lazy) — apps that don't
          # need it (DB/UI-configured) end up with an empty file that
          # nothing references. Filtering eagerly here would force
          # `extraEnvLines` and create a cycle through sops.placeholder.
          sops.templates =
            (lib.mapAttrs' (
              appName: app:
              lib.nameValuePair app.envFileName {
                content = oidcAppEnvContent appName app;
                restartUnits = app.appRestartUnit;
              }
            ) oidcApps)
            //
            # ONE merged worker env file containing <APP>_OIDC_CLIENT_*
            # vars for every registered OIDC app — stacked once onto
            # authentik's units instead of N times.
            {
              "authentik-oidc-apps.env" = {
                content = oidcWorkerEnvContent;
                restartUnits = restartAuthentik;
              };
            };

          systemd.services = lib.mkMerge [
            {
              authentik.serviceConfig.EnvironmentFile = [
                config.sops.templates."authentik-oidc-apps.env".path
              ];
              authentik-worker.serviceConfig.EnvironmentFile = [
                config.sops.templates."authentik-oidc-apps.env".path
              ];
              authentik-migrate.serviceConfig.EnvironmentFile = [
                config.sops.templates."authentik-oidc-apps.env".path
              ];
            }
            # Per-app gate: wait for the worker to have APPLIED this app's
            # blueprint, not merely for Django to serve HTTP: the discovery
            # URL 404s until the app's application slug exists, and apps
            # that persist a failed startup probe (sparkyfitness writes a
            # slash-stripped issuer and NULL endpoints into its DB) stay
            # broken. One unit per app so a wedged blueprint delays only its
            # own app. It only helps a blueprint's *first* application on a
            # host; a changed blueprint already reads "successful", but its
            # discovery URL then already exists.
            #
            # Token handling and the degrade-never-fail contract are
            # documented in ./_authentik/blueprint-ready.sh. Delay bound: the
            # gate starts after authentik-ready (up to 180s), then polls for
            # at most its 120s budget, so a dependent is held ~300s at most
            # past authentik start; TimeoutStartSec is only a backstop.
            #
            # NO RemainAfterExit: the gate is active only while it polls, so
            # every start of a dependent (the app alone, or a switch) re-runs
            # it through Wants=. A degraded release is never cached as
            # "ready", and a restart after a verified apply costs one instant
            # request. Because the gate never stays active there is nothing
            # to go stale, so no PartOf is needed; an authentik restart in
            # the same transaction as an app restart orders the re-run after
            # authentik-ready (itself PartOf-restarted) and the worker.
            (lib.mapAttrs' (
              appName: _:
              lib.nameValuePair (blueprintGateName appName) {
                description = "Wait for authentik to apply the ${appName} blueprint";
                after = [
                  "authentik-ready.service"
                  "authentik.service"
                  "authentik-worker.service"
                ];
                wants = [
                  "authentik-ready.service"
                  "authentik.service"
                  "authentik-worker.service"
                ];
                # The gate is non-persistent (no RemainAfterExit), so every
                # dependent start re-runs it. Dependents sharing one gate
                # (paperless-ngx's four units) start in quick succession and
                # would trip systemd's default start rate limit (5 starts per
                # 10s), landing the gate in `failed` (start-limit-hit) before
                # its script runs. Disable the limit for the gate itself.
                startLimitIntervalSec = 0;
                environment = {
                  AUTHENTIK_HOST = "http://localhost:${toString authentikPort}";
                  BOOTSTRAP_TOKEN_FILE = config.sops.secrets."authentik/bootstrap_token".path;
                };
                serviceConfig = {
                  Type = "oneshot";
                  # The script's own 120s budget (+ <=one round) ends the
                  # wait and exits 0 with a journal warning; this backstop
                  # sits well above it so systemd never has to kill the
                  # unit into a failed state. Dependents `want` (not
                  # `require`) the gate, so they start after it and degrade
                  # to local auth.
                  TimeoutStartSec = "180s";
                  ExecStart = "${blueprintReady}/bin/authentik-blueprint-ready ${lib.escapeShellArgs (blueprintFiles appName)}";
                };
              }
            ) oidcApps)
            # Order every OIDC app's startup-probing units after its gate.
            # Apps with neither appRestartUnit nor startupProbeUnits get
            # nothing (empty genAttrs). Being UI-configured says where the creds
            # live, not when the app probes discovery: bindery probes at boot
            # and latches the failure, so it lists its unit in
            # startupProbeUnits. Check that behaviour before assuming a new
            # DB/UI app is race-immune.
            (lib.mkMerge (
              lib.mapAttrsToList (
                appName: app:
                lib.genAttrs (map (lib.removeSuffix ".service") (app.appRestartUnit ++ app.startupProbeUnits)) (_: {
                  after = [ "${blueprintGateName appName}.service" ];
                  wants = [ "${blueprintGateName appName}.service" ];
                })
              ) oidcApps
            ))
          ];

          myAuthentik.extraBlueprints = lib.mapAttrsToList renderedOidcBlueprintDir oidcApps;

          myHomepage.tiles = lib.mapAttrs (
            name: app:
            {
              inherit (app.homepage) group icon description;
              inherit (app) displayName;
              # Direct tile evaluation must report the same error as a host build.
              href = "https://${config.myCaddy.apps.${name}.host or (throw (oidcHomepageRouteMessage name))}";
            }
            // lib.optionalAttrs (app.homepage.widget != null) {
              inherit (app.homepage) widget;
            }
          ) oidcHomepageApps;
        })

        # LDAP outpost. Blueprint creates the LDAP provider + app +
        # outpost record; authentik auto-creates the outpost's SA user
        # and API token at save time. The `token_identifier` field on
        # the Outpost model is a computed property, not a writable DB
        # column, so the goauthentik/authentik#9711 workaround of
        # pre-creating the SA + token doesn't actually take effect.
        # We fetch the auto-generated token via the admin API in a
        # NixOS oneshot using the existing bootstrap token, and write
        # it to a runtime env file the outpost reads.
        (lib.mkIf ldapEnabled {
          sops.secrets."authentik/ldap_service_password" = {
            inherit (hostSpec) sopsFile;
            restartUnits = restartAuthentik;
          };

          # Worker-side env so `!Env LDAP_SERVICE_PASSWORD` resolves in
          # the blueprint (the worker is what applies blueprints).
          sops.templates."authentik-ldap-worker.env" = {
            content = ''
              LDAP_SERVICE_PASSWORD=${config.sops.placeholder."authentik/ldap_service_password"}
            '';
            restartUnits = restartAuthentik;
          };

          myAuthentik.extraBlueprints = [ ./authentik-blueprints-ldap ];

          systemd.services = {
            authentik.serviceConfig.EnvironmentFile = [
              config.sops.templates."authentik-ldap-worker.env".path
            ];
            authentik-worker.serviceConfig.EnvironmentFile = [
              config.sops.templates."authentik-ldap-worker.env".path
            ];
            authentik-migrate.serviceConfig.EnvironmentFile = [
              config.sops.templates."authentik-ldap-worker.env".path
            ];

            # Fetch the outpost's auto-generated API token via the
            # admin API (using the existing bootstrap token), and
            # render an env file the outpost reads. Polls until the
            # blueprint has applied and the outpost record exists.
            authentik-ldap-token-fetcher = {
              description = "Fetch authentik LDAP outpost API token and stage env file";
              after = [ "authentik-ready.service" ];
              wants = [ "authentik-ready.service" ];
              wantedBy = [ "authentik-ldap.service" ];
              before = [ "authentik-ldap.service" ];
              path = with pkgs; [
                curl
                jq
                coreutils
              ];
              serviceConfig = {
                Type = "oneshot";
                # Own a private RuntimeDirectory so the env file isn't
                # under authentik-ldap.service's RuntimeDirectory
                # (systemd wipes that one every time the outpost
                # restarts, taking our env file with it). The outpost
                # service reads from this path directly.
                RuntimeDirectory = "authentik-ldap-token";
                RuntimeDirectoryPreserve = "yes";
                RemainAfterExit = true;
                # bootstrap_token is owned by sops-nix as 0400; let
                # this oneshot read it (root, no special user).
                LoadCredential = "bootstrap_token:${config.sops.secrets."authentik/bootstrap_token".path}";
              };
              script =
                lib.replaceStrings
                  [
                    "@authentikPort@"
                    "@ldapPort@"
                  ]
                  [
                    (toString authentikPort)
                    (toString ldapPort)
                  ]
                  (builtins.readFile ./_authentik/ldap-token-fetcher.sh);
            };

            # The outpost reads AUTHENTIK_TOKEN at startup; bounce it
            # whenever the token-fetcher refreshes the env file.
            authentik-ldap = {
              after = [
                "authentik-ready.service"
                "authentik-ldap-token-fetcher.service"
              ];
              wants = [
                "authentik-ready.service"
                "authentik-ldap-token-fetcher.service"
              ];
            };
          };

          services.authentik-ldap = {
            enable = true;
            environmentFile = "/run/authentik-ldap-token/env";
          };
        })
      ];
    };
}
