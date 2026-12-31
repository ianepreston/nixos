# Replay the Claude dashboard instant queries against VictoriaMetrics and
# node_exporter with the exporter stopped, so the panels keep last values while
# data age keeps growing.
_: {
  perSystem =
    { pkgs, ... }:
    let
      statusLine = import ../programs/_vibes/statusline.nix { inherit pkgs; };
    in
    {
      checks.claude-dashboard =
        pkgs.runCommand "claude-dashboard-tests"
          {
            nativeBuildInputs = [
              pkgs.coreutils
              pkgs.python3
            ];
          }
          ''
            timeout 120 env \
              DASHBOARD_JSON=${../system/_grafana-dashboards/opencode-go.json} \
              STATUSLINE_BIN=${statusLine}/bin/claude-statusline \
              NODE_EXPORTER_BIN=${pkgs.prometheus-node-exporter}/bin/node_exporter \
              VICTORIA_METRICS_BIN=${pkgs.victoriametrics}/bin/victoria-metrics \
              python3 ${../apps/_claude-usage/dashboard-test.py}
            touch "$out"
          '';
    };
}
