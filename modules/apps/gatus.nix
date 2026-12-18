# Gatus - blackbox endpoint monitoring + public status page.
#
# Native services.gatus. Complements the white-box metrics stack in
# modules/system/observability.nix (see #128 for what each catches).
#
# Two hostnames, one listener; the difference is purely the Caddy route:
#   * gatus.<domain>  — forward-auth gated (Infrastructure group).
#   * status.<domain> — public read-only status page, NO auth. Load-bearing:
#                       if authentik is what broke, the status page must
#                       still be reachable to show it.
#
# Probes hit https://<app>.<serverDomain> from outside Caddy, without
# following redirects, and assert:
#   * [STATUS] == any(200, 301, 302, 307, 308). Forward-auth apps answer 302
#     to the outpost, which *is* healthy (Caddy → forward_auth → outpost is
#     alive); apps redirecting from their own handler pick their own code
#     (seerr: 307). Anything else trips.
#   * [RESPONSE_TIME] < 2000ms.
# Certificate lifetime is NOT asserted on these; see `certEndpoints`.
#
# The endpoint list is derived from `config.myCaddy.apps`, which includes
# gatus's own admin route and authentik.
#
# Alerts: gatus exposes /metrics, VictoriaMetrics scrapes it, and a
# `gatus_results_endpoint_success == 0` rule in
# modules/system/victoriametrics.nix fires into alertmanager → discord.
#
# Not asserted: the forward-auth redirect *target* (`[HEADERS].Location`),
# since the exact URL depends on embedded outpost state.
_: {
  flake.modules.nixos.gatus =
    {
      config,
      hostSpec,
      lib,
      ...
    }:
    let
      port = 8084;
      uid = 894;
      gatusHost = "gatus.${hostSpec.serverDomain}";
      statusHost = "status.${hostSpec.serverDomain}";

      # Per-app HTTP probe via the external URL, so DNS + TLS + caddy
      # route + forward-auth are all on the path.
      #
      # Keep ignore-redirect: following the OIDC login flow costs five
      # extra requests per probe and was most of the host journal (#587).
      # Side effect: connections are pooled forever, so these probes
      # report a stale certificate (#758) — hence `certEndpoints`.
      mkAppEndpoint = name: app: {
        inherit name;
        group = "apps";
        url = "https://${app.host}";
        interval = "60s";
        conditions = [
          "[STATUS] == any(200, 301, 302, 307, 308)"
          "[RESPONSE_TIME] < 2000"
        ];
        client = {
          timeout = "10s";
          ignore-redirect = true;
        };
      };

      # Meta-monitoring: if healthchecks.io or discord broke, the
      # alertmanager → discord path can't report it.
      externalEndpoints = [
        {
          name = "healthchecks-io";
          group = "external";
          url = "https://healthchecks.io/";
          interval = "5m";
          conditions = [
            "[STATUS] == 200"
          ];
          client.timeout = "10s";
        }
        {
          name = "discord";
          group = "external";
          url = "tcp://discord.com:443";
          interval = "5m";
          conditions = [
            "[CONNECTED] == true"
          ];
          client.timeout = "10s";
        }
      ];

      # Certificate lifetime, measured on a guaranteed-fresh connection.
      #
      # Don't assert certs on the HTTP probes: gatus reads the cert off
      # `response.TLS`, which on a reused keep-alive connection is the
      # original handshake's, and its transport pools connections for the
      # process lifetime with no setting to change that (#758). `tls://`
      # dials and closes per probe, so a *successful* probe can't report a
      # superseded certificate. A *failing* probe leaves the gauge at its
      # last good value; GatusEndpointDown covers that case.
      #
      # One endpoint per certificate: caddy serves one `*.${serverDomain}`
      # wildcard for every app host (../system/caddy.nix). Probe `status.`
      # because it is unauthenticated, so nothing can gate it. Not the bare
      # serverDomain: the wildcard doesn't cover the apex and caddy fails
      # the handshake.
      #
      # 336h: at 14d left, ACME renewal has been failing for two weeks.
      #
      # Named for the domain because CertificateExpiringSoon reaches discord
      # without a host label (../system/alertmanager.nix), so `name` is what
      # identifies the host. Gatus sanitizes the dots out of the key.
      certEndpoints = [
        {
          name = hostSpec.serverDomain;
          group = "certs";
          url = "tls://${statusHost}:443";
          interval = "60s";
          conditions = [
            "[CONNECTED] == true"
            "[CERTIFICATE_EXPIRATION] > 336h"
          ];
          client.timeout = "10s";
        }
      ];

      appEndpoints = lib.mapAttrsToList mkAppEndpoint config.myCaddy.apps;

      gatusSettings = {
        web.port = port;
        # Loopback only; caddy handles TLS and exposure.
        web.address = "127.0.0.1";

        # Scraped by modules/system/victoriametrics.nix (see the header).
        metrics = true;

        # Uptime history survives restarts; inside the StateDirectory.
        storage = {
          type = "sqlite";
          path = "/var/lib/gatus/data.db";
        };

        ui = {
          title = "${hostSpec.hostName} status";
          header = "Homelab status";
        };

        endpoints = appEndpoints ++ externalEndpoints ++ certEndpoints;
      };
    in
    {
      # Static uid/gid so preserved /var/lib/gatus ownership stays correct
      # across ephemeral-root boots; DynamicUser can reshuffle the uid.
      users.users.gatus = {
        inherit uid;
        group = "gatus";
        isSystemUser = true;
      };
      users.groups.gatus.gid = uid;

      myObservability.monitoredSystemdUnits = lib.mkIf config.services.gatus.enable [ "gatus" ];

      services.gatus = {
        enable = true;
        settings = gatusSettings;
      };

      # Static user instead of DynamicUser; re-add the hardening
      # DynamicUser implies. Upstream's CAP_NET_RAW (for ICMP probes) is
      # kept.
      systemd.services.gatus.serviceConfig = {
        DynamicUser = lib.mkForce false;
        User = "gatus";
        Group = "gatus";
        StateDirectory = "gatus";
        RemoveIPC = true;
        ProtectHome = "read-only";
        RestrictSUIDSGID = true;
      };

      # Admin host: forward-auth gated, full UI access.
      myAuthentik.forwardAuthApps.gatus = {
        host = gatusHost;
        inherit port;
        displayName = "Gatus";
        # No homepage tile: the public status page below is the entry point.
      };

      # The listener, whose /metrics VictoriaMetrics' `gatus` job scrapes.
      myServiceEndpoints.gatus = lib.mkIf config.services.gatus.enable {
        url = "http://127.0.0.1:${toString port}";
        unit = "gatus.service";
      };

      # Public status host: same backend, no forward auth.
      myCaddy.apps.status = {
        host = statusHost;
        upstream.port = port;
      };

      myHomepage.tiles.Status = {
        group = "Infrastructure";
        href = "https://${statusHost}";
        icon = "gatus";
        description = "endpoint status";
      };

      myAppState.gatus = {
        stateDir = "/var/lib/gatus";
        user = "gatus";
        group = "gatus";
      };

      myRecovery.apps.gatus = {
        kind = "sqlite";
        order = 60;
        units = [ "gatus.service" ];
        stateRefs = [
          {
            kind = "native";
            name = "gatus";
          }
        ];
        sqliteOwner = "gatus";
      };

      # Quiesce the sqlite file before restic snapshots.
      mySqliteQuiesce.apps.gatus.databases = [
        "/var/lib/gatus/data.db"
      ];
    };
}
