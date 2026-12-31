# claude-usage - Claude subscription usage windows into the textfile collector
#
# Claude Code's status line (modules/programs/_vibes/claude-statusline.sh)
# receives subscription rate_limits on stdin: five_hour and seven_day, each
# with used_percentage and resets_at. It publishes them to
# /var/lib/claude-usage/claude-usage.prom when that directory exists.
#
# Two halves:
#   claude-usage         imported by terra. Creates the user-writable output
#                        directory, runs node_exporter with only textfile
#                        enabled, and admits the two servers through the
#                        firewall.
#   claude-usage-server  imported by the servers. Scrapes terra over the LAN
#                        and alerts while the seven-day window is at or above
#                        80% and has not reset.
#
# The windows are account-wide, so one host's sessions cover every Claude Code
# session. No source-up gauge or staleness alert: the data moves only while
# Claude Code is in use, so idle and broken look alike; the dashboard shows
# data age instead.
let
  # Must match the status-line script's default output directory.
  outputDir = "/var/lib/claude-usage";
  port = 9100;
in
{ hostSpecs, ... }:
let
  allowedClients = [
    hostSpecs.amos1.serverLanIp
    hostSpecs.hpp-1.serverLanIp
  ];
  terraAddress = hostSpecs.terra.lanAddress;
in
{
  flake.modules.nixos.claude-usage =
    {
      config,
      hostSpec,
      lib,
      ...
    }:
    let
      user = config.users.users.${hostSpec.username};
      inference = import ../system/_inference/common.nix { inherit lib; };
    in
    {
      systemd.tmpfiles.rules = [
        "d ${outputDir} 0755 ${user.name} ${user.group} - -"
      ];

      services.prometheus.exporters.node = {
        enable = true;
        inherit port;
        enabledCollectors = [ "textfile" ];
        extraFlags = [
          # Only the textfile collector is needed; the defaults would expose
          # the whole workstation to the servers for no reason.
          "--collector.disable-defaults"
          "--collector.textfile.directory=${outputDir}"
        ];
      };

      networking.firewall = inference.firewallFor {
        inherit port allowedClients;
      };
    };

  flake.modules.nixos.claude-usage-server = _: {
    myObservability.scrapeJobs.claude-usage = {
      targets = [ "${terraAddress}:${toString port}" ];
    };

    myObservability.metricRuleGroups.claude-usage.groups = [
      {
        name = "claude-usage";
        rules = [
          {
            alert = "ClaudeUsageWeeklyHigh";
            expr = ''(claude_usage_percent{window="seven_day"} >= 80) and on (job, instance, window) (claude_usage_resets_at_seconds > time())'';
            labels.severity = "warning";
            annotations = {
              summary = "Claude weekly usage is {{ $value }}% used";
              description = "The Claude seven-day window reported from {{ $labels.instance }} is at {{ $value }}% of its limit. This alert only fires while that window's reset time is in the future; the OpenCode Go and Claude dashboard shows both windows and their data age.";
            };
          }
        ];
      }
    ];
  };
}
