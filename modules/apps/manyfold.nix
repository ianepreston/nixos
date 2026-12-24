# Manyfold - 3D model library manager (Rails + sidekiq + postgres + redis)
# Container; not in nixpkgs. Single-image setup: the
# upstream image runs the web app and both sidekiq workers under s6,
# so no separate worker container is needed (see the upstream
# Procfile: rails / default_worker / performance_worker).
#
# Auth via myAuthentik.oidcApps: manyfold speaks OIDC natively
# (OIDC_CLIENT_ID/_SECRET/_ISSUER/_NAME). FORCE_OIDC=enabled
# disables local-account login so authentik is the only way in — there
# are no local users in either instance. The client_id/_secret land in
# manyfold's env file (clientCredsInAppEnv default true); the issuer and
# button name are plain non-secret container env. The blueprint pins the
# redirect URI to manyfold's fixed callback path
# (/users/auth/openid_connect/callback).
#
# Postgres via myPostgresApp (TCP + sops password — Rails apps read
# DATABASE_PASSWORD from env, no peer-auth path). Redis is a per-app
# named NixOS instance on 6380 — authentik already owns the unnamed
# instance on 6379, and sidekiq is heavy enough on redis that a
# shared logical DB is worse isolation than just running a second
# server. Binds 0.0.0.0 so the container can reach it via
# `myContainerNetwork.default.hostAlias`; same pattern as
# mariadb/postgres in this repo. Host firewall blocks 6380 on
# external NICs and the bridge interface is in trustedInterfaces (see
# oci-containers.nix), so the practical surface is loopback + the
# bridge.
#
# Model library lives on the NFS share at /mnt/content/3d-models and
# the container PUID/PGID are pinned to server-${env}:servers so NFS
# UID checks pass. Container state (uploaded thumbnails, indices) is
# under /var/lib/containers/manyfold and rides the standard restic
# preservation; the NFS share itself is backed up by the NAS.
_: {
  flake.modules.nixos.manyfold =
    {
      config,
      hostSpec,
      lib,
      ...
    }:
    let
      manyfoldHost = "manyfold.${hostSpec.serverDomain}";
      port = 3214;
      redisPort = 6380;
      pg = config.myPostgresApp.manyfold;
    in
    {
      myObservability.monitoredSystemdUnits = [ "podman-manyfold" ];

      myRecovery.apps.manyfold = {
        kind = "postgres";
        order = 120;
        units = [ "podman-manyfold.service" ];
        stateRefs = [
          {
            kind = "container";
            name = "manyfold";
          }
        ];
        inherit (pg.connection) database;
      };

      myPostgresApp.manyfold.consumerService = [ "podman-manyfold.service" ];

      # SECRET_KEY_BASE signs browser cookies; the upstream docs ask
      # for a 128-char random hex string. Lives alongside the DB
      # password in the host's sops yaml. No restartUnits here — the
      # oidcApps-generated manyfold.env template references this
      # placeholder and re-renders (bouncing podman-manyfold via its
      # own restartUnits) whenever the secret changes.
      sops.secrets."manyfold/secret_key_base" = {
        inherit (hostSpec) sopsFile;
      };

      # DATABASE_PASSWORD and SECRET_KEY_BASE ride along in the
      # oidcApps-generated env file.
      myAuthentik.oidcApps.manyfold = {
        extraEntries = [ ./manyfold-blueprints/extra.yaml ];
        grantTypes = [
          "authorization_code"
          "refresh_token"
        ];
        propertyMappings = [
          { managed = "openid"; }
          { keyOf = "scope-manyfold-email"; }
          { managed = "profile"; }
        ];
        redirectUris = [
          {
            matchingMode = "strict";
            url = "https://manyfold.@serverDomain@/users/auth/openid_connect/callback";
          }
        ];
        appRestartUnit = [ "podman-manyfold.service" ];
        displayName = "Manyfold";
        extraEnvLines = ''
          DATABASE_PASSWORD=${config.sops.placeholder.${pg.secretName}}
          SECRET_KEY_BASE=${config.sops.placeholder."manyfold/secret_key_base"}
        '';
        homepage = {
          group = "Home";
          icon = "manyfold";
          description = "3D model library";
        };
      };

      # Manyfold terminates OIDC/login itself, so its upstream reverse-proxy
      # docs require these SSL-termination headers on a proxied HTTPS setup;
      # without X-Forwarded-Ssl/-Port in particular manyfold emits CORS
      # origin errors. Caddy preserves the inbound Host and sets
      # X-Forwarded-For / X-Forwarded-Proto by default; the four below are
      # what manyfold additionally documents as required.
      myCaddy.apps.manyfold = {
        host = manyfoldHost;
        upstream = {
          inherit port;
          headerUp = [
            {
              name = "X-Forwarded-Ssl";
              value = "on";
            }
            {
              name = "X-Forwarded-Proto";
              value = "https";
            }
            {
              name = "X-Forwarded-Port";
              value = "443";
            }
            {
              name = "X-Forwarded-Host";
              value = manyfoldHost;
            }
          ];
        };
      };

      # Not preserved; see myAppStateAudit in modules/system/app-state.nix.
      # profiles/server.nix calls the sidekiq queue ephemeral, but nobody
      # has decided that losing queued jobs on reboot is fine.
      myAppStateAudit.exemptions.manyfold-redis = {
        unit = "redis-manyfold.service";
        directories = [ "/var/lib/redis-manyfold" ];
        disposition = "pending";
        reason = "StateDirectory ownership decision pending; preserve it with `myAppState` or re-declare it `disposable` with the reason.";
      };

      # Own instance rather than a logical DB on authentik's redis; see the
      # header for why and for the network exposure.
      services.redis.servers.manyfold = {
        enable = true;
        port = redisPort;
        bind = "0.0.0.0";
        # Disable protected-mode: redis refuses non-loopback connections
        # when bind != 127.0.0.1 and no password is set. We rely on the
        # host firewall + podman0 trustedInterfaces instead — same trust
        # model the postgres/mariadb instances use on this host.
        settings.protected-mode = "no";
      };

      # Scraped over loopback while the server above listens on TCP.
      myObservability.redisScrapeTargets.manyfold =
        let
          redis = config.services.redis.servers.manyfold;
        in
        lib.mkIf (redis.enable && redis.port != 0) {
          url = "redis://127.0.0.1:${toString redis.port}";
          instanceLabel = "manyfold";
        };

      myContainerApp.manyfold = {
        inherit port;
        linuxServer = true;
        stateDirs = [
          "/var/lib/containers/manyfold"
          "/var/lib/containers/manyfold/config"
        ];
      };

      virtualisation.oci-containers.containers.manyfold = {
        # renovate: datasource=docker depName=ghcr.io/manyfold3d/manyfold
        image = "ghcr.io/manyfold3d/manyfold:0.156.0";
        # The image runs an s6 supervisor as root and gosus down to
        # PUID:PGID for the rails + sidekiq processes. Don't set
        # `user` here — it would short-circuit the entrypoint.
        volumes = [
          "/var/lib/containers/manyfold/config:/config"
          "/mnt/content/3d-models:/models"
        ];
        environment = {
          DATABASE_ADAPTER = "postgresql";
          DATABASE_HOST = pg.connection.containerHost;
          DATABASE_PORT = toString pg.connection.port;
          DATABASE_USER = pg.connection.user;
          DATABASE_NAME = pg.connection.database;

          REDIS_URL = "redis://${config.myContainerNetwork.default.hostAlias}:${toString redisPort}/0";

          MULTIUSER = "enabled";
          HTTPS_ONLY = "enabled";
          PUBLIC_HOSTNAME = manyfoldHost;
          PUBLIC_PORT = "443";

          # OIDC_ISSUER is authentik's per-provider issuer; the matching
          # /.well-known/openid-configuration lives directly under it.
          OIDC_ISSUER = config.myAuthentik.oidcApps.manyfold.issuerUrl;
          OIDC_NAME = "Authentik";
          FORCE_OIDC = "enabled";
        };
        environmentFiles = [ config.sops.templates."manyfold.env".path ];
      };
    };
}
