# Miniflux - RSS reader
# Native NixOS module (services.miniflux).
#
# Postgres: createDatabaseLocally provisions the miniflux DB/role and
# connects over the unix socket via peer auth (DynamicUser=miniflux).
# No password to manage. Restic snapshots /var/backup/postgresql, so
# `services.postgresqlBackup` covers miniflux state automatically; the
# DynamicUser RuntimeDirectory has no persistent state to back up.
#
# OIDC against Authentik. CREATE_ADMIN=false because OAUTH2_USER_CREATION
# auto-provisions accounts on first login; admin user/password isn't
# needed. myAuthentik.oidcApps renders the per-app env file with
# OAUTH2_CLIENT_ID/SECRET.
_: {
  flake.modules.nixos.miniflux =
    {
      config,
      hostSpec,
      pkgs,
      ...
    }:
    let
      minifluxHost = "miniflux.${hostSpec.serverDomain}";
    in
    {
      myObservability.monitoredSystemdUnits = [ "miniflux" ];

      myRecovery.apps.miniflux = {
        kind = "postgres";
        order = 140;
        units = [ "miniflux.service" ];
        # Database-only: no on-disk miniflux state is declared or backed up.
        stateRefs = [ ];
        database = "miniflux";
        health.url = "http://127.0.0.1:8089/healthcheck";
      };

      myAuthentik.oidcApps.miniflux = {
        grantTypes = [
          "authorization_code"
          "refresh_token"
        ];
        redirectUris = [
          {
            matchingMode = "strict";
            url = "https://miniflux.@serverDomain@/oauth2/oidc/callback";
          }
        ];
        appRestartUnit = [ "miniflux.service" ];
        clientIdVar = "OAUTH2_CLIENT_ID";
        clientSecretVar = "OAUTH2_CLIENT_SECRET";
        homepage = {
          group = "Consumption";
          icon = "miniflux";
          description = "RSS reader";
        };
        displayName = "Miniflux";
      };

      services.miniflux = {
        enable = true;
        config = {
          LISTEN_ADDR = "127.0.0.1:8089";
          BASE_URL = "https://${minifluxHost}";
          CREATE_ADMIN = false;
          OAUTH2_PROVIDER = "oidc";
          OAUTH2_OIDC_DISCOVERY_ENDPOINT = config.myAuthentik.oidcApps.miniflux.issuerUrl;
          OAUTH2_OIDC_PROVIDER_NAME = "Authentik";
          OAUTH2_REDIRECT_URL = "https://${minifluxHost}/oauth2/oidc/callback";
          OAUTH2_USER_CREATION = 1;
          DISABLE_LOCAL_AUTH = 1;
          # Miniflux's default User-Agent
          # ("Mozilla/5.0 (compatible; Miniflux/x.y.z; +https://miniflux.app)")
          # trips CDN bot protection on some publishers (e.g. CBC/Akamai hangs
          # or resets the connection), so those feeds never fetch. The bare
          # "Miniflux/x.y.z" clears it while still identifying the client.
          # Upstream guidance: miniflux/v2#3236.
          HTTP_CLIENT_USER_AGENT = "Miniflux/${pkgs.miniflux.version}";
          # Once a feed hits the parsing-error limit (default 3) miniflux
          # stops auto-refreshing it until it is refreshed manually, so a
          # short upstream outage (e.g. a run of 502s) silently benches the
          # feed for good. 10 gives real outages room to resolve while still
          # surfacing feeds that are persistently dead.
          POLLING_PARSING_ERROR_LIMIT = 10;
        };
      };

      systemd.services.miniflux.serviceConfig.EnvironmentFile = [
        config.sops.templates."miniflux.env".path
      ];

      myCaddy.apps.miniflux = {
        host = minifluxHost;
        upstream.port = 8089;
      };
    };
}
