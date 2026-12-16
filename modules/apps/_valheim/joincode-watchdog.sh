# Numeric template parameters are substituted by Nix before execution.
# shellcheck shell=bash disable=SC2016
set -uo pipefail

pending=@pending@
alerted=@alerted@
retried=@retried@
roster=@roster@
rosterReady=@rosterReady@

awk=@gawk@/bin/awk
systemctl=@systemd@/bin/systemctl

# Nothing registered, or the confirmation already landed and
# the notifier cleared it. The overwhelmingly common case.
if [ ! -f "$pending" ]; then
  exit 0
fi

# `if` rather than `&&`/`||` chains throughout this unit:
# NixOS injects `set -e` into `script =`, so a bare test
# returning non-zero kills the run.
read -r code when _rest <"$pending" || exit 0
case "$when" in
  "" | *[!0-9]*) exit 0 ;;
esac

now=$(date +%s)
age=$((now - when))
# shellcheck disable=SC2170
if [ "$age" -lt @graceSeconds@ ]; then
  exit 0
fi

# ## Announce — once per episode
#
# `alerted` guards only the Discord half: one message per
# episode, many restarts. Putting the retry behind it too
# would fire exactly one restart per episode.
if [ ! -e "$alerted" ]; then
  webhook="$(cat @webhookFile@)"
  server=@server@

  # The wording matters: this message names a code too, so it
  # has to say plainly that the code is *not* expected to
  # work. Never reuse the healthy announcement's phrasing here.
  #
  # Where the host re-registers by itself the message does not
  # ask for a restart, so nobody hand-runs a probe the host
  # already runs on a timer. Without the player roster the
  # re-registration never runs (see the roster guard),
  # so on a `playerNotify = false` host the message asks for
  # the restart instead. `selfheal` picks the branch.
  # shellcheck disable=SC1102
  payload="$(@jq@/bin/jq -nc \
    --arg code "$code" \
    --arg server "$server" \
    --arg mins "$((age / 60))" \
    --arg every "$((@retryInterval@ / 60))" \
    --argjson selfheal @playerNotify@ \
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
  # the retry, and nothing else would end a hung POST.
  # `Type=oneshot` defaults to `TimeoutStartUSec=infinity`
  # (not the manager's 1min30s `DefaultTimeoutStartUSec`),
  # curl's default transfer timeout is infinite, and a timer
  # trigger on an already-running unit merges into the
  # existing job. So one hung POST would disable the watchdog
  # indefinitely — and a host-side network fault is one of the
  # things that makes PlayFab registration fail in the first
  # place. A fast failure is fine: curl exits non-zero, the
  # `else` branch logs it, and the retry still runs.
  if printf 'url = "%s"\n' "$webhook" |
    @curl@/bin/curl -fsS --max-time 15 -K - \
      -X POST -H 'Content-Type: application/json' -d "$payload"; then
    echo "announced unconfirmed join code $code (pending ${age}s)"
    touch "$alerted"
  else
    echo "failed to post unconfirmed join code $code to discord" >&2
  fi
fi

# ## Re-register — repeatedly, for as long as it takes
#
# Re-registration is independent of the announcement: the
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
# recovery; the alert text tells the operator to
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
  read -r last count _rest <"$retried" || true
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
# shellcheck disable=SC2170
if [ "$last" -gt 0 ] && [ $((now - last)) -lt @retryInterval@ ]; then
  exit 0
fi

count=$((count + 1))

# Stamped before the restart rather than after. Nothing
# should be able to leave this unit having bounced the
# container without recording that it did — that is the one
# way a 15-minute loop turns into a 60-second one.
printf '%s %s\n' "$now" "$count" >"$retried"

# Not a cap: the loop does not stop here. Past this many
# attempts the episode is longer than any on record, so the
# transient explanation is wearing thin and the journal
# should say so in a way `journalctl -p err` can find.
# shellcheck disable=SC2170
if [ "$count" -ge @retryLoudAfter@ ]; then
  echo "join code $code still unconfirmed after $count re-registrations over $((age / 60))m; that is longer than any observed episode, so this may be a permanent PlayFab failure rather than a transient one (#701)" >&2
fi

echo "re-registering join code $code: restarting podman-valheim (attempt $count, pending ${age}s)"

# --no-block so this oneshot returns at once. A blocking
# restart holds the unit open for the container's stop, which
# is bounded only by podman's own stop timeout, and this
# oneshot has no start timeout (see the announce note). A
# wedged stop would wedge the watchdog, and the timer could
# not start a second run. The exit status is worth nothing
# anyway: whether the re-registration took is decided by the
# `is active` line the notifier watches.
"$systemctl" restart --no-block podman-valheim.service
