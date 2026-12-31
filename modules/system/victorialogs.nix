# VictoriaLogs — single-binary log store.
#
# Listens on loopback only and publishes that base URL as
# `myServiceEndpoints.victorialogs`. Grafana queries it via the
# VictoriaLogs datasource provisioned in ./grafana.nix (plugin
# `victoriametrics-logs-datasource`), vmalert-logs evaluates rules
# against it, and Vector ingests through VL's native elasticsearch-bulk
# endpoint at `/insert/elasticsearch/_bulk` (see ./vector.nix), so
# every journal field stays queryable as its own field. Each consumer
# appends the API path it uses.
#
# No backup hook, by design: if the host dies only historical logs are
# lost; the runtime config and vector wire-up recreate themselves
# declaratively. That's about host-failure DR, not reboots: the storage
# dir is preserved across the impermanence rollback (`myAppState` below)
# so the retention window survives reboots.
_: {
  flake.modules.nixos.victorialogs =
    {
      config,
      hostSpec,
      lib,
      ...
    }:
    let
      vlHost = "victorialogs.${hostSpec.serverDomain}";
      vlPort = 9428;
      retentionDays = 30;
    in
    {
      # Persisted across reboots so the retention window means what it
      # says; not backed up (derived, rebuildable from sources). nixpkgs
      # sets StateDirectoryMode=0700, so the preserved mode follows (#949).
      myAppState.victorialogs = {
        stateDir = "/var/lib/private/victorialogs";
        dynamicUser = true;
        mode = "0700";
        backup = false;
      };

      services.victorialogs = {
        enable = true;
        # Loopback-only — Caddy proxies the UI for human access;
        # ingestion is local-only from vector.
        listenAddress = "127.0.0.1:${toString vlPort}";
        # 30d is comfortably within the host's free space at VL's
        # storage density.
        extraOptions = [ "-retentionPeriod=${toString retentionDays}d" ];
      };

      myServiceEndpoints.victorialogs = lib.mkIf config.services.victorialogs.enable {
        url = "http://127.0.0.1:${toString vlPort}";
        unit = "victorialogs.service";
        inherit retentionDays;
      };

      # Forward-auth via the embedded authentik outpost — VictoriaLogs'
      # UI has no built-in auth so it sits behind the
      # `authentik_forward_auth` Caddy snippet (see
      # modules/apps/authentik.nix for the aggregator that owns
      # the outpost's providers list).
      myAuthentik.forwardAuthApps.victorialogs = {
        host = vlHost;
        upstream.port = vlPort;
        displayName = "VictoriaLogs";
        homepage = {
          group = "Infrastructure";
          icon = "loki";
          description = "logs";
        };
      };
    };
}
