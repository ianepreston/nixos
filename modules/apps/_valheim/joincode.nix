# Valheim crossplay join-code notifier and watchdog (and the watchdog's timer).
# ../valheim.nix merges this fragment only under `crossplay`. Runbook:
# ./README.md.
{
  pkgs,
  config,
  paths,
}:
let
  inherit (paths)
    joincodeRuntimeDir
    joincodeMarker
    joincodePending
    joincodeAlerted
    joincodeRetried
    joincodeGraceSeconds
    joincodeRetryInterval
    joincodeRetryLoudAfter
    playerRoster
    playerRosterReady
    ;
in
{
  systemd.services = {
    # The crossplay join code is issued fresh by PlayFab on every
    # server start — an auto-upgrade or a container bounce silently
    # invalidates whatever code players are holding. This watches the
    # server log and pushes each new code to Discord so nobody has to
    # notice the hard way.
    #
    # Source is journalctl rather than `podman logs` so the watcher
    # survives the container being recreated (a new container id
    # orphans a `podman logs -f`).
    #
    # The read is deliberately two passes rather than one following
    # invocation, because neither single-pass form is correct:
    #
    #   `-b -f`               `-f` implies `--lines=10` and that cap
    #                         beats `-b`, so this backfills ten lines,
    #                         not the boot. The join-code line sits
    #                         thousands of lines back in a running
    #                         server's journal, so a watcher starting
    #                         any time after server startup matches
    #                         nothing and stays mute forever.
    #   `-b -f --lines=all`   Replays every code line since boot on
    #                         every watcher start. The dedupe marker
    #                         only suppresses repeats of the code it
    #                         last announced, so a boot that saw
    #                         several distinct codes re-announces the
    #                         whole sequence on each restart — one
    #                         burst of stale Discord messages per
    #                         deploy.
    #
    # So: pass 1 reads the backlog and announces only the newest code
    # in it; pass 2 follows from a cursor for live changes. Exactly one
    # announcement per distinct code.
    #
    # The cursor is captured *before* the backlog scan, not after. That
    # ordering is what closes the gap: a code landing between the two
    # reads is at or after the cursor, so it is caught by the follow
    # (and possibly also by the backlog scan — an overlap the marker
    # collapses). Reading the cursor after the scan would instead leave
    # a window in which a code is in neither pass and is never
    # announced.
    #
    # Dedupe state lives in RuntimeDirectory (/run), not /var/lib: a
    # reboot restarts the server and rotates the code, so losing the
    # marker then is correct, and it keeps this out of the
    # preservation/restic bookkeeping.
    #
    # A *container* restart also re-registers, and PlayFab can hand
    # back the same digits (a code resolves to the endpoint), so the
    # marker can outlive the code's validity without outliving its
    # value. `handle_active` in joincode-notify.sh drops the marker
    # when the watchdog has flagged the episode, so liveness gets
    # announced even when the digits do not change.
    valheim-joincode-notify = {
      description = "Post the Valheim crossplay join code to Discord when it changes";
      # The sops edge is load-bearing, not decorative: without it this
      # unit starts during activation before sops-install-secrets has
      # written the webhook, dies on the missing file, and takes the
      # whole `switch-to-configuration` to exit 4 (= some units failed)
      # — i.e. a red deploy. `restartUnits` on the secret does heal it
      # a beat later, but the failed-unit window is what breaks the
      # deploy. Ordering only (no requires/wants): the unit is
      # Type=oneshot *without* RemainAfterExit, so it deactivates after
      # running and a hard dependency would drag this down with it.
      after = [
        "sops-install-secrets.service"
        "podman-valheim.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];

      serviceConfig = {
        Restart = "always";
        RestartSec = 10;
        RuntimeDirectory = "valheim-joincode-notify";
        # Without this systemd deletes RuntimeDirectory every time the
        # unit stops, so the dedupe marker vanishes on each restart and
        # every deploy re-announces an unchanged code. "yes" keeps it
        # across unit restarts while /run being a tmpfs still clears it
        # on reboot — which is the wanted semantics, since a reboot
        # rotates the code anyway.
        RuntimeDirectoryPreserve = "yes";
        # Root: needs to read both the full journal and the sops
        # secret. These hardening settings are off by default for a root unit.
        ProtectHome = true;
        ProtectSystem = "strict";
        PrivateTmp = true;
        NoNewPrivileges = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
      };

      script =
        builtins.replaceStrings
          [
            "@marker@"
            "@pending@"
            "@alerted@"
            "@retried@"
            "@webhookFile@"
            "@server@"
            "@jq@"
            "@curl@"
            "@systemd@"
            "@gnused@"
          ]
          [
            joincodeMarker
            joincodePending
            joincodeAlerted
            joincodeRetried
            config.sops.secrets.${config.myValheim.joincodeWebhookSecret}.path
            config.virtualisation.oci-containers.containers.valheim.environment.SERVER_NAME
            (toString pkgs.jq)
            (toString pkgs.curl)
            (toString pkgs.systemd)
            (toString pkgs.gnused)
          ]
          (builtins.readFile ./joincode-notify.sh);
    };

    # Announces the *absence* of a confirmation.
    # valheim-joincode-notify is edge-triggered on the `is active`
    # line, so when that line never comes it emits nothing — and
    # nothing is also what a healthy idle server emits. An upstream
    # NullReferenceException in
    # `ZPlayFabMatchmaking.OnCheckJoinCodeSuccess` can kill the
    # confirmation state machine a second after registration, leaving
    # the server advertising an unresolvable code for hours while
    # every signal on the host reads healthy.
    #
    # A timer rather than a read timeout inside the notifier's follow
    # loop: `read -t` only expires when the journal goes quiet, so on
    # a busy server the deadline would keep being reset. Polling a
    # timestamp is indifferent to journal volume.
    #
    # It also re-registers, by restarting the container every
    # joincodeRetryInterval for as long as the code stays
    # unconfirmed. Within an episode every registration fails however
    # it is triggered, and outside one every registration confirms in
    # 1-2s, so a restart does not fix anything: it asks whether the
    # outage has ended, which the server never does on its own (the
    # NRE kills the join-code state machine while the lobby-refresh
    # loop keeps running). Asking slowly forever is the only recovery
    # there is.
    #
    # Under crossplay there is no connect-by-address fallback, so an
    # unresolvable code admits nobody and an episode is a zero-player
    # server by construction. The watchdog script's roster guard is a safety net
    # against that being wrong.
    valheim-joincode-watchdog = {
      description = "Alert to Discord and re-register when a Valheim join code is never confirmed";
      # Same sops edge as the notifier — without it the first
      # run after activation dies on a missing webhook file. A
      # oneshot on a timer, so a failed run is not a failed deploy,
      # but ordering it costs nothing and keeps the pair symmetric.
      after = [
        "sops-install-secrets.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];

      serviceConfig = {
        Type = "oneshot";
        # Shares the notifier's RuntimeDirectory rather than owning
        # one: these two units read and write the same four files,
        # and that sharing is the interface. `Preserve` must match
        # the notifier's, or a run of this oneshot would take the
        # directory — dedupe marker included — down with it on exit.
        RuntimeDirectory = baseNameOf joincodeRuntimeDir;
        RuntimeDirectoryPreserve = "yes";
        # Root: reads the sops secret. ProtectSystem=strict makes
        # /run read-only except for RuntimeDirectory, which is
        # exactly the one path this writes.
        #
        # None of this blocks the `systemctl restart` in the retry
        # branch. That is a D-Bus call to PID 1, so it needs
        # AF_UNIX (already here, for the webhook's resolver) and
        # writes nothing ProtectSystem covers; NoNewPrivileges is
        # irrelevant to a unit already running as root.
        ProtectHome = true;
        ProtectSystem = "strict";
        PrivateTmp = true;
        NoNewPrivileges = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
      };

      script =
        builtins.replaceStrings
          [
            "@pending@"
            "@alerted@"
            "@retried@"
            "@roster@"
            "@rosterReady@"
            "@gawk@"
            "@systemd@"
            "@graceSeconds@"
            "@webhookFile@"
            "@server@"
            "@jq@"
            "@retryInterval@"
            "@playerNotify@"
            "@curl@"
            "@retryLoudAfter@"
          ]
          [
            joincodePending
            joincodeAlerted
            joincodeRetried
            playerRoster
            playerRosterReady
            (toString pkgs.gawk)
            (toString pkgs.systemd)
            (toString joincodeGraceSeconds)
            config.sops.secrets.${config.myValheim.joincodeWebhookSecret}.path
            config.virtualisation.oci-containers.containers.valheim.environment.SERVER_NAME
            (toString pkgs.jq)
            (toString joincodeRetryInterval)
            (pkgs.lib.boolToString config.myValheim.playerNotify)
            (toString pkgs.curl)
            (toString joincodeRetryLoudAfter)
          ]
          (builtins.readFile ./joincode-watchdog.sh);
    };
  };

  systemd.timers = {
    # Crossplay-only, like the unit it drives: a Steam-backend
    # server has no join code and nothing to confirm.
    #
    # 1m rather than the exporter's 2m. Total detection latency is
    # the grace window plus one tick, so this puts the Discord
    # message inside ~3m of a failed confirmation against a ~99s
    # protocol worst case. Every tick but the broken one is two stat
    # calls and an exit.
    #
    # OnBootSec deliberately past the grace window: at boot nothing
    # has registered yet, so earlier ticks would only exit immediately.
    valheim-joincode-watchdog = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "3m";
        OnUnitActiveSec = "1m";
        Unit = "valheim-joincode-watchdog.service";
      };
    };
  };
}
