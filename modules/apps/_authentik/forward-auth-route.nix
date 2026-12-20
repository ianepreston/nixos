# The Caddy route generated for one `myAuthentik.forwardAuthApps` entry, and
# the problems that make an entry invalid.
#
# Pure functions of `lib` and the caddy platform's typed route library
# (modules/system/_caddy/routes.nix), so modules/apps/authentik.nix renders
# every gated app through them and checks.caddy-routes tests the generated
# text and messages without a host. The backend (an `upstream` or a `static`
# root) is declared with the platform's fields; the auth gate, its bypasses
# and bearer handling, and their order stay here.
{ lib, caddyRoutes }:
let
  path = name: "myAuthentik.forwardAuthApps.${name}";
in
rec {
  # The one form `host` may take: a single ASCII hostname, compared
  # lowercased. An allowlist rather than a list of bad spellings: a
  # provider's `external_host` holds exactly one name, so anything else
  # (whitespace, quotes, a `*` label, a trailing dot, a port, a placeholder,
  # non-ASCII) is refused whether or not Caddy would parse it.
  isPlainHost = host: builtins.match "([a-z0-9-]+[.])+[a-z0-9-]+" (lib.toLower host) != null;

  # Assertion messages for the entry `name`, empty when it is valid.
  problems =
    name: app:
    let
      isStatic = app.static != null || app.staticRouteConfig != null;
    in
    lib.optional (!isPlainHost app.host) ''
      ${path name}.host: ${builtins.toJSON app.host} is not one plain
      hostname. Authentik's provider holds a single `external_host`, so
      write one ASCII name (Punycode for an internationalized one) with no
      whitespace, quotes, `*` label, trailing dot, port or placeholder.
    ''
    ++
      lib.optional
        (
          !(
            lib.count (x: x != null) [
              app.upstream
              app.static
              app.staticRouteConfig
            ] == 1
            && (
              !isStatic
              || (app.proxyConfig == "" && app.bypassAuthPaths == [ ] && app.upstreamBearerEnvVar == null)
            )
          )
        )
        ''
          ${path name}: set exactly one of `upstream`,
          `static` or `staticRouteConfig`; static routes cannot use
          `proxyConfig`, bypass paths, or an upstream bearer token.
        ''
    ++ lib.optionals (app.upstream != null) (
      caddyRoutes.upstreamProblems "${path name}.upstream" app.upstream
    )
    ++ lib.optional (caddyRoutes.isBareProxy app.proxyConfig) "${path name}.proxyConfig: a value that is only `reverse_proxy <target>` is a plain reverse proxy, and inside the generated `reverse_proxy` body it is not a valid directive; declare the backend and its settings with `upstream`."
    ++
      lib.optional
        (
          !(
            app.bypassBearerEnvVars == [ ] || (app.upstreamBearerEnvVar != null && app.bypassAuthPaths != [ ])
          )
        )
        ''
          ${path name}: `bypassBearerEnvVars` needs
          `upstreamBearerEnvVar` (the token the upstream receives) and
          `bypassAuthPaths` (where client tokens are checked).
        '';

  # Assertion messages for the `myCaddy.apps.<name>` route an entry
  # generates, given the route as the host evaluates it (`caddyApp`): any
  # other definition of that route merges into it (raw `routeConfig` lines
  # concatenate), which the route's exactly-one-body check cannot see.
  routeOwnerProblems =
    name: app: caddyApp:
    lib.optional (caddyApp.routeConfig != routeConfig app) ''
      ${path name}: the route `myCaddy.apps.${name}` is generated from this
      entry, and another definition changed it; declare nothing in
      `myCaddy.apps.${name}`.
    '';

  # The `routeConfig` body of the app's `myCaddy.apps` route.
  routeConfig =
    app:
    let
      upstream = caddyRoutes.upstreamTarget app.upstream;
      # When the upstream wants a bearer token, caddy supplies it on
      # behalf of the browser session authentik just vouched for.
      # Stacks with the typed upstream settings and proxyConfig rather
      # than replacing them.
      bearerHeader = lib.optionalString (
        app.upstreamBearerEnvVar != null
      ) "header_up Authorization \"Bearer {env.${app.upstreamBearerEnvVar}}\"";
      # The typed backend settings, for every generated proxy.
      backendBody = caddyRoutes.proxyBody app.upstream;
      joinBody = parts: lib.concatStringsSep "\n" (lib.filter (l: l != "") parts);
      gatedProxyBody = joinBody [
        bearerHeader
        backendBody
        app.proxyConfig
      ];
      bypassProxy =
        if backendBody == "" then
          "reverse_proxy ${upstream}"
        else
          ''
            reverse_proxy ${upstream} {
                ${backendBody}
              }'';
      bypassBearerProxyBody = joinBody [
        bearerHeader
        backendBody
      ];
      gatedBlock =
        if gatedProxyBody == "" then
          ''
            import authentik_forward_auth
            reverse_proxy ${upstream}
          ''
        else
          ''
            import authentik_forward_auth
            reverse_proxy ${upstream} {
              ${gatedProxyBody}
            }
          '';
      # A bare path list bypasses on path alone. With a bearer var set,
      # the bypass also requires the client to actually present an
      # Authorization header — otherwise a browser hitting /v1/* (the
      # web UI's own XHRs do) would skip authentik and then get a 401
      # from the upstream it had no token for.
      bypassMatcher =
        if app.upstreamBearerEnvVar == null then
          "@bypass_auth path ${lib.concatStringsSep " " app.bypassAuthPaths}"
        else if app.bypassBearerEnvVars == [ ] then
          ''
            @bypass_auth {
              path ${lib.concatStringsSep " " app.bypassAuthPaths}
              header Authorization *
            }''
        else
          # One `header` line per accepted token: values of the same
          # field are OR-ed. Caddy expands the placeholders at match
          # time, and an unset variable matches no real header.
          ''
            @bypass_auth {
              path ${lib.concatStringsSep " " app.bypassAuthPaths}
              ${lib.concatMapStringsSep "\n" (
                var: "header Authorization \"Bearer {env.${var}}\""
              ) app.bypassBearerEnvVars}
            }'';
      # With caddy checking client tokens, a bypassed request reaches
      # the upstream with the upstream's own token, and any other
      # token is refused here rather than passed through.
      bypassHandlers =
        if app.bypassBearerEnvVars == [ ] then
          ''
            handle @bypass_auth {
              ${bypassProxy}
            }''
        else
          ''
            handle @bypass_auth {
              reverse_proxy ${upstream} {
                ${bypassBearerProxyBody}
              }
            }
            @bypass_refused {
              path ${lib.concatStringsSep " " app.bypassAuthPaths}
              header Authorization *
            }
            handle @bypass_refused {
              respond "invalid API key" 401
            }'';
    in
    if app.static != null || app.staticRouteConfig != null then
      ''
        import authentik_forward_auth
        ${if app.static != null then caddyRoutes.renderStatic app.static else app.staticRouteConfig}
      ''
    else if app.bypassAuthPaths == [ ] then
      gatedBlock
    else
      # Split into two `handle` blocks: bypassAuthPaths reach the
      # upstream without forward_auth (the app's own auth scheme —
      # typically an API key — gates them); everything else still goes
      # through forward_auth. The typed `upstream` settings describe the
      # backend and apply to both; `proxyConfig` is applied only to the
      # gated block since its main use is forwarding X-authentik-*
      # headers, which don't exist on bypassed requests.
      ''
        ${bypassMatcher}
        ${bypassHandlers}
        handle {
          ${gatedBlock}
        }
      '';
}
