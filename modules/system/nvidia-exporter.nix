# NVIDIA GPU exporter — surfaces nvidia_smi_* (temperature, utilisation,
# memory) into the local VictoriaMetrics scrape. Feeds the host
# dashboard's GPU temperature panel and the HostGPUTemperature{High,
# Critical} alerts declared inline in modules/system/victoriametrics.nix
# (the alert rules silently no-op until a host scrapes this exporter).
#
# Opt-in: a host that imports `nvidia-server` also explicitly imports
# this. Don't auto-enable on `hardware.nvidia.package` presence —
# workstations (terra, xps13) intentionally aren't covered by the
# observability stack, so an implicit "if nvidia, scrape it" coupling
# would pull them in unintentionally.
#
# The systemd unit name (`prometheus-nvidia-gpu-exporter.service`) is in
# the allow-list regex in modules/system/victoriametrics.nix so
# SystemdUnitFailed covers it.
#
# Instance relabel: the grafana host dashboard's `$instance` variable is
# `label_values(node_uname_info, instance)` — the node-exporter's target
# address. The nvidia exporter sits on a different port (9835 vs 9100),
# so its `instance` would diverge and the GPU panel's
# `nvidia_smi_temperature_gpu{instance="$instance"}` filter would drop
# it. Rewriting `instance` to node-exporter's address keeps the per-host
# filter working; the `job` label still distinguishes the two scrapes.
_: {
  flake.modules.nixos.nvidia-exporter =
    { config, ... }:
    let
      nodeInstance = "127.0.0.1:${toString config.services.prometheus.exporters.node.port}";
    in
    {
      services.prometheus.exporters."nvidia-gpu" = {
        enable = true;
        listenAddress = "127.0.0.1";
      };

      services.victoriametrics.prometheusConfig.scrape_configs = [
        {
          job_name = "nvidia-gpu";
          static_configs = [
            { targets = [ "127.0.0.1:${toString config.services.prometheus.exporters."nvidia-gpu".port}" ]; }
          ];
          relabel_configs = [
            {
              target_label = "instance";
              replacement = nodeInstance;
            }
          ];
        }
      ];
    };
}
