# opencode-go-metrics - OpenCode Go quota and per-model cost into the textfile collector
#
# Publishes the Go plan's three usage windows and, for every model on the
# plan, its prices and monthly dollar limit, so the OpenCode Go and Claude
# dashboard (../system/_grafana-dashboards/opencode-go.json) can show quota left,
# what a million tokens of each model costs out of the shared allowance,
# and where each model sits on capability against that cost (#1423). It is
# the repo's usual timer-driven oneshot writing a `.prom` into
# node_exporter's textfileDir (see ./omada-metrics.nix).
#
# ## Sources
#
#   * `GET /inference/go/v1/usage`: `percent`, `status` and `resetsAt` for
#     the rolling (5 h from first use), weekly and monthly windows. Each
#     percent is of that window's own limit, which is 20% / 50% / 100% of
#     the monthly allowance (`opencode_go_window_share`).
#   * `GET /inference/go/v1/models`: every model on the plan with its list
#     prices (`cost`, including peak-hour `multipliers`) and its monthly
#     dollar limit per plan (`go.monthly_usage.go`). Spending 1% of a
#     model's limit, at list price, uses 1% of the shared monthly
#     allowance, so these two give each model's effective cost with no
#     hand-kept table.
#   * `_opencode-go-metrics/capability.json` and `aliases.json`: capability
#     tiers and published benchmark scores, kept by hand; see the README
#     there.
#
# Blended prices, allowance-per-Mtok and headroom are computed in the
# dashboard's PromQL, so the input/output mix is a dashboard variable
# rather than a deploy.
#
# ## Placement and credentials
#
# In `commonApps`: dev and prod both poll with the same key. Both
# endpoints only read, and a poll costs no allowance. Each host therefore
# alerts on the same quota on its own.
#
# The key is `opencode-go/api_key` in the shared llm.yaml, the same value
# the workstations' agents use (modules/programs/vibes.nix). The collector
# reads it off disk each run, so a rotation needs no restart.
#
# The collector keeps no state: the last fully successful run is read
# back from the `.prom` it replaces (see `previous_success` in the
# collector), and resets to 0 when the textfile directory is rolled back.
{ inputs, ... }:
{
  flake.modules.nixos.opencode-go-metrics =
    { config, pkgs, ... }:
    let
      # Shared node_exporter textfile-collector drop dir; see
      # ../system/observability-options.nix.
      textfileDir = config.myObservability.nodeExporterTextfileDirectory;
      keySecret = "opencode-go/api_key";

      # doCheck = false: ruff (git-hooks.nix) is the single Python authority;
      # writePython3's flake8 pass conflicts with ruff-format's W503 style.
      # See modules/apps/llm-metrics.nix for the full rationale.
      collector = pkgs.writers.writePython3 "opencode-go-metrics" {
        doCheck = false;
      } (builtins.readFile ./_opencode-go-metrics/collector.py);
    in
    {
      myObservability.monitoredSystemdUnits = [ "opencode-go-metrics" ];

      myObservability.metricRuleGroups.opencode-go.groups = [
        {
          name = "opencode-go";
          rules = [
            {
              alert = "OpenCodeGoWeeklyHigh";
              expr = ''opencode_go_usage_percent{window="weekly"} >= 80'';
              labels.severity = "warning";
              annotations = {
                summary = "OpenCode Go weekly quota is {{ $value }}% used";
                description = "The OpenCode Go weekly window, as polled from {{ $labels.instance }}, is at {{ $value }}% of its limit (half the monthly allowance). It resets at Monday 00:00 UTC; the OpenCode Go and Claude dashboard's cost table shows which models still have headroom.";
              };
            }
            {
              alert = "OpenCodeGoRateLimited";
              expr = "opencode_go_rate_limited == 1";
              labels.severity = "warning";
              annotations = {
                summary = "OpenCode Go {{ $labels.window }} window is rate-limited";
                description = "OpenCode Go reports the {{ $labels.window }} window as rate-limited (polled from {{ $labels.instance }}), so Go requests are refused until it resets. opencode_go_resets_at_seconds{window=\"{{ $labels.window }}\"} says when.";
              };
            }
            {
              alert = "OpenCodeGoMetricsStale";
              expr = "time() - opencode_go_last_success_timestamp_seconds > 1800";
              labels.severity = "warning";
              annotations = {
                summary = "OpenCode Go metrics have not refreshed on {{ $labels.instance }}";
                description = "opencode-go-metrics on {{ $labels.instance }} has not had a run where both /usage and /v1/models answered for over 30m (a value of 0 means none since the textfile directory was last emptied), so the quota alerts are evaluating frozen or missing data. opencode_go_source_up names the failing source; `journalctl -u opencode-go-metrics` has the HTTP status (401 is a bad key, 403 EntitlementError a lapsed subscription).";
              };
            }
          ];
        }
      ];

      # Read directly by the oneshot (which runs as root, like the other
      # textfile producers) rather than through a template, so the next
      # timer firing picks up a rotated key on its own.
      sops.secrets.${keySecret}.sopsFile = "${inputs.nix-secrets}/sops/llm.yaml";

      systemd.services.opencode-go-metrics = {
        description = "publish OpenCode Go quota and per-model cost to node_exporter textfile collector";
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          ExecStart = collector;
          Environment = [
            "TEXTFILE_OUT=${textfileDir}/opencode-go.prom"
            "OPENCODE_API_KEY_FILE=${config.sops.secrets.${keySecret}.path}"
            "CAPABILITY_FILE=${./_opencode-go-metrics/capability.json}"
            "ALIASES_FILE=${./_opencode-go-metrics/aliases.json}"
          ];
        };
      };

      systemd.timers.opencode-go-metrics = {
        description = "Periodic OpenCode Go quota refresh";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "2m";
          # The rolling window is 5 h, and usage only moves when an agent
          # spends; 5 min resolves a burn rate well inside that.
          OnUnitActiveSec = "5m";
          AccuracySec = "30s";
          Unit = "opencode-go-metrics.service";
        };
      };
    };
}
