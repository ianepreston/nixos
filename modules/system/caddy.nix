# Reverse proxy for server apps.
#
# Cert strategy: a single `*.${serverDomain}` virtualHost. Caddy issues
# one wildcard cert (DNS-01 via Cloudflare) and reuses it for every
# subdomain. Per-app vhosts would each trigger their own ACME order
# under the same registered domain (`ipreston.net`), and Let's Encrypt
# rate-limits to 50 certs/week per registered domain — full rebuilds
# of dev + prod can blow that on a single afternoon. The wildcard
# collapses the certificate count to one per server, no matter how
# many apps are added.
#
# App modules contribute routes via the `myCaddy.apps.<name>` option
# rather than `services.caddy.virtualHosts` directly. Each entry
# becomes a `@<name> host <fqdn>` matcher + `handle @<name> { ... }`
# block inside the wildcard vhost, so adding an app stays a one-attr
# declaration without leaking the routing layout into every module.
# The block body comes from exactly one of a typed `upstream`, a typed
# `static` root, or raw `routeConfig`; the typed fields and their
# renderers live in ./_caddy/routes.nix.
#
# App modules also contribute access-log exclusions through
# `myCaddy.accessLogExclusions.<name>`, rendered as named matchers before
# the routes and default 404 handler.
_: {
  flake.modules.nixos.caddy =
    {
      config,
      hostSpec,
      inputs,
      lib,
      pkgs,
      ...
    }:
    let
      sopsFolder = "${inputs.nix-secrets}/sops";
      caddyRoutes = import ./_caddy/routes.nix { inherit lib; };

      # Credential scrubbing, shared by every logger this module configures.
      #
      # Caddy redacts `Cookie` and `Authorization` itself and nothing else, and
      # the traffic here is not hypothetical — `bypassAuthPaths` (see
      # modules/apps/radarr.nix) exists precisely so non-browser clients
      # authenticate to `/api/*` through this proxy with their native key.
      # Unfiltered, 10.0% of 73.5k access records on hpp-1 carried a live
      # API key in the query string in plaintext, sabnzbd's among them.
      redactCredentials = ''
        fields {
          # Credential-bearing query params, case-insensitive: Jellyfin's
          # `api_key`, the *arr/sabnzbd `apikey`, and any `*token` /
          # `*secret` / `*password`. `api_?key` carries the literal "api"
          # so an innocent `monkey=` keeps its value; `token` and friends
          # are prefix-tolerant so `access_token` is covered too.
          #
          # Checked against every param name the pre-change log actually
          # contained (31 distinct over 73.5k records): `apikey` was the
          # only credential-shaped one, and this covers it. Deliberately
          # *not* covered is the OIDC `code=` — a single-use, PKCE-bound
          # authorization code already redeemed before the record is
          # queryable, and `code` is too generic a name to blanket-redact
          # without eating legitimate params.
          request>uri regexp "(?i)([?&][^=&]*(api_?key|token|secret|password)=)[^&]*" "''${1}REDACTED"

          # Vendor auth headers Caddy does not redact. Go canonicalises
          # header names, so `X-MediaBrowser-Token` is matched by the
          # capitalisation below, not by its wire spelling. Jellyfin accepts
          # all three of these, and `X-Emby-Authorization` carries the token
          # inside a `Token="..."` parameter rather than as the whole value.
          request>headers>X-Api-Key delete
          request>headers>X-Emby-Token delete
          request>headers>X-Emby-Authorization delete
          request>headers>X-Mediabrowser-Token delete
        }
      '';

      # Access-log sink: stderr, so records land in journald, which vector
      # tails (modules/system/vector.nix) into VictoriaLogs. They outlive
      # journald's cap and are queryable for VictoriaLogs' retention with no
      # state directory or rotation policy to own (#668, #669). This replaces
      # the NixOS module's default per-vhost file sink
      # (`output file ${logDir}/access-<host>.log`) rather than adding to it:
      # two loggers would log every request twice.
      #
      # vector ships the journal line as-is, so a record arrives as one opaque
      # JSON string in `_msg` rather than as columns — unlike the `fw_*` fields
      # vector's own pfsense transform produces. Add `unpack_json` to get
      # fields, e.g. client IPs for one app:
      #   _time:24h "http.log.access" | unpack_json
      #     | filter request.host:="jellyfin.${hostSpec.serverDomain}"
      #     | fields _time, request.client_ip, request.uri, status
      accessLogFormat = ''
        output stderr
        format filter {
          wrap json
          ${redactCredentials}
        }
      '';

      # The default logger handles everything that is not the access log —
      # notably `http.log.error`, which the access logger's `include` does not
      # cover. It writes the raw URI and headers of every failed request, so
      # without the same filter an app restart mid-poll persists an *arr key
      # in cleartext (the 502s in #669's measurement were exactly that shape).
      # `level ERROR` is the module's own default, restated because setting
      # this option replaces it.
      globalLogFormat = ''
        level ERROR
        format filter {
          wrap json
          ${redactCredentials}
        }
      '';

      # Safe Caddyfile tokens for app-contributed access-log exclusions.
      # `userAgent` is one `header` argument token and must contain a
      # non-`*` character so it cannot match every client's User-Agent;
      # `remoteIps` are exact dotted-quad addresses so no network, wildcard
      # or placeholder can widen the skip to other clients.
      accessLogUserAgent = lib.types.strMatching "[-A-Za-z0-9._*/+]*[-A-Za-z0-9._/+][-A-Za-z0-9._*/+]*";
      accessLogIpv4 =
        let
          octet = "(0|[1-9][0-9]?|1[0-9][0-9]|2[0-4][0-9]|25[0-5])";
        in
        lib.types.strMatching "${octet}\\.${octet}\\.${octet}\\.${octet}";
      accessLogMatcherName = "[A-Za-z0-9][A-Za-z0-9_-]*";
      accessLogExclusionsType = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            userAgent = lib.mkOption {
              type = accessLogUserAgent;
              description = ''
                `User-Agent` pattern for `header User-Agent <pattern>`,
                one Caddyfile token; `*` is Caddy's wildcard. Must contain
                at least one character other than `*`, so it cannot match
                every client's User-Agent.
              '';
            };
            remoteIps = lib.mkOption {
              type = lib.types.nonEmptyListOf accessLogIpv4;
              description = ''
                Exact client IPv4 addresses for `remote_ip <addr>...`,
                at least one. Networks, wildcards and placeholders are
                refused so the exclusion cannot cover other clients.
              '';
            };
          };
        }
      );

      # One named matcher per exclusion, rendered in name order. Both
      # predicates are mandatory by type; see `myCaddy.accessLogExclusions`
      # for the log-forgery rationale.
      renderAccessLogExclusion =
        name: exclusion:
        let
          matcher =
            if builtins.match accessLogMatcherName name != null then
              "@${name}Probe"
            else
              throw "myCaddy.accessLogExclusions: matcher name ${builtins.toJSON name} must be a Caddyfile identifier ([A-Za-z0-9][A-Za-z0-9_-]*).";
        in
        ''
          ${matcher} {
            header User-Agent ${exclusion.userAgent}
            remote_ip ${lib.concatStringsSep " " exclusion.remoteIps}
          }
          log_skip ${matcher}
        '';

      # Host ownership (see `myCaddy.apps.<name>.host`). A matcher lists
      # whitespace-separated Caddyfile tokens, which may be quoted. Caddy's
      # host matcher compares names case-insensitively, converts exact
      # Unicode names to Punycode, and lets a whole-label `*` stand for any
      # one label at that position. This check lowercases, strips quotes and
      # also treats a trailing dot as the same name, which can only report
      # more overlaps than Caddy would serve, never fewer. Anything it cannot
      # compare that way (non-ASCII, a port, a `{placeholder}`, a partial-label
      # `*`) fails closed instead of being guessed at.
      claims = lib.concatLists (
        lib.mapAttrsToList (
          name: app:
          map (token: {
            inherit name token;
            host = lib.removeSuffix "." (
              lib.toLower (
                let
                  quoted = builtins.match ''"(.*)"|`(.*)`'' token;
                in
                if quoted == null then token else lib.findFirst (q: q != null) "" quoted
              )
            );
          }) (lib.filter (t: lib.isString t && t != "") (builtins.split "[[:space:]]+" app.host))
        ) config.myCaddy.apps
      );
      comparable = c: builtins.match "(([a-z0-9_-]+|\\*)\\.)*([a-z0-9_-]+|\\*)" c.host != null;
      checked = lib.filter comparable claims;
      route = name: "myCaddy.apps.${lib.strings.escapeNixIdentifier name}";

      # Hosts one app lists twice, by this registry's comparison (case and a
      # trailing dot ignored); Caddy itself rejects only case-insensitive repeats.
      repeated = lib.concatLists (
        lib.mapAttrsToList (
          name: cs:
          lib.mapAttrsToList (host: _: { inherit name host; }) (
            lib.filterAttrs (_: same: lib.length same > 1) (lib.groupBy (c: c.host) cs)
          )
        ) (lib.groupBy (c: c.name) checked)
      );
      # The same host claimed by several apps.
      sharedHosts = lib.filterAttrs (_: names: lib.length names > 1) (
        lib.mapAttrs (_: cs: lib.unique (map (c: c.name) cs)) (lib.groupBy (c: c.host) checked)
      );
      # Distinct patterns of different apps that match a common host.
      overlaps =
        a: b:
        let
          la = lib.splitString "." a.host;
          lb = lib.splitString "." b.host;
        in
        a.name != b.name
        && a.host != b.host
        && lib.length la == lib.length lb
        && lib.all lib.id (lib.zipListsWith (x: y: x == y || x == "*" || y == "*") la lb);
      overlapping = lib.concatLists (
        lib.imap0 (
          i: a: map (b: { inherit a b; }) (lib.filter (overlaps a) (lib.drop (i + 1) checked))
        ) checked
      );

      # One body per route, its typed settings consistent, and no plain
      # reverse proxy hidden in raw text where the typed check can't see it.
      routeProblems =
        name: app:
        let
          path = route name;
          selected = lib.filter (x: x != null) [
            app.upstream
            app.static
            app.routeConfig
          ];
        in
        lib.optional (lib.length selected != 1)
          "${path}: set exactly one of `upstream`, `static` and `routeConfig` (${toString (lib.length selected)} set)."
        ++ lib.optionals (app.upstream != null) (
          caddyRoutes.upstreamProblems "${path}.upstream" app.upstream
        )
        ++
          lib.optional (app.routeConfig != null && caddyRoutes.isBareProxy app.routeConfig)
            "${path}.routeConfig: a body that is only `reverse_proxy <target>` is a plain reverse proxy; declare it with `${path}.upstream` and keep `routeConfig` for routing the typed fields cannot express.";

    in
    {
      options.myCaddy.accessLogExclusions = lib.mkOption {
        type = accessLogExclusionsType;
        default = { };
        description = ''
          App-contributed exclusions from the wildcard vhost's access log.
          Each entry `<name>` renders a named matcher `@<name>Probe`
          requiring both `header User-Agent <userAgent>` and `remote_ip
          <remoteIps...>`, followed by `log_skip @<name>Probe`. The matcher
          name must be a Caddyfile identifier
          (`[A-Za-z0-9][A-Za-z0-9_-]*`).

          Both predicates are required. A `User-Agent` is client-controlled,
          so on its own it would let any caller erase its own access record
          just by claiming the excluded client, defeating the forensics this
          logging exists for (#668). The source list is therefore a
          non-empty list of exact IPv4 addresses: no network, wildcard or
          placeholder can widen the skip to other clients (containers on the
          podman bridge, other LAN hosts), whose records stay logged. The
          contributor still supplies both values so non-probe requests from
          its own host are not skipped.
        '';
      };

      options.myCaddy.apps = lib.mkOption {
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
                    Hostnames matched for this app, whitespace-separated.
                    Defaults to <name>.<serverDomain>.

                    One owner per host: no request host may be matched by
                    two apps, since only one of their routes could ever be
                    served. Hosts are compared as Caddy matches them
                    (case-insensitively, a whole-label `*` matching any
                    one label), so `*.lab.<serverDomain>` and
                    `x.lab.<serverDomain>` in different apps fail
                    evaluation, as do a quoted and a bare spelling of one
                    name; a trailing dot is treated as the same name.
                    Write plain ASCII hostnames (Punycode for
                    internationalized names) with no port, placeholder or
                    partial-label wildcard: those cannot be compared and
                    fail evaluation. No intentional sharing is supported.
                    Known limit: a hostname containing a carriage return or
                    another control character is not detected as a
                    duplicate; don't write one.
                  '';
                };
                upstream = lib.mkOption {
                  type = lib.types.nullOr (lib.types.submodule { options = caddyRoutes.upstreamOptions; });
                  default = null;
                  example = lib.literalExpression "{ port = 8080; }";
                  description = ''
                    Reverse-proxy this app to one upstream: the common case.
                    Set exactly one of `upstream`, `static` and
                    `routeConfig`. A host Authentik gates is declared through
                    `myAuthentik.forwardAuthApps`, which generates this route;
                    don't declare it here too.
                  '';
                };
                static = lib.mkOption {
                  type = lib.types.nullOr (lib.types.submodule { options = caddyRoutes.staticOptions; });
                  default = null;
                  description = ''
                    Serve this app as files from a directory instead of an
                    upstream. Set exactly one of `upstream`, `static` and
                    `routeConfig`.
                  '';
                };
                routeConfig = lib.mkOption {
                  type = lib.types.nullOr lib.types.lines;
                  default = null;
                  description = ''
                    Raw Caddy directives for this app's `handle` block, for
                    routing `upstream` and `static` cannot express: several
                    `handle` blocks or upstreams on one host, request-body
                    limits, or routes generated by another platform (the
                    `myAuthentik.forwardAuthApps` gate). A body that is
                    only `reverse_proxy <target>` fails evaluation; declare
                    it with `upstream`. Set exactly one of `upstream`,
                    `static` and `routeConfig`.
                  '';
                };
              };
            }
          )
        );
        default = { };
        description = ''
          Apps routed via the wildcard `*.''${hostSpec.serverDomain}` virtualHost.
          One wildcard cert covers every entry here, so adding apps doesn't
          consume Let's Encrypt rate-limit budget.
        '';
      };

      config = {
        services.caddy = {
          enable = true;
          email = hostSpec.email.personal;
          # Caddy with the Cloudflare DNS plugin so the ACME DNS-01
          # challenge can create _acme-challenge TXT records. The hash
          # pins the xcaddy-vendored source tree the plugin list produces.
          # Dependency updates can move the plugin or Caddy itself, so CI
          # regenerates this on Renovate and weekly flake-update branches —
          # the `regen-hash:` marker names the attribute that has to be built
          # to learn it (see scripts/regen-fetch-hashes.sh and #625).
          package = pkgs.caddy.withPlugins {
            plugins = [
              # renovate: datasource=github-tags depName=caddy-dns/cloudflare
              "github.com/caddy-dns/cloudflare@v0.2.4"
            ];
            # regen-hash: nixosConfigurations.hpp-1.config.services.caddy.package.src
            hash = "sha256-rpvV/CHi6aqTqJbMtoSDuOUIENkhOdXwbOiXtOkJEmw=";
          };
          globalConfig = ''
            acme_dns cloudflare {env.CLOUDFLARE_API_TOKEN}
          '';

          # Scrub credentials from the error log too; see globalLogFormat.
          logFormat = globalLogFormat;

          virtualHosts."*.${hostSpec.serverDomain}" = {
            # Overrides the module's per-vhost default of a file sink under
            # `services.caddy.logDir`; see accessLogFormat above.
            logFormat = accessLogFormat;

            extraConfig =
              let
                body =
                  app:
                  if app.upstream != null then
                    caddyRoutes.renderUpstream app.upstream
                  else if app.static != null then
                    caddyRoutes.renderStatic app.static
                  else
                    app.routeConfig;
                mkRoute = name: app: ''
                  @${name} host ${app.host}
                  handle @${name} {
                    ${body app}
                  }
                '';
                exclusions = lib.concatStrings (
                  lib.mapAttrsToList renderAccessLogExclusion config.myCaddy.accessLogExclusions
                );
                routes = lib.concatStringsSep "\n" (lib.mapAttrsToList mkRoute config.myCaddy.apps);
              in
              ''
                ${exclusions}
                ${routes}
                handle {
                  respond "Unknown service" 404
                }
              '';
          };
        };

        # Caddy's admin endpoint, which also serves /metrics, at its built-in
        # address: `globalConfig` sets no `admin` option. Scraped by
        # VictoriaMetrics' `caddy` job.
        myServiceEndpoints.caddy-metrics = lib.mkIf config.services.caddy.enable {
          url = "http://127.0.0.1:2019";
          unit = "caddy.service";
        };

        sops.secrets."cloudflare/acme_token" = {
          sopsFile = "${sopsFolder}/server-shared.yaml";
          owner = "caddy";
          restartUnits = [ "caddy.service" ];
        };

        sops.templates."caddy.env" = {
          content = ''
            CLOUDFLARE_API_TOKEN=${config.sops.placeholder."cloudflare/acme_token"}
          '';
          owner = "caddy";
          restartUnits = [ "caddy.service" ];
        };

        systemd.services.caddy.serviceConfig.EnvironmentFile = [
          config.sops.templates."caddy.env".path
        ];

        assertions =
          lib.concatLists (
            lib.mapAttrsToList (
              name: app:
              map (message: {
                assertion = false;
                inherit message;
              }) (routeProblems name app)
            ) config.myCaddy.apps
          )
          ++ map (c: {
            assertion = false;
            message = "${route c.name}.host: `${c.token}` cannot be checked for overlapping claims; write a plain ASCII hostname (Punycode for internationalized names) with no port or placeholder, using `*` only as a whole label.";
          }) (lib.filter (c: !comparable c) claims)
          ++ map (r: {
            assertion = false;
            message = "${route r.name}.host: `${r.host}` is listed more than once in one matcher; this registry treats spellings differing only in case or a trailing dot as one host (stricter than Caddy, which rejects case-insensitive repeats).";
          }) repeated
          ++ lib.mapAttrsToList (host: names: {
            assertion = false;
            message = "myCaddy.apps: host `${host}` is claimed by ${
              lib.concatMapStringsSep ", " route names
            }; only one route per host can be served.";
          }) sharedHosts
          ++ map (o: {
            assertion = false;
            message = "myCaddy.apps: host `${o.a.host}` (${route o.a.name}) overlaps host `${o.b.host}` (${route o.b.name}); only one route per host can be served.";
          }) overlapping;

        networking.firewall.allowedTCPPorts = [
          80
          443
        ];
      };
    };
}
