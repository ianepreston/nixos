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

  # The join-code gauge's two halves, as bindings rather than inline
  # `lib.optionalString` calls: an interpolation opening at column 0
  # inside an indented string would reset Nix's indentation stripping for
  # the whole script.
  #
  # Crossplay-gated: a Steam-backend host has no join code to measure.
  # The newline lives inside the optional string so that with
  # crossplay = false the expansion is exactly empty, rather than leaving
  # a line of stray indentation in the script.
  joincodeGaugeReadLine = lib.optionalString cfg.crossplay "\n${joincodeGaugeRead}";
  joincodeGaugeEmitLine = lib.optionalString cfg.crossplay "\n${joincodeGaugeEmit}";

  joincodeGaugeRead = ''
    # Age of an unconfirmed join-code registration. Read from
    # valheim-joincode-notify's pending file rather than from the
    # journal: the notifier already parses those lines, and duplicating
    # the parse here would be a second place to get the wording wrong.
    #
    # Opportunistic, exactly like the player roster above — an absent
    # file means "confirmed, nothing pending" and publishes no series.
    joincode_unconfirmed=
    if [ -f ${joincodePending} ]; then
      read -r _jccode _jcwhen _jcrest < ${joincodePending} || true
      case "''${_jcwhen:-}" in
        "" | *[!0-9]*) _jcwhen= ;;
      esac
      if [ -n "''${_jcwhen:-}" ]; then
        joincode_unconfirmed=$(( $(date +%s) - _jcwhen ))
        # A clock step backwards is the only way this goes negative,
        # and a negative age would read as "confirmed" to the rule.
        if [ "$joincode_unconfirmed" -lt 0 ]; then
          joincode_unconfirmed=0
        fi
      fi
    fi
  '';

  joincodeGaugeEmit = ''
    # Absent rather than 0 when there is nothing pending, for the same
    # reason valheim_players_online is: 0 is a meaningful value here
    # ("registered this instant") and must not double as no-data.
    #
    # Note this legitimately reads 1-4 on an ordinary re-registration,
    # since every confirmation is preceded by a brief pending window.
    # The alert threshold is what distinguishes that from a fault; see
    # ValheimJoinCodeUnconfirmed below.
    if [ -n "''${joincode_unconfirmed:-}" ]; then
      echo "# HELP valheim_joincode_unconfirmed_seconds Seconds since the server registered a PlayFab join code without its confirming 'is active' line arriving. Absent while the live code is confirmed. A value past ${toString joincodeGraceSeconds} means the server's own join-code check never completed and the advertised code most likely does not resolve (#683)."
      echo "# TYPE valheim_joincode_unconfirmed_seconds gauge"
      echo "valheim_joincode_unconfirmed_seconds $joincode_unconfirmed"
    fi
  '';

  # Persistent state for the journal-derived relay counters. /var/lib
  # rather than /run because these are counters: the point is a total
  # that outlives the timer, the journal window and a reboot.
  #
  # So it needs the app-state entry below. Both valheim hosts are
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
  # restic — see `metricsStateDir` in the `let` block above.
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
              # journalctl, for the relay counters below.
              pkgs.systemd
            ]
          }"
        ];
      };
      script = ''
        set -eu
        out=${textfileDir}/valheim.prom
        mkdir -p "$(dirname "$out")"

        up=0
        rss=0
        uptime=0
        cgmem=0
        players=${joincodeGaugeReadLine}

        # `|| true` so `set -e` survives the no-match case: pgrep exits
        # 1 when the server is down, which is a value we want to
        # publish (up=0), not an error that should kill the unit.
        pid=$(pgrep -f valheim_server.x86_64 | head -1 || true)
        if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
          up=1

          rss_kb=$(awk '/^VmRSS:/{print $2}' "/proc/$pid/status" 2>/dev/null || true)
          [ -n "$rss_kb" ] || rss_kb=0
          rss=$(( rss_kb * 1024 ))

          uptime=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -dc '0-9' || true)
          [ -n "$uptime" ] || uptime=0

          # Resolve the payload cgroup from the process itself rather
          # than hardcoding a libpod path — the container id changes
          # every time the container is recreated.
          cg=$(awk -F: 'NR==1{print $3}' "/proc/$pid/cgroup" 2>/dev/null || true)
          if [ -n "$cg" ] && [ -r "/sys/fs/cgroup$cg/memory.current" ]; then
            cgmem=$(cat "/sys/fs/cgroup$cg/memory.current" 2>/dev/null || echo 0)
          fi
        fi

        # Player count, one line per connected player, straight off
        # valheim-player-notify's roster. Read outside the `up` block
        # on purpose: the roster is the notifier's state, not the game
        # process's.
        #
        # Every other presence signal this server emits is known bad
        # under crossplay — the A2S query always answers 0, the
        # `IDLE_DATAGRAM_*` counting the image uses instead trips on
        # PlayFab lobby chatter, and the `now N player(s)` log lines
        # are internally inconsistent. The roster is derived from ZDO
        # ownership instead, which is why it is the source here.
        #
        # `$players` stays empty unless the marker says the roster is
        # both present and rebuilt, and an empty value omits the
        # series entirely rather than publishing 0. Deliberate: a rule
        # gating a restart on an empty server would bounce players on
        # a wrong 0, while a missing sample just fails the rule's
        # guard. A companion `_valid` gauge would keep publishing that
        # wrong 0 next to a flag any rule can forget to check. Ask
        # with `absent_over_time(valheim_players_online[...])` if the
        # gap itself ever needs alerting. A `playerNotify = false`
        # host has no roster and so never publishes the series.
        if [ -e ${playerRosterReady} ]; then
          players=$(awk 'END { print NR }' ${playerRoster} 2>/dev/null || true)
        fi

        # PlayFab peer-relay stalls. Under crossplay a peer whose
        # relay endpoint faults leaves its socket held open for the
        # full 90s ZRpc timeout, and Valheim distributes simulation by
        # ZDO ownership — so for those 90s every creature and object
        # that peer was simulating is frozen for everyone else.
        # Players read that as "the server died"; the host is idle and
        # healthy throughout, and nothing else in the monitoring stack
        # can see it. These two counters make the frequency trendable.
        #
        # Counted incrementally against a saved cursor rather than by
        # rescanning, for two independent reasons:
        #
        #   - Honesty. journald is a *window*, not a ledger, and its
        #     retention can collapse to hours during a log wedge, so a
        #     rescanned total would drop when the journal vacuumed —
        #     which PromQL reads as a counter reset and turns into a
        #     phantom increase.
        #   - Cost. A --grep over the retained journal for this unit
        #     can take minutes; this timer fires every two. Anchored to
        #     a cursor, each run reads one interval.
        #
        # Both counters are unlabelled on purpose. The natural label
        # is the peer id, but those are per-connection and unbounded
        # over time, so labelling would grow the series set without
        # limit for a question — "is this getting worse?" — that is
        # asked in aggregate anyway. The per-peer breakdown stays a
        # journal grep.
        stalls=0
        timeouts=0
        if [ -r ${relayTotalsFile} ]; then
          read -r stalls timeouts < ${relayTotalsFile} || true
        fi
        case "$stalls" in "" | *[!0-9]*) stalls=0 ;; esac
        case "$timeouts" in "" | *[!0-9]*) timeouts=0 ;; esac

        # The unit's newest cursor, read *before* counting. Used to
        # seed the first run, and as a fallback position if the
        # counting pass reports none.
        #
        # Reading it first is what makes that fallback safe: an entry
        # written while the counting pass runs is necessarily *after*
        # this cursor, so falling back to it can only ever re-read
        # entries, never skip past unread ones. Cheap — journalctl
        # seeks straight to the tail.
        tailcursor=$(journalctl -u podman-valheim.service -n 1 -o cat --show-cursor 2>/dev/null \
          | awk '/^-- cursor: /{ print substr($0, 12) }' || true)

        if [ -s ${relayCursorFile} ]; then
          # awk rather than grep for the tally: one pass has to yield
          # three things — two independent counts and the trailing
          # cursor.
          delta=$(journalctl -u podman-valheim.service -o cat --show-cursor \
            --after-cursor="$(cat ${relayCursorFile})" \
            --grep=${lib.escapeShellArg relayJournalPattern} 2>/dev/null \
            | awk '
                /${relayStallMatch}/   { s++ }
                /${relayTimeoutMatch}/ { t++ }
                /^-- cursor: /         { c = substr($0, 12) }
                END { printf "%d %d %s\n", s, t, c }
              ' || true)
          read -r dstalls dtimeouts dcursor <<<"$delta" || true
          case "$dstalls" in "" | *[!0-9]*) dstalls=0 ;; esac
          case "$dtimeouts" in "" | *[!0-9]*) dtimeouts=0 ;; esac
          stalls=$(( stalls + dstalls ))
          timeouts=$(( timeouts + dtimeouts ))
          # `--show-cursor` reports the position the scan *ended* at,
          # not the last matching entry (observed: a run with an
          # impossible --grep pattern still prints the unit's tail
          # cursor). So the cursor advances to the tail every run,
          # matches or not, and an idle server never re-scans a
          # growing span.
          #
          # The fallback covers the one case that prints nothing at
          # all: a unit with no journal entries yet. Kept because the
          # behaviour above is observed rather than documented.
          [ -n "$dcursor" ] || dcursor="$tailcursor"

          # Known limit: a stored cursor that journald has already
          # vacuumed past does not error. journalctl seeks to the
          # *head* of what survives and re-emits it, so that one pass
          # re-counts the whole retained window; the counter steps up
          # once and stays consistent after.
          #
          # Deliberately not guarded. The cursor is dragged to the
          # journal tail every two minutes, so falling behind
          # retention needs this unit absent for longer than the
          # journal keeps (host down or the unit stopped for days).
          # Against a counter read as a trend, a one-off step of at
          # most one retention window is not worth machinery to
          # detect.
        else
          # First run, or state lost. Seed at the tail and start
          # counting from now rather than backfilling the journal:
          # every historical event would otherwise land in one scrape
          # interval as a single false spike, dated to today instead
          # of to when it happened.
          dcursor="$tailcursor"
        fi
        # Both state files are written tempfile + rename, for the same
        # reason the .prom below is: a torn write is silent here, and
        # worse than a crash. A half-written cursor makes journalctl
        # fail its seek ("Failed to seek to cursor: Invalid
        # argument") — which prints no `-- cursor:` line at all, so
        # the fallback above quietly jumps to the tail and every
        # entry in between goes uncounted, with nothing in the log to
        # say so. A torn totals file just reads back as garbage and
        # is floored to 0 by the guards above, silently discarding
        # the running total.
        #
        # `if` rather than `[ -n … ] && …`: the script runs under the
        # `set -e` NixOS injects into `script =`, and a bare `&&` list
        # whose left side is false returns non-zero, which would kill
        # the unit on the ordinary "unit has no journal entries yet"
        # path.
        if [ -n "$dcursor" ]; then
          ctmp=$(mktemp -p ${metricsStateDir} .journal-cursor.XXXXXX)
          printf '%s\n' "$dcursor" > "$ctmp"
          mv "$ctmp" ${relayCursorFile}
        fi
        ttmp=$(mktemp -p ${metricsStateDir} .relay-totals.XXXXXX)
        printf '%s %s\n' "$stalls" "$timeouts" > "$ttmp"
        mv "$ttmp" ${relayTotalsFile}

        # Atomic write via tempfile + rename so a crashed run never
        # leaves node_exporter reading a half-written .prom.
        tmp=$(mktemp -p "$(dirname "$out")" .valheim.prom.XXXXXX)
        {
          echo "# HELP valheim_server_up Whether the valheim_server process is running (1) or not (0)."
          echo "# TYPE valheim_server_up gauge"
          echo "valheim_server_up $up"
          echo "# HELP valheim_server_rss_bytes Resident set size of the valheim_server process. The leak signal: anonymous memory only, so it is not inflated by the page cache that steamcmd and world saves push into the cgroup."
          echo "# TYPE valheim_server_rss_bytes gauge"
          echo "valheim_server_rss_bytes $rss"
          echo "# HELP valheim_server_uptime_seconds Seconds since the valheim_server process started. Resets on every supervisord restart, so a value that stays low means the server is crash-looping."
          echo "# TYPE valheim_server_uptime_seconds gauge"
          echo "valheim_server_uptime_seconds $uptime"
          echo "# HELP valheim_container_memory_bytes memory.current of the container payload cgroup. Total footprint including page cache, so it runs several GiB above RSS and is context rather than a leak signal."
          echo "# TYPE valheim_container_memory_bytes gauge"
          echo "valheim_container_memory_bytes $cgmem"
          echo "# HELP valheim_peer_relay_stall_total PlayFab relay faults that suspended TX to a peer ('Failed to send, suspend TX'). Each one freezes every ZDO that peer owned for up to the 90s ZRpc timeout. Counted incrementally from a saved journal cursor, so it survives journald vacuuming; resets only if ${metricsStateDir} is lost."
          echo "# TYPE valheim_peer_relay_stall_total counter"
          echo "valheim_peer_relay_stall_total $stalls"
          echo "# HELP valheim_zrpc_timeout_total Peers evicted by Valheim's 90s ZRpc timeout ('ZRpc timeout detected'), which is when the objects a stalled peer owned unfreeze. Trails valheim_peer_relay_stall_total, since a peer that reconnects in time never times out."
          echo "# TYPE valheim_zrpc_timeout_total counter"
          echo "valheim_zrpc_timeout_total $timeouts"
          if [ -n "$players" ]; then
            echo "# HELP valheim_players_online Players currently connected, from the valheim-player-notify roster. Absent rather than 0 whenever that roster is missing or mid-rebuild, so no-data and nobody-online stay distinguishable."
            echo "# TYPE valheim_players_online gauge"
            echo "valheim_players_online $players"
          fi${joincodeGaugeEmitLine}
        } > "$tmp"
        chmod 0644 "$tmp"
        mv "$tmp" "$out"
      '';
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
