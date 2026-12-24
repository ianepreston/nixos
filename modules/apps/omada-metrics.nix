# omada-metrics - Omada controller device state into the textfile collector
#
# Per-device metrics (connection state, firmware currency, PoE) for the
# switches and APs the controller manages (#586). No `omada-exporter` exists
# in nixpkgs, so this is the repo's usual timer-driven oneshot that writes a
# `.prom` into node_exporter's textfileDir (see ./llm-metrics.nix).
#
# In `prodOnlyApps` alongside ./omada.nix: there is one network, managed from
# amos1, and the Open API client has to be minted by hand in the controller UI.
#
# ## Open API, not the session API or the embedded mongo
#
#   * Open API (`/openapi/v1/...`, token from `/openapi/authorize/token`):
#     versioned and documented; the controller serves its own OpenAPI spec at
#     `/v3/api-docs`, the source for every field name and enum used here.
#     That spec path answers unauthenticated (API surface only, no data) to
#     anything that reaches 8043 — see the firewall block in ./omada.nix.
#   * Don't use the embedded mongo (127.0.0.1:27217, no credentials): its
#     schema is vendor-private and can change silently on a bump, and
#     `device.last_seen` records adoption, not a heartbeat.
#   * Don't use the UI session API: it needs the local admin password in sops;
#     the Open API Viewer client is scoped read-only.
#
# ## Credentials
#
# `client_id` / `client_secret` are minted by the controller, so add them with
# `task secrets:edit:amos1` (not `task secrets:secret`, which generates random
# hex) under `omada.openapi_client_id` / `omada.openapi_client_secret`. Create
# the client under Global View -> Settings -> Platform Integration -> Open
# API, Client Credentials mode, Viewer role. Viewer can't read
# `/grid/devices/upgradeable` (-1007); per-device `latest-firmware-info`
# carries the same signal.
#
# Secrets are read off disk each run rather than via a `sops.templates` env
# file, so rotation needs no restart. A token is fetched every run and never
# cached; the controller neither rate-limits nor invalidates earlier tokens at
# this cadence, which keeps the exporter stateless.
#
# ## Failed upgrades are log-derived
#
# The Open API doesn't report a failed attempt (the device just still reads
# upgradeable), so `OmadaFirmwareUpgradeFailed` (log alert in ./omada.nix)
# catches the failure and `OmadaFirmwareUpgradeAvailable` here the state it
# leaves behind.
_: {
  flake.modules.nixos.omada-metrics =
    {
      config,
      pkgs,
      hostSpec,
      ...
    }:
    let
      # Shared node_exporter textfile-collector drop dir; see
      # ../system/observability-options.nix.
      textfileDir = config.myObservability.nodeExporterTextfileDirectory;

      hasController = config.myServiceEndpoints ? omada;
      # The empty fallback lets the assertion below report a missing
      # producer. The service stays unconditional so endpoint presence is
      # not consulted while the module system computes its fixpoint.
      controller =
        config.myServiceEndpoints.omada or {
          url = "";
          unit = "";
        };

      # doCheck = false: ruff (git-hooks.nix) is the single Python authority;
      # writePython3's flake8 pass conflicts with ruff-format's W503 style.
      # See modules/apps/llm-metrics.nix for the full rationale.
      exporter = pkgs.writers.writePython3 "omada-metrics" {
        doCheck = false;
      } (builtins.readFile ./_omada-metrics/exporter.py);
    in
    {
      assertions = [
        {
          assertion = hasController;
          message = ''
            modules/apps/omada-metrics.nix requires
            myServiceEndpoints.omada. Import modules/apps/omada.nix alongside
            it, or drop omada-metrics from prodOnlyApps in
            modules/profiles/server-apps.nix.
          '';
        }
      ];
      myObservability.metricRuleGroups.omada.groups = [
        {
          name = "omada";
          rules = [
            {
              alert = "OmadaDeviceDown";
              expr = "omada_device_up == 0";
              for = "5m";
              labels.severity = "critical";
              annotations = {
                summary = "Omada device {{ $labels.name }} is not connected";
                description = "The Omada controller on {{ $labels.instance }} has not had {{ $labels.name }} ({{ $labels.model }}, {{ $labels.mac }}) in the Connected state for 5m. Check omada_device_status for which state it is in — 2 Pending, 3 Heartbeat Missed, 4 Isolated — and omada_device_detail_status for the cause.";
              };
            }
            {
              alert = "OmadaFirmwareUpgradeAvailable";
              expr = "omada_device_firmware_upgrade_available == 1";
              for = "48h";
              labels.severity = "warning";
              annotations = {
                summary = "Omada device {{ $labels.name }} has a pending firmware upgrade";
                description = "{{ $labels.name }} ({{ $labels.model }}, {{ $labels.mac }}) has had a newer firmware build available for 48h, which is two missed runs of the controller's daily auto-upgrade. omada_device_firmware_info carries the running and available versions. Adopted devices fetch images from the controller's upgrade listener on 8044 (the management port 8043 returns 404 for it on controller 6.4), so check the device can reach 8044 and that mongo systemsetting.web_port_setting.upgrade_https is 8044 — see the firewall block in modules/apps/omada.nix and modules/apps/_omada/README.md, and check OmadaFirmwareUpgradeFailed.";
              };
            }
            {
              alert = "OmadaScrapeFailing";
              expr = "omada_scrape_error == 1";
              for = "15m";
              labels.severity = "warning";
              annotations = {
                summary = "Omada exporter cannot read {{ $labels.endpoint }} on {{ $labels.instance }}";
                description = "omada-metrics.service has been failing to read the {{ $labels.endpoint }} Open API endpoint for 15m, so the metrics it feeds are missing rather than stale. If endpoint is \"token\", the Open API client has been revoked or rotated — remint it under Global View → Settings → Platform Integration and update sops. Otherwise check `journalctl -u omada-metrics` for the errorCode; -1007 is a role change. See modules/apps/omada-metrics.nix.";
              };
            }
            {
              alert = "OmadaMetricsStale";
              expr = ''time() - node_textfile_mtime_seconds{file="${textfileDir}/omada.prom"} > 900'';
              for = "10m";
              labels.severity = "warning";
              annotations = {
                summary = "Omada metrics are stale on {{ $labels.instance }}";
                description = "omada.prom has not been rewritten for {{ $value | humanizeDuration }} on {{ $labels.instance }}, so OmadaDeviceDown and OmadaFirmwareUpgradeAvailable are evaluating frozen data. Check omada-metrics.service and its timer.";
              };
            }
          ];
        }
      ];

      sops.secrets = {
        "omada/openapi_client_id".sopsFile = hostSpec.sopsFile;
        "omada/openapi_client_secret".sopsFile = hostSpec.sopsFile;
      };

      systemd.services.omada-metrics = {
        description = "publish Omada controller device state to node_exporter textfile collector";
        # The controller is a JVM that takes minutes to answer after a
        # boot; without this the first run after every reboot fails on a
        # connection refused and publishes controller_up=0 for one cycle.
        after = [ controller.unit ];
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          ExecStart = exporter;
          Environment = [
            "OMADA_URL=${controller.url}"
            "TEXTFILE_OUT=${textfileDir}/omada.prom"
            "CLIENT_ID_FILE=${config.sops.secrets."omada/openapi_client_id".path}"
            "CLIENT_SECRET_FILE=${config.sops.secrets."omada/openapi_client_secret".path}"
          ];
        };
      };

      systemd.timers.omada-metrics = {
        description = "Periodic Omada controller device state refresh";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          # The controller needs to be up and past its JVM warm-up before
          # the first run is worth anything.
          OnBootSec = "5m";
          # Every alert on these metrics has a `for:` of 5m or more, so a
          # faster poll buys nothing and every run costs the controller a
          # token plus a client-table walk.
          OnUnitActiveSec = "2m";
          AccuracySec = "10s";
          Unit = "omada-metrics.service";
        };
      };

    };
}
