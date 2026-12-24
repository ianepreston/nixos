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
# Alerts and the /metrics scrape policy are contributed through
# myObservability, with notifications through alertmanager → discord. Its
# Caddy route and probe access-log exclusion are contributed through myCaddy.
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

      myObservability = {
        monitoredSystemdUnits = lib.mkIf config.services.gatus.enable [ "gatus" ];

        scrapeJobs.gatus = lib.mkIf config.services.gatus.enable {
          targets = [ config.myServiceEndpoints.gatus.authority ];
          before = "vector";
          # Drop the cert-expiry gauge gatus publishes off its
          # HTTP probes. Gatus sets it for any HTTPS response,
          # independently of the endpoint's conditions, and on a
          # reused keep-alive connection it reports the
          # certificate from the original handshake — a value
          # that can be weeks out of date and counts down 1s/s
          # regardless (#758). The `certs` group's `tls://`
          # endpoints are the honest source; these series exist
          # only to be misread, so they do not reach storage.
          # Nothing else from the job is touched — in
          # particular `gatus_results_endpoint_success`, which
          # GatusEndpointDown reads, is unaffected.
          #
          # Deny-list the one lying producer by name rather than
          # keeping type="TLS": a `keep` here would apply to
          # every metric in the job, and only the HTTP and
          # STARTTLS/TLS code paths set a certificate at all.
          metricRelabelConfigs = [
            {
              sourceLabels = [
                "__name__"
                "type"
              ];
              regex = "gatus_results_certificate_expiration_seconds;HTTP";
              action = "drop";
            }
          ];
        };

        metricRuleGroups.gatus = lib.mkIf config.services.gatus.enable {
          groups = [
            {
              name = "homelab";
              extend.beforeRule = "PodmanImageStoreLarge";
              rules = [
                {
                  alert = "GatusEndpointDown";
                  expr = "gatus_results_endpoint_success == 0";
                  for = "3m";
                  labels.severity = "warning";
                  annotations = {
                    summary = "Gatus probe failing: {{ $labels.name }} ({{ $labels.group }})";
                    description = "Endpoint {{ $labels.name }} in group {{ $labels.group }} has been failing its gatus probe for 3m.";
                  };
                }
              ];
            }
            {
              name = "security";
              extend = { };
              rules = [
                {
                  # TLS probes open fresh connections; HTTP probes can expose a
                  # pooled connection's superseded certificate. Only our certs
                  # need renewal alerts: third-party TLS failures trip their
                  # endpoint probes. 21d leaves a week before certEndpoints'
                  # 14d condition fails, after Caddy's normal renewal window.
                  alert = "CertificateExpiringSoon";
                  expr = ''gatus_results_certificate_expiration_seconds{group="certs",type="TLS"} < 21 * 24 * 3600'';
                  for = "1h";
                  labels.severity = "warning";
                  annotations = {
                    summary = "TLS certificate for {{ $labels.name }} expiring in {{ $value | humanizeDuration }}";
                    description = "The certificate gatus sees on {{ $labels.name }} expires in {{ $value | humanizeDuration }}, below the 21d warning threshold. This is our own wildcard: Caddy should have auto-renewed at ~30d remaining, so check `journalctl -u caddy | grep -i certificate` for ACME failures, and note it additionally fails its own gatus probe at 14d.";
                  };
                }
                {
                  # Require the expiry rule's exact selector: a renamed group
                  # or TLS type must alert even if another cert series exists.
                  # Suppress while Gatus itself is down (InstanceDown covers it)
                  # and allow 15m for probes to republish after a restart.
                  alert = "CertificateMetricAbsent";
                  expr = ''absent(gatus_results_certificate_expiration_seconds{group="certs",type="TLS"}) and on() sum(up{job="gatus"}) == 1'';
                  for = "15m";
                  labels.severity = "warning";
                  annotations = {
                    summary = "gatus publishes no certificate-expiry metric for our own certs";
                    description = "gatus is up but no `gatus_results_certificate_expiration_seconds{group=\"certs\",type=\"TLS\"}` series has existed for 15m, so CertificateExpiringSoon is evaluating an empty vector and cannot warn about our own wildcard expiring. This is a monitoring failure, not a certificate problem. Check that the `certs` endpoint in ../apps/gatus.nix still has a `tls://` URL — an `https://` one is published as `type=\"HTTP\"` and dropped at scrape time — and that gatus still labels TLS endpoints `type=\"TLS\"`. `curl -s localhost:8084/metrics | grep certificate_expiration` on the host shows what gatus is actually publishing.";
                  };
                }
              ];
            }
          ];
        };
      };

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
        upstream = { inherit port; };
        displayName = "Gatus";
        # No homepage tile: the public status page below is the entry point.
      };

      # The listener, whose /metrics VictoriaMetrics' `gatus` job scrapes.
      myServiceEndpoints.gatus = lib.mkIf config.services.gatus.enable {
        url = "http://127.0.0.1:${toString port}";
        unit = "gatus.service";
      };

      # Gatus probes every app in the wildcard vhost once a minute from this
      # host, and that is 88.1% of all access records (64,774 of 73,532 over
      # 30.7h on hpp-1) describing nothing but the machine talking to itself
      # (#587 is the same problem in the host journal). Dropping them leaves
      # real clients at p50 0.07/s, max 2.87/s — far enough under
      # `JournalLogRateHigh` (50/s, see modules/system/victoriametrics.nix)
      # that its calibration stands. Gatus's own UI and alerts remain the
      # proof the proxy is serving.
      #
      # Every one of the 64,990 probes measured arrived from
      # `hostSpec.serverLanIp`; the wildcard `Gatus/` User-Agent keeps a
      # version bump from restoring the noise. Both predicates are mandatory
      # in `myCaddy.accessLogExclusions` (modules/system/caddy.nix), so real
      # clients cannot suppress their records by claiming that User-Agent.
      myCaddy.accessLogExclusions = lib.mkIf config.services.gatus.enable {
        gatus = {
          userAgent = "Gatus/*";
          remoteIps = [ hostSpec.serverLanIp ];
        };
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
