# Exercise the real OIDC tile renderer, including dormant app contributions.
{ inputs, ... }:
{
  perSystem =
    {
      pkgs,
      lib,
      system,
      ...
    }:
    let
      base = inputs.self.nixosConfigurations.tests-server.extendModules {
        modules = [ inputs.self.modules.nixos.bambuddy ];
      };
      extend = module: (base.extendModules { modules = [ module ]; }).config;
      tileApps = lib.filterAttrs (_: app: app.homepage != null) base.config.myAuthentik.oidcApps;
      expectedApps = [
        "actualbudget"
        "bambuddy"
        "bindery"
        "bookorbit"
        "grafana"
        "homeassistant"
        "komga"
        "lubelogger"
        "manyfold"
        "miniflux"
        "paperless-ngx"
        "seerr"
        "shelfmark"
        "sparkyfitness"
        "tandoor"
      ];
      routeFailures =
        cfg:
        map (a: a.message) (
          lib.filter (a: !a.assertion && lib.hasPrefix "myAuthentik.oidcApps." a.message) cfg.assertions
        );
      overridden = extend {
        myCaddy.apps.miniflux.host = lib.mkForce "feeds.fixture.example";
        # A tile opt-out must not require a route, even for a registered app.
        myAuthentik.oidcApps.fixture-no-tile = {
          redirectUris = [
            {
              url = "https://fixture-no-tile.example/callback";
            }
          ];
          homepage = null;
        };
      };
      expectedTiles = base.config.myHomepage.tiles // {
        miniflux = base.config.myHomepage.tiles.miniflux // {
          href = "https://feeds.fixture.example";
        };
      };
      missing = extend {
        myCaddy.apps = lib.mkForce (removeAttrs base.config.myCaddy.apps [ "miniflux" ]);
      };
      missingHref = builtins.tryEval (builtins.deepSeq missing.myHomepage.tiles.miniflux.href true);
      expectedFailure = "myAuthentik.oidcApps.miniflux.homepage requires myCaddy.apps.miniflux: register a matching Caddy route or set homepage = null to skip the tile.";
    in
    {
      checks = lib.optionalAttrs (system == "x86_64-linux") {
        authentik-oidc-homepage =
          assert lib.assertMsg (
            lib.attrNames tileApps == expectedApps
          ) "authentik-oidc-homepage: tile-bearing registration inventory differs";
          assert lib.assertMsg (lib.all (
            name: tileApps.${name}.homepage != null && base.config.myCaddy.apps ? ${name}
          ) expectedApps) "authentik-oidc-homepage: every tile-bearing OIDC app must register a Caddy route";
          assert lib.assertMsg (
            overridden.myHomepage.tiles == expectedTiles
          ) "authentik-oidc-homepage: the Caddy host override must change only the OIDC tile href";
          assert lib.assertMsg (
            routeFailures overridden == [ ]
          ) "authentik-oidc-homepage: the null-homepage opt-out must not require a Caddy route";
          pkgs.runCommand "authentik-oidc-homepage" { } ''touch "$out"'';

        authentik-oidc-homepage-missing-route =
          # Force assertions separately from the href: neither may depend on
          # the other, and the missing route must not cause a dependency cycle.
          assert lib.assertMsg (
            routeFailures missing == [ expectedFailure ]
          ) "authentik-oidc-homepage-missing-route: expected an actionable missing-route assertion";
          assert lib.assertMsg (
            !missingHref.success
          ) "authentik-oidc-homepage-missing-route: a tile without a route must fail evaluation";
          pkgs.runCommand "authentik-oidc-homepage-missing-route" { } ''touch "$out"'';
      };
    };
}
