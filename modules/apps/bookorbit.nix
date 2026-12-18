# BookOrbit - self-hosted ebook / audiobook / comic library + reader
# Container; not in nixpkgs (NestJS + Vue). PUID:PGID are pinned to
# server-${env}:servers for NFS UID alignment (the library lives on the
# Synology share under /mnt/content).
#
# Postgres via myPostgresApp (TCP + sops `bookorbit/db_password`). The
# app needs the `uuid-ossp`, `pg_trgm`, and `vector` (pgvector)
# extensions present in its database. None of the three are
# "trusted" extensions, so `CREATE EXTENSION` needs superuser — the
# bookorbit-db-extensions oneshot pre-creates them as the postgres
# superuser before the container starts (the app's own migrations then
# `CREATE EXTENSION IF NOT EXISTS` as no-ops).
#
# OIDC is configured in the app UI (Settings -> OIDC / SSO) and stored
# in bookorbit's own postgres, not via env — so this registers via
# myAuthentik.oidcApps with clientCredsInAppEnv = false. After first boot, complete the local
# admin setup (the SETUP_BOOTSTRAP_TOKEN is sent as the x-setup-token
# header by the setup wizard), then under Settings -> OIDC / SSO add a
# provider with:
#   Issuer:        https://authentik.<serverDomain>/application/o/bookorbit/
#   Client ID:     bookorbit/oidc_client_id     (in sops)
#   Client secret: bookorbit/oidc_client_secret (in sops)
# The blueprint provider strictly matches two redirect URIs: the web one,
# https://bookorbit.<serverDomain>/oauth2-callback, and bookorbit://oauth2-callback
# for the official iOS/watchOS app. The latter is compiled into the App Store
# binary, so NATIVE_REDIRECT_URI must stay unset here — overriding it only
# desynchronizes bookorbit's own allowlist from authentik's.
_: {
  flake.modules.nixos.bookorbit =
    {
      config,
      hostSpec,
      lib,
      ...
    }:
    let
      bookorbitHost = "bookorbit.${hostSpec.serverDomain}";
      # 3000 is grafana's on the server hosts; pick a free port and let
      # the container's PORT match it (publish + caddy + app all agree).
      port = 3017;
    in
    {
      myObservability.monitoredSystemdUnits = [ "podman-bookorbit" ];

      myRecovery.apps.bookorbit = {
        kind = "postgres";
        order = 50;
        units = [ "podman-bookorbit.service" ];
        stateRefs = [
          {
            kind = "container";
            name = "bookorbit";
          }
        ];
        database = "bookorbit";
        health.url = "http://127.0.0.1:3017/api/v1/health";
      };

      myPostgresApp.bookorbit.consumerService = [ "podman-bookorbit.service" ];

      myAuthentik.oidcApps.bookorbit = {
        blueprintsDir = ./bookorbit-blueprints;
        clientCredsInAppEnv = false;
        homepage = {
          group = "Consumption";
          icon = "bookorbit";
          description = "Ebook + audiobook library";
        };
        displayName = "BookOrbit";
      };

      sops = {
        # JWT_SECRET signs login tokens; SETUP_BOOTSTRAP_TOKEN gates the
        # one-time /auth/setup endpoint. Declared here so the env
        # template's placeholders resolve; restartUnits lives on the
        # template only.
        secrets."bookorbit/jwt_secret".sopsFile = hostSpec.sopsFile;
        secrets."bookorbit/setup_bootstrap_token".sopsFile = hostSpec.sopsFile;

        # DATABASE_URL embeds the role password, so it (and the two app
        # secrets) come through sops.templates rather than plain env.
        templates."bookorbit.env" = {
          content = ''
            DATABASE_URL=postgres://bookorbit:${
              config.sops.placeholder."bookorbit/db_password"
            }@${config.myContainerNetwork.default.hostAlias}:5432/bookorbit
            JWT_SECRET=${config.sops.placeholder."bookorbit/jwt_secret"}
            SETUP_BOOTSTRAP_TOKEN=${config.sops.placeholder."bookorbit/setup_bootstrap_token"}
          '';
          restartUnits = [ "podman-bookorbit.service" ];
        };
      };

      # Make the pgvector .so available to the shared cluster. uuid-ossp
      # and pg_trgm are bundled with the base postgresql package.
      services.postgresql.extensions = ps: [ ps.pgvector ];

      # Pre-create the three extensions in bookorbit's db as the postgres
      # superuser (none are trusted, so the unprivileged role can't).
      systemd.services.bookorbit-db-extensions = {
        description = "Create required postgres extensions in the bookorbit database";
        after = [
          "postgresql.service"
          "postgresql-setup.service"
          "bookorbit-db-password.service"
        ];
        requires = [ "postgresql.service" ];
        wants = [ "postgresql-setup.service" ];
        wantedBy = [ "podman-bookorbit.service" ];
        before = [ "podman-bookorbit.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "postgres";
          Group = "postgres";
        };
        script = ''
          set -euo pipefail
          ${config.services.postgresql.package}/bin/psql -d bookorbit -v ON_ERROR_STOP=1 <<'SQL'
          CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
          CREATE EXTENSION IF NOT EXISTS pg_trgm;
          CREATE EXTENSION IF NOT EXISTS vector;
          SQL
        '';
      };

      myContainerApp.bookorbit = {
        inherit port;
        linuxServer = true;
        stateDirs = [
          "/var/lib/containers/bookorbit"
          "/var/lib/containers/bookorbit/data"
        ];
        # Upstream compose's cap set: the entrypoint needs
        # CHOWN/DAC_OVERRIDE/FOWNER/SET[UG]ID to fix /data perms and drop
        # privileges. KILL goes beyond upstream (#1122): the image's
        # entrypoint is `tini -s --`, running as root, and the app runs as
        # PUID after su-exec. Without CAP_KILL root cannot signal another
        # uid, so on `podman stop` tini fails to forward SIGTERM ("Operation
        # not permitted"), exits 1, and node is SIGKILLed when the namespace
        # is torn down — never shut down cleanly, and the unit ends failed.
        capabilities = [
          "CHOWN"
          "DAC_OVERRIDE"
          "FOWNER"
          "KILL"
          "SETGID"
          "SETUID"
        ];
        # Once SIGTERM reaches node, NestJS (enableShutdownHooks) closes the
        # app and then re-raises the signal, so tini exits 128+15. That is
        # the clean-stop result; without it a successful `systemctl stop`
        # still leaves the unit failed and trips the recovery stop guard
        # (#1017). Anything else (tini's forwarding failure, a SIGKILL after
        # podman's stop timeout) stays a failure.
        cleanStopExitStatus = [ 143 ];
      };

      virtualisation.oci-containers.containers.bookorbit = {
        # Track the semver tag rather than the rolling `latest` / `sha-*`
        # tags so renovate PRs carry a version and changelog and a too-new
        # release can be held back; the digest pin keeps it reproducible.
        # renovate: datasource=docker depName=ghcr.io/bookorbit/bookorbit
        image = "ghcr.io/bookorbit/bookorbit:3.13.0@sha256:35efa51e56a50dc37df2d864da497395f3900cf8dd747ce8d8dc12e721b3d898";
        # The image starts as root (caps above), repairs /data ownership,
        # then drops to PUID:PGID. Don't set `user` — it short-circuits
        # the entrypoint's permission fix.
        volumes = [
          "/var/lib/containers/bookorbit/data:/data"
          "/mnt/content/books:/books"
          "/mnt/content/audiobooks:/audiobooks"
          "/mnt/content/Comics:/comics"
          "/mnt/content/books_intake:/data/book-dock"
        ];
        environment = {
          NODE_ENV = "production";
          PORT = toString port;
          APP_URL = "https://${bookorbitHost}";
          # authentik.<serverDomain> resolves to a private/LAN address on
          # this network; bookorbit rejects local issuer/discovery URLs
          # unless this is set. Trusted self-hosted IdP, so allow it.
          OIDC_ALLOW_LOCAL_ISSUERS = "true";
        };
        environmentFiles = [ config.sops.templates."bookorbit.env".path ];
        # Mirror the upstream compose hardening: read-only rootfs with a
        # tmpfs for /tmp; the minimal cap set is myContainerApp's
        # `capabilities` above.
        extraOptions = [
          "--init"
          "--read-only"
          "--tmpfs=/tmp"
          "--security-opt=no-new-privileges"
        ];
      };

      myCaddy.apps.bookorbit = {
        host = bookorbitHost;
        upstream.port = port;
      };

      # Published so other apps link to the library through its route,
      # while the container that serves it is declared.
      myServiceEndpoints.bookorbit =
        lib.mkIf (config.virtualisation.oci-containers.containers ? bookorbit)
          {
            url = "http://127.0.0.1:${toString port}";
            publicUrl = "https://${config.myCaddy.apps.bookorbit.host}";
            unit = "podman-bookorbit.service";
          };
    };
}
