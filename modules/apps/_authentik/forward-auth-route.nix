# The Caddy route generated for one `myAuthentik.forwardAuthApps` entry, and
# the problems that make an entry invalid.
#
# Pure functions of `lib` and the caddy platform's typed route library
# (modules/system/_caddy/routes.nix), so modules/apps/authentik.nix renders
# every gated app through them and checks.caddy-routes tests the generated
# text and messages without a host. The backend (`port`/`upstreamHost` plus
# the typed `proxy` body, or a `static` root) is declared with the platform's
# fields; the auth gate, its bypasses and bearer handling, and their order
# stay here.
{ lib, caddyRoutes }:
{
  # Assertion messages for the entry `name`, empty when it is valid.
  problems =
    name: app:
    let
      isStatic = app.static != null || app.staticRouteConfig != null;
    in
    lib.optional
      (
        !(
          lib.count (x: x != null) [
            app.port
            app.static
            app.staticRouteConfig
          ] == 1
          && (
            !isStatic
            || (
              caddyRoutes.proxyBody app.proxy == ""
              && app.proxyConfig == ""
              && app.bypassAuthPaths == [ ]
              && app.upstreamBearerEnvVar == null
            )
          )
        )
      )
      ''
        myAuthentik.forwardAuthApps.${name}: set exactly one of `port`,
        `static` or `staticRouteConfig`; static routes cannot use
        upstream proxy settings, bypass paths, or an upstream bearer
        token.
      ''
    ++ caddyRoutes.proxyProblems "myAuthentik.forwardAuthApps.${name}.proxy" app.proxy
    ++ lib.optional (caddyRoutes.isBareProxy app.proxyConfig) "myAuthentik.forwardAuthApps.${name}.proxyConfig: a value that is only `reverse_proxy <target>` is a plain reverse proxy, and inside the generated `reverse_proxy` body it is not a valid directive; set `port` (and `upstreamHost`) for the upstream and `proxy` for its settings."
    ++
      lib.optional
        (
          !(
            app.bypassBearerEnvVars == [ ] || (app.upstreamBearerEnvVar != null && app.bypassAuthPaths != [ ])
          )
        )
        ''
          myAuthentik.forwardAuthApps.${name}: `bypassBearerEnvVars` needs
          `upstreamBearerEnvVar` (the token the upstream receives) and
          `bypassAuthPaths` (where client tokens are checked).
        '';

  # The `routeConfig` body of the app's `myCaddy.apps` route.
  routeConfig =
    app:
    let
      upstream = "${app.upstreamHost}:${toString app.port}";
      # When the upstream wants a bearer token, caddy supplies it on
      # behalf of the browser session authentik just vouched for.
      # Stacks with `proxy` and proxyConfig rather than replacing them.
      bearerHeader = lib.optionalString (
        app.upstreamBearerEnvVar != null
      ) "header_up Authorization \"Bearer {env.${app.upstreamBearerEnvVar}}\"";
      # The typed backend settings, for every generated proxy.
      backendBody = caddyRoutes.proxyBody app.proxy;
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
      # through forward_auth. The typed `proxy` settings describe the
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
