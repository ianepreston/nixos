# Observability — metrics, logs, dashboards, alerting.
#
# Parent meta-module: collects the per-service modules so the server
# profile can `imports` a single observability target. Each leaf
# module is self-contained (sops secrets, systemd config, caddy
# routes, authentik wiring). Add new observability components by
# dropping a new module under modules/system/<component>.nix and
# adding it to the imports list below.
#
# Stack (single-binary Victoria components):
#   VictoriaMetrics — scrapes node/postgres/mysqld/redis/caddy/cadvisor/
#                     vector/itself; retention is `retentionPeriod` in
#                     ./victoriametrics.nix.
#   vmalert         — evaluates the rule YAML against VM; emits to
#                     alertmanager.
#   VictoriaLogs    — single-binary log store, 30d retention.
#   Vector          — ships the systemd journal and pfSense's remote
#                     syslog into VictoriaLogs via VL's native
#                     elasticsearch-bulk ingest endpoint
#                     (`/insert/elasticsearch/_bulk`), keeping every
#                     journal field queryable.
#   Grafana         — dashboards + provisioned datasources, OIDC
#                     against Authentik via myAuthentik.oidcApps.
#                     The Prometheus datasource (uid="prometheus")
#                     just points at VM's :8428; logs use the
#                     `victoriametrics-logs-datasource` plugin.
#   vmalert-logs    — a second vmalert instance, pointed at
#                     VictoriaLogs instead of VictoriaMetrics, that
#                     evaluates the log-derived rules (auth failures,
#                     pfSense config changes, Omada firmware upgrade
#                     failures). Split out because `-datasource.url`
#                     is process-wide; see log-alerts.nix.
#   Alertmanager    — Discord receiver + a Watchdog → healthchecks.io
#                     heartbeat receiver. Config rendered through
#                     envsubst so webhook URLs never hit /nix/store.
#                     Lives under `services.prometheus.alertmanager`
#                     in nixpkgs (no top-level alias) but the runtime
#                     unit is independent of any prometheus storage.
#
# Auth model. Every UI exposed by this stack is gated on Authentik
# group `Infrastructure`. Grafana speaks OIDC natively; VictoriaMetrics,
# vmalert, VictoriaLogs, and Alertmanager don't do auth, so they sit
# behind the `authentik_forward_auth` Caddy snippet (embedded outpost,
# proxy providers in `forward_single` mode).
#
# VM/VL state is deliberately not backed up (it is preserved across
# reboots, not across host loss). If the host dies,
# dashboards and alerting recreate themselves declaratively from
# these modules on the new box; only the historical timeseries is lost.
{ inputs, ... }:
{
  flake.modules.nixos.observability = _: {
    imports = with inputs.self.modules.nixos; [
      alertmanager
      grafana
      log-alerts
      snmp-exporter
      vector
      victorialogs
      victoriametrics
    ];
  };
}
