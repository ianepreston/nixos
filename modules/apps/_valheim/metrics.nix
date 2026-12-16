# Valheim observability: the node_exporter textfile collector, the per-unit
# journald rate cap on podman-valheim, the vmalert rule group, and the
# app-state declaration for the relay counters' persistent totals.
#
# Returns a NixOS config fragment that ../valheim.nix always merges (both
# hosts). Runbook: ./README.md.
#
# The vmalert rule group is kept whole here — it is one ordered list, and the
# join-code alert lives with the other rules rather than in joincode.nix so the
# rendered order stays stable.
{
  lib,
  pkgs,
  config,
  cfg,
  paths,
}:
let
  inherit (paths)
    playerRoster
    playerRosterReady
    joincodePending
    joincodeGraceSeconds
    ;

  # Shared node_exporter textfile-collector drop dir; see
  # modules/system/observability-options.nix.
  textfileDir = config.myObservability.nodeExporterTextfileDirectory;

  # Crossplay-gated: a Steam-backend host has no join code to measure.
  joincodeGaugeReadLine = lib.optionalString cfg.crossplay joincodeGaugeRead;
  joincodeGaugeEmitLine = lib.optionalString cfg.crossplay joincodeGaugeEmit;

  joincodeGaugeRead =
    lib.replaceStrings
      [
        "@pending@"
      ]
      [
        joincodePending
      ]
      (builtins.readFile ./joincode-gauge-read.sh);

  joincodeGaugeEmit =
    lib.replaceStrings
      [
        "@graceSeconds@"
      ]
      [
        (toString joincodeGraceSeconds)
      ]
      (builtins.readFile ./joincode-gauge-emit.sh);

  # Persistent state for the journal-derived relay counters. /var/lib
  # rather than /run because these are counters: the point is a total
  # that outlives the timer, the journal window and a reboot.
  #
  # So it needs the app-state entry. Both valheim hosts are
  # impermanent — `preservation.enable` arrives via the `server` profile,
  # not from modules/hosts/<host>.nix, so grepping the host files
  # misleads. Without preservation the exporter takes its first-run
  # branch on every boot and every event since its last run is dropped
  # silently. These are derived counters, not authored state — restoring
  # a stale total out of restic would publish a number that disagrees
  # with the journal — so they are preserved but not backed up.
  metricsStateDir = "/var/lib/valheim-metrics";
  relayCursorFile = "${metricsStateDir}/journal-cursor";
  relayTotalsFile = "${metricsStateDir}/relay-totals";

  # The two journal lines the counters are built from. Anchored strings,
  # not loose ones: `ZRpc timeout` alone also matches `ZRpc timeout set
  # to 90s`, which the server logs on every handshake — the constant
  # being announced, not a fault — and would swamp the signal.
  relayStallMatch = "Failed to send, suspend TX";
  relayTimeoutMatch = "ZRpc timeout detected";
  relayJournalPattern = "${relayStallMatch}|${relayTimeoutMatch}";
in
{
  myObservability.metricRuleGroups.valheim.groups = [
    {
      name = "valheim";
      rules = [
        {
          alert = "ValheimServerDown";
          expr = "valheim_server_up == 0";
          for = "15m";
          labels.severity = "warning";
          annotations = {
            summary = "Valheim server process is down on {{ $labels.instance }}";
            description = "valheim_server.x86_64 has not been running for 15m on {{ $labels.instance }}. supervisord restarts it automatically, so this means the restart is failing — check `podman logs valheim`.";
          };
        }
        {
          alert = "ValheimServerRestartLoop";
          expr = "max_over_time(valheim_server_uptime_seconds[30m]) < 600 and valheim_server_up == 1";
          for = "15m";
          labels.severity = "warning";
          annotations = {
            summary = "Valheim server restart-looping on {{ $labels.instance }}";
            description = "valheim_server has not stayed up longer than 10m at any point in the last 30m (currently {{ $value | humanizeDuration }}). supervisord is restarting it repeatedly — check `podman logs valheim` for the crash.";
          };
        }
        {
          alert = "ValheimMemoryHigh";
          expr = "valheim_server_rss_bytes > 4 * 1024 * 1024 * 1024";
          for = "30m";
          labels.severity = "warning";
          annotations = {
            summary = "Valheim server memory high on {{ $labels.instance }}";
            description = "valheim_server RSS has been above 4 GiB for 30m on {{ $labels.instance }} (currently {{ $value | humanize1024 }}B), against a ~1.1 GiB idle baseline. Suspect the upstream memory leak that RESTART_CRON exists to paper over; restart the container and see the restart-cadence section of modules/apps/_valheim/README.md.";
          };
        }
        {
          alert = "ValheimMemoryBaselineHigh";
          expr = "min_over_time(valheim_server_rss_bytes[12h]) > 2 * 1024 * 1024 * 1024";
          for = "30m";
          labels.severity = "warning";
          annotations = {
            summary = "Valheim server baseline memory has risen on {{ $labels.instance }}";
            description = "valheim_server RSS has not dropped below 2 GiB at any point in the last 12h on {{ $labels.instance }} (floor currently {{ $value | humanize1024 }}B), against a 430-850 MB steady state. A raised floor rather than a peak is the shape of the leak RESTART_CRON exists to paper over, and the weekly cadence is what lets it accumulate — see the restart-cadence section of modules/apps/_valheim/README.md (#458).";
          };
        }
        {
          alert = "ValheimJoinCodeUnconfirmed";
          expr = "valheim_joincode_unconfirmed_seconds > 120";
          for = "5m";
          labels.severity = "warning";
          annotations = {
            summary = "Valheim join code never confirmed on {{ $labels.instance }}";
            # The recovery half is conditional because the watchdog's
            # re-registration loop needs valheim-player-notify's roster to
            # prove the server is empty; without it (hpp-1, #771) the
            # watchdog only detects. Split so the playerNotify host renders
            # the exact string it always has.
            description =
              "A PlayFab join code has been registered for {{ $value | humanizeDuration }} on {{ $labels.instance }} without the server's confirming `is active` line, so the advertised code most likely does not resolve and no player can join — while the server process itself reads healthy. These arrive in episodes lasting 1-3.5h in which every registration fails, so a restart only takes once the episode has ended — "
              + (
                if cfg.playerNotify then
                  "which is why valheim-joincode-watchdog is already re-registering on its own, every 15 minutes, uncapped, for as long as the code stays unconfirmed and the server stays empty. Expect no action: this clears when PlayFab starts confirming again. `journalctl -u valheim-joincode-watchdog` shows the attempts, and logs at error level once the episode outlasts every one on record."
                else
                  "but valheim-joincode-watchdog will not re-register on this host: it runs `playerNotify = false`, so there is no player roster to prove the server is empty. Restart podman-valheim by hand, and again ~15 minutes later if the code still does not confirm."
              )
              + " See the Crossplay section of modules/apps/_valheim/README.md (#683, #694, #701).";
          };
        }
        {
          alert = "ValheimMetricsStale";
          expr = ''time() - node_textfile_mtime_seconds{file="${textfileDir}/valheim.prom"} > 900'';
          for = "10m";
          labels.severity = "warning";
          annotations = {
            summary = "Valheim metrics are stale on {{ $labels.instance }}";
            description = "valheim.prom has not been rewritten for {{ $value | humanizeDuration }} on {{ $labels.instance }}, so every Valheim alert is now evaluating stale data and cannot be trusted. Check valheim-metrics.service and its timer.";
          };
        }
      ];
    }
  ];

  # The relay counters' totals and cursor: preserved but kept out of
  # restic — see `metricsStateDir`.
  myAppState.valheim-metrics = {
    stateDir = metricsStateDir;
    user = "root";
    group = "root";
    mode = "0755";
    backup = false;
  };

  systemd.services = {
    # Per-unit journald rate cap, so a GetPublicIP wedge (README
    # "GetPublicIP log-rate runaway") can't consume the host's whole
    # journal. 2400 per 30s = 80 lines/sec.
    #
    # Per-unit rather than a tighter global `RateLimitBurst`: journald's
    # stock setting is 10000/30s = 333/s per service; the busiest
    # legitimate burst on these hosts (nix-gc) peaks around 137/s, and
    # the filtered wedge runs at ~160/s. No global threshold is both safe
    # for nix-gc and effective against the runaway; a per-unit cap only
    # constrains the one unit with a known pathology.
    #
    # 80/s is ~25x healthy valheim traffic (~3/s), so this never binds
    # in normal operation, and it stays above the 50/s
    # `JournalLogRateHigh` threshold in modules/system/victoriametrics.nix
    # so a capped wedge still alerts rather than going quiet — same
    # reason the log filter is partial. journald additionally logs
    # "Suppressed N messages from podman-valheim.service" when the cap
    # engages, which names the culprit outright.
    # Merges into the unit generated by virtualisation.oci-containers.
    podman-valheim.serviceConfig = {
      LogRateLimitIntervalSec = "30s";
      LogRateLimitBurst = 2400;
    };

    # Valheim is invisible to every existing alert path, so this
    # publishes the missing signals to the node_exporter textfile
    # collector for vmalert to consume:
    #
    #   - gatus can't watch it — the server is UDP-only under
    #     crossplay and STATUS_HTTP is off, so there is no endpoint.
    #   - SystemdUnitFailed watches the wrong layer. supervisord
    #     restarts valheim-server *inside* the container, so systemd
    #     holds podman-valheim.service `active` the whole time the
    #     game server is crash-looping.
    #   - cAdvisor only scrapes /system.slice/podman-valheim.service,
    #     which is the conmon wrapper (~1 MiB, flat forever). The
    #     payload cgroup that actually holds the game server
    #     (/machine.slice/libpod-<id>.scope/container) is not in its
    #     series at all, so no timeseries tracked the server's memory.
    #
    # That last gap is the load-bearing one: the RESTART_CRON bounce
    # (README "Restart cadence vs. the join code") exists upstream
    # purely as insurance against a game-server memory leak, and these
    # metrics are the evidence for its cadence.
    #
    # Everything is read from the host PID namespace: `--network=host`
    # means valheim_server.x86_64 is plainly visible in /proc, so this
    # never shells into the container. A wedged or paused podman can't
    # make the exporter hang, and there's no dependency on the podman
    # units at all — no `after=`, no `requires=`.
    #
    # `valheim_players_online` keeps that property. It comes from
    # valheim-player-notify's roster, but by reading two files out of
    # /run, not by depending on the unit: a stuck notifier costs the
    # gauge and nothing else. See `playerRoster` in paths.nix.
    #
    # So do the relay counters, which read the journal rather than the
    # container: journalctl talks to /var/log/journal, so a wedged or
    # paused podman still can't stall this unit. See README "PlayFab
    # peer-relay stalls" for what they measure.
    valheim-metrics = {
      description = "publish valheim server health to node_exporter textfile collector";
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        # Holds the relay counters' running totals and journal
        # cursor. Root unit, so this is ${metricsStateDir}
        # rather than /var/lib/private.
        StateDirectory = baseNameOf metricsStateDir;
        Environment = [
          "PATH=${
            lib.makeBinPath [
              pkgs.coreutils
              pkgs.procps
              pkgs.gawk
              # journalctl, for the relay counters in metrics.sh.
              pkgs.systemd
            ]
          }"
        ];
      };
      script =
        lib.replaceStrings
          [
            "@textfileDir@"
            "@joincodeGaugeReadLine@"
            "@rosterReady@"
            "@roster@"
            "@relayTotalsFile@"
            "@relayCursorFile@"
            "@relayJournalPattern@"
            "@relayStallMatch@"
            "@relayTimeoutMatch@"
            "@stateDir@"
            "@joincodeGaugeEmitLine@"
          ]
          [
            textfileDir
            joincodeGaugeReadLine
            playerRosterReady
            playerRoster
            relayTotalsFile
            relayCursorFile
            (lib.escapeShellArg relayJournalPattern)
            relayStallMatch
            relayTimeoutMatch
            metricsStateDir
            joincodeGaugeEmitLine
          ]
          (builtins.readFile ./metrics.sh);
    };
  };

  systemd.timers = {
    valheim-metrics = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2m";
        OnUnitActiveSec = "2m";
        Unit = "valheim-metrics.service";
      };
    };
  };
}
