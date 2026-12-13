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
    #                         every watcher start. The marker below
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
    # value. `handle_active` below drops the marker when the watchdog
    # has flagged the episode, so liveness gets announced even when
    # the digits do not change.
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
        # secret. Everything below is off by default for a root unit.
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

      script = ''
        set -uo pipefail

        marker=${joincodeMarker}
        pending=${joincodePending}
        alerted=${joincodeAlerted}
        retried=${joincodeRetried}
        webhook="$(cat ${config.sops.secrets.${config.myValheim.joincodeWebhookSecret}.path})"
        server=${config.virtualisation.oci-containers.containers.valheim.environment.SERVER_NAME}

        notify() {
          code="$1"
          if [ -f "$marker" ] && [ "$(cat "$marker")" = "$code" ]; then
            echo "join code $code already announced, skipping"
            return 0
          fi

          payload="$(${pkgs.jq}/bin/jq -nc \
            --arg code "$code" \
            --arg server "$server" \
            '{content: ("Valheim server **" + $server + "** is up.\nCrossplay join code: **" + $code
                        + "**\n_This code changes every time the server restarts._")}')"

          # url via `-K -` (stdin) so the webhook secret never lands
          # in the process cmdline. A failed POST must not kill the
          # watcher — log it and keep following the journal.
          #
          # `--max-time` bounds a *hung* POST: curl's default transfer
          # timeout is infinite, and this runs inside the
          # single-threaded `dispatch` read-loop, so a hang stalls all
          # journal routing — `pending` stops being written and
          # cleared, and the watchdog's is-active guard cannot see it
          # because a unit blocked in `recv` still reports active.
          #
          # Bare `--max-time`, not `-m 10 --retry 5`: `--retry` re-runs
          # the request after each timeout, so `-m` would bound one
          # attempt rather than the call, and every later event in the
          # loop pays the latency.
          #
          # Accepted cost: a timed-out POST is not retried inline, and
          # `handle_active` has already cleared `pending`, so the
          # watchdog cannot cover it either. The announcement is
          # delayed, not lost — the marker is only written on success,
          # and the `is active` line recurs on ordinary lobby
          # re-registration, which posts it.
          if printf 'url = "%s"\n' "$webhook" \
            | ${pkgs.curl}/bin/curl -fsS --max-time 15 -K - \
                -X POST -H 'Content-Type: application/json' -d "$payload"; then
            echo "announced join code $code"
            echo "$code" > "$marker"
          else
            echo "failed to post join code $code to discord" >&2
          fi
        }

        # A registration, i.e. a code the server has *offered*. Not
        # announced — only the `is active` line is trustworthy (see
        # Pass 1). Recorded so that a confirmation which never arrives
        # becomes observable: valheim-joincode-watchdog alerts on the
        # age of this file and valheim-metrics publishes it as a gauge.
        #
        # An unchanged code already pending keeps its original
        # timestamp. The server re-logs `registered with` on every
        # lobby re-registration, and rewriting the epoch each time
        # would walk the deadline forward forever and the watchdog
        # would never fire.
        handle_reg() {
          code="$1"
          when="$2"
          # `pcode` is pre-set because this script runs under
          # `set -u`: a torn or empty pending file makes `read`
          # return non-zero having assigned nothing, and an unbound
          # expansion below would take the whole unit down.
          pcode=
          if [ -f "$pending" ]; then
            read -r pcode _rest < "$pending" || true
            if [ "$pcode" = "$code" ]; then
              return 0
            fi
          fi
          # Reaching here means a *different* code is now pending,
          # which is a new episode: drop the watchdog's
          # already-announced flag so this one gets announced.
          # Without this, a restart that re-registers under a fresh
          # number and fails again inherits the old flag and goes
          # unreported.
          #
          # Don't clear `retried` here, tempting as it is. It is the
          # only pacing the watchdog's restart loop has, and this
          # branch is reachable *from that loop* — a probe whose
          # re-registration comes back with different digits (PlayFab
          # can mint two codes seconds apart). Clearing it would drop
          # the spacing to grace + one tick and bounce the container
          # every ~3 minutes, which joincodeRetryInterval and
          # ValheimServerRestartLoop exist to prevent. Only
          # handle_active, when the episode genuinely ends, clears it.
          rm -f "$alerted"
          printf '%s %s\n' "$code" "$when" > "$pending"
        }

        # A confirmation. Clears the pending registration, then
        # announces under the usual dedupe.
        #
        # The `alerted` branch: a container restart can re-register
        # the same digits, which the dedupe would suppress as "already
        # announced". When the watchdog has told the channel this code
        # is broken, drop the marker and let the confirmation through:
        # the news is liveness, not novelty.
        #
        # Don't drop the marker on every `reg` instead: that would
        # re-announce on each ordinary lobby re-registration — the
        # stale burst the dedupe exists to prevent.
        handle_active() {
          code="$1"
          # `retried` clears with `pending`: the episode is over, so
          # the watchdog's attempt counter and spacing clock are
          # both spent state. The next episode starts from zero.
          rm -f "$pending" "$retried"
          if [ -e "$alerted" ]; then
            echo "join code $code confirmed after being announced unconfirmed; re-announcing"
            rm -f "$marker" "$alerted"
          fi
          notify "$code"
        }

        # Route one tagged event. Tags come from the sed programs
        # below, which is the only place the journal's wording is
        # known.
        dispatch() {
          while read -r tag code when; do
            case "$tag" in
              reg) handle_reg "$code" "''${when:-$(date +%s)}" ;;
              active) handle_active "$code" ;;
            esac
          done
        }

        journalctl=${pkgs.systemd}/bin/journalctl
        sed=${pkgs.gnused}/bin/sed

        # Position first, read second — see the cursor note above.
        # `--show-cursor` appends a `-- cursor: <id>` line after the
        # last entry, which is what -n 1 is here to produce cheaply.
        #
        # `|| true` because NixOS generates this script with `set -e`,
        # so with pipefail any stage exiting non-zero aborts the unit.
        # No stage here currently does (journalctl exits 0 for a unit
        # with no entries); it is insurance for a future filter that
        # exits non-zero on no-match, as grep does. An empty cursor
        # selects the follow-from-now branch further down.
        cursor="$("$journalctl" -u podman-valheim.service -b -n 1 -o cat --show-cursor 2>/dev/null \
          | "$sed" -n 's/^-- cursor: //p')" || true

        # Pass 1 — backlog. The pattern matches the *authoritative*
        # line,
        #
        #   Session "<name>" with join code <N> and IP <ip>:<port> is active with <n> player(s)
        #
        # not `registered with join code <N>`, which reports the code
        # the server *offered* — PlayFab is free to reject and replace
        # it, and announcing it posts a code nobody can resolve. The
        # `is active` line cannot name a dead code: the server emits
        # it only after its own `Retry join-code check` countdown
        # confirms the code resolves. It is also the line the runbook
        # tells an operator to grep by hand.
        #
        # It can, however, fail to appear at all. Hence the `reg`
        # shape below: not to announce from, but to know that a
        # confirmation is *owed*, so its absence becomes something the
        # watchdog can act on.
        #
        # Don't also match `Created new join code <N>`: it fires ~3s
        # earlier but names every candidate, including ones that go on
        # to fail the retry check.
        #
        # `sed -n` capture rather than a positional read: the IP field
        # makes the match variable-length. Only the newest match is
        # dispatched; earlier ones in this boot are already stale.
        # `|| true` as for the cursor above.
        #
        # `-o short-unix` rather than `-o cat` for this pass only.
        # The backlog can end on an *unconfirmed* registration, and
        # seeding the watchdog's deadline from it needs that line's
        # real timestamp — `date +%s` would restart the clock at unit
        # start and a restart during an outage would postpone the
        # alert indefinitely. The live pass below keeps `-o cat`,
        # where the line has just arrived and now is its timestamp.
        #
        # Both sed programs stay anchored on `.*` prefixes, so the
        # `<epoch>.<usec> <host> <unit>:` prefix changes nothing about
        # what they match. The two shapes cannot collide: the
        # confirmation reads `" with join code"` and the registration
        # `"registered with join code"`, and only the former carries
        # `and IP … is active`. The image's third shape (`New session
        # server … that has join code ,` — note the empty code)
        # matches neither.
        backlog="$("$journalctl" -u podman-valheim.service -b --lines=all -o short-unix 2>/dev/null \
          | "$sed" -n -E \
              -e 's/^([0-9]+)\.[0-9]+ .*with join code ([0-9]+) and IP .* is active.*/active \2 \1/p' \
              -e 's/^([0-9]+)\.[0-9]+ .*registered with join code ([0-9]+).*/reg \2 \1/p' \
          | tail -1)" || true
        if [ -n "$backlog" ]; then
          # Only the newest event matters. If that is a confirmation,
          # announce it; if it is a registration with no confirmation
          # after it, this boot currently has an unconfirmed code and
          # the watchdog takes it from the pending file. Any earlier
          # code in the backlog is stale either way.
          printf '%s\n' "$backlog" | dispatch
        else
          echo "no join code in the journal for this boot yet; following for one"
        fi

        # Pass 2 — live. Following from the cursor means no historical
        # entry is re-emitted, so the marker is a guard against the
        # server relogging one unchanged code rather than the thing
        # holding back a replay burst.
        if [ -n "$cursor" ]; then
          set -- -f --after-cursor="$cursor"
        else
          # Empty journal for this unit this boot: nothing to anchor
          # to, so follow from now and take only new entries.
          set -- -b -f --lines=0
        fi

        # `-u` keeps this streaming: sed otherwise block-buffers into
        # a pipe and the announcement waits on a full buffer, which on
        # an idle server is unbounded.
        # No timestamp field here, unlike the backlog pass: `dispatch`
        # fills a missing one with `date +%s`, which is right for a
        # line that has just come off the journal.
        "$journalctl" -u podman-valheim.service "$@" -o cat \
          | "$sed" -n -E -u \
              -e 's/.*with join code ([0-9]+) and IP .* is active.*/active \1/p' \
              -e 's/.*registered with join code ([0-9]+).*/reg \1/p' \
          | dispatch
      '';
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
    # server by construction. The roster guard below is a safety net
    # against that being wrong.
    valheim-joincode-watchdog = {
      description = "Alert to Discord and re-register when a Valheim join code is never confirmed";
      # Same sops edge as the notifier above — without it the first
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

      script = ''
        set -uo pipefail

        pending=${joincodePending}
        alerted=${joincodeAlerted}
        retried=${joincodeRetried}
        roster=${playerRoster}
        rosterReady=${playerRosterReady}

        awk=${pkgs.gawk}/bin/awk
        systemctl=${pkgs.systemd}/bin/systemctl

        # Nothing registered, or the confirmation already landed and
        # the notifier cleared it. The overwhelmingly common case.
        if [ ! -f "$pending" ]; then
          exit 0
        fi

        # `if` rather than `&&`/`||` chains throughout this unit:
        # NixOS injects `set -e` into `script =`, so a bare test
        # returning non-zero kills the run.
        read -r code when _rest < "$pending" || exit 0
        case "$when" in
          "" | *[!0-9]*) exit 0 ;;
        esac

        now=$(date +%s)
        age=$(( now - when ))
        if [ "$age" -lt ${toString joincodeGraceSeconds} ]; then
          exit 0
        fi

        # ## Announce — once per episode
        #
        # `alerted` guards only the Discord half: one message per
        # episode, many restarts. Putting the retry behind it too
        # would fire exactly one restart per episode.
        if [ ! -e "$alerted" ]; then
          webhook="$(cat ${config.sops.secrets.${config.myValheim.joincodeWebhookSecret}.path})"
          server=${config.virtualisation.oci-containers.containers.valheim.environment.SERVER_NAME}

          # The wording matters: this message names a code too, so it
          # has to say plainly that the code is *not* expected to
          # work. Never reuse the healthy announcement's phrasing here.
          #
          # Where the host re-registers by itself the message does not
          # ask for a restart, so nobody hand-runs a probe the host
          # already runs on a timer. Without the player roster the
          # re-registration below never runs (see the roster guard),
          # so on a `playerNotify = false` host the message asks for
          # the restart instead. `selfheal` picks the branch.
          payload="$(${pkgs.jq}/bin/jq -nc \
            --arg code "$code" \
            --arg server "$server" \
            --arg mins "$(( age / 60 ))" \
            --arg every "$(( ${toString joincodeRetryInterval} / 60 ))" \
            --argjson selfheal ${pkgs.lib.boolToString config.myValheim.playerNotify} \
            '{content: ("⚠️ Valheim server **" + $server
                        + "** registered join code **" + $code + "** " + $mins
                        + "m ago, but PlayFab never confirmed it.\n"
                        + "**That code most likely does not work** — do not share it.\n"
                        + "_These come in episodes lasting 1-3.5h in which every "
                        + "registration fails. "
                        + (if $selfheal then
                            "While nobody is connected the host "
                            + "re-registers itself every " + $every + "m and will announce "
                            + "the code again when one takes, so normally there is nothing "
                            + "to do. It holds off while anyone is on rather than kicking "
                            + "them — if players are connected, restart by hand once they "
                            + "log off (#701)."
                          else
                            "This host does not re-register by itself — it has no player "
                            + "roster to prove it is empty — so restart podman-valheim by "
                            + "hand, and again ~" + $every + "m later if the code still "
                            + "does not confirm (#771)."
                          end)
                        + "_")}')"

          # Same `-K -` stdin trick as the notifier: the webhook must
          # not reach the process cmdline. A failed POST leaves
          # `alerted` unset so the next tick retries, which is the
          # right direction to fail for an outage alert.
          #
          # `--max-time` is load-bearing: the announce runs *before*
          # the retry below, and nothing else would end a hung POST.
          # `Type=oneshot` defaults to `TimeoutStartUSec=infinity`
          # (not the manager's 1min30s `DefaultTimeoutStartUSec`),
          # curl's default transfer timeout is infinite, and a timer
          # trigger on an already-running unit merges into the
          # existing job. So one hung POST would disable the watchdog
          # indefinitely — and a host-side network fault is one of the
          # things that makes PlayFab registration fail in the first
          # place. A fast failure is fine: curl exits non-zero, the
          # `else` branch logs it, and the retry below still runs.
          if printf 'url = "%s"\n' "$webhook" \
            | ${pkgs.curl}/bin/curl -fsS --max-time 15 -K - \
                -X POST -H 'Content-Type: application/json' -d "$payload"; then
            echo "announced unconfirmed join code $code (pending ''${age}s)"
            touch "$alerted"
          else
            echo "failed to post unconfirmed join code $code to discord" >&2
          fi
        fi

        # ## Re-register — repeatedly, for as long as it takes
        #
        # Everything below is independent of the block above: the
        # first tick of an episode does both, every later tick does
        # only this.

        # Two state guards before the roster one, both asking the
        # same question: can this probe possibly accomplish
        # anything? A restart that cannot is not a neutral retry,
        # it is an unwanted container bounce.
        #
        # The container must already be running. `pending` is a
        # file, so it outlives a deliberate `systemctl stop
        # podman-valheim` — and stopping the container is exactly
        # what an operator does while poking at a stuck code. The
        # roster guard does not cover this: the shutdown logs
        # `OnApplicationQuit`, which empties the roster, so a
        # stopped server looks maximally safe to restart. Without
        # this the watchdog resurrects a deliberately stopped
        # service within 15 minutes, possibly mid-image-pull.
        # `is-active` is also false while the unit is activating,
        # which costs at most one skipped tick during our own
        # restart.
        if ! "$systemctl" is-active --quiet podman-valheim.service; then
          exit 0
        fi

        # And the notifier must be running, because it is the only
        # thing that can ever clear `pending` and end the loop. If
        # it is dead or crash-looping, no confirmation will ever be
        # observed however many times the container re-registers,
        # so the loop would bounce a healthy server every 15
        # minutes indefinitely. That is the uncapped design's one
        # genuinely bad case, and it is cheap to exclude: no
        # observer, no probe.
        if ! "$systemctl" is-active --quiet valheim-joincode-notify.service; then
          exit 0
        fi

        # Roster guard. An episode should be a zero-player server by
        # construction (see the unit comment), but log lines can go
        # missing, so check, and fail towards not restarting.
        #
        # `ready` is what makes the roster answerable at all: the
        # notifier rebuilds it from scratch on every start and only
        # writes the marker afterwards (see playerRosterReady in
        # paths.nix). Missing marker, unreadable file, non-numeric
        # count and a non-zero count all land in the same `*` arm,
        # because "cannot tell" and "someone is on" call for the
        # same thing: do not bounce the server. So a crossplay host
        # with playerNotify = false gets detection and never
        # recovery; the alert text above tells the operator to
        # restart by hand.
        if [ ! -e "$rosterReady" ]; then
          exit 0
        fi
        players=$("$awk" 'END { print NR }' "$roster" 2>/dev/null || true)
        case "$players" in
          0) ;;
          *) exit 0 ;;
        esac

        # "<epoch> <count>": when the last re-registration went out,
        # and how many this episode has had. Both pre-set because
        # this runs under `set -u` and a torn or empty file makes
        # `read` return non-zero having assigned nothing — the same
        # foot-gun handle_reg's `pcode` guards against.
        last=0
        count=0
        if [ -f "$retried" ]; then
          read -r last count _rest < "$retried" || true
          case "$last" in
            "" | *[!0-9]*) last=0 ;;
          esac
          case "$count" in
            "" | *[!0-9]*) count=0 ;;
          esac
        fi

        # Spacing. `last=0` means nothing has been tried yet this
        # episode, and that probes immediately rather than waiting
        # out a first full interval: detection has already cost the
        # grace window plus a tick, and the episode may have ended
        # in between.
        if [ "$last" -gt 0 ] && [ $(( now - last )) -lt ${toString joincodeRetryInterval} ]; then
          exit 0
        fi

        count=$(( count + 1 ))

        # Stamped before the restart rather than after. Nothing
        # should be able to leave this unit having bounced the
        # container without recording that it did — that is the one
        # way a 15-minute loop turns into a 60-second one.
        printf '%s %s\n' "$now" "$count" > "$retried"

        # Not a cap: the loop does not stop here. Past this many
        # attempts the episode is longer than any on record, so the
        # transient explanation is wearing thin and the journal
        # should say so in a way `journalctl -p err` can find.
        if [ "$count" -ge ${toString joincodeRetryLoudAfter} ]; then
          echo "join code $code still unconfirmed after $count re-registrations over $(( age / 60 ))m; that is longer than any observed episode, so this may be a permanent PlayFab failure rather than a transient one (#701)" >&2
        fi

        echo "re-registering join code $code: restarting podman-valheim (attempt $count, pending ''${age}s)"

        # --no-block so this oneshot returns at once. A blocking
        # restart holds the unit open for the container's stop, which
        # is bounded only by podman's own stop timeout, and this
        # oneshot has no start timeout (see the announce note). A
        # wedged stop would wedge the watchdog, and the timer could
        # not start a second run. The exit status is worth nothing
        # anyway: whether the re-registration took is decided by the
        # `is active` line the notifier watches.
        "$systemctl" restart --no-block podman-valheim.service
      '';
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
