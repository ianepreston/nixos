# shellcheck shell=bash disable=SC2016
set -uo pipefail

marker=@marker@
pending=@pending@
alerted=@alerted@
retried=@retried@
webhook="$(cat @webhookFile@)"
server=@server@

notify() {
  code="$1"
  if [ -f "$marker" ] && [ "$(cat "$marker")" = "$code" ]; then
    echo "join code $code already announced, skipping"
    return 0
  fi

  payload="$(@jq@/bin/jq -nc \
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
  if printf 'url = "%s"\n' "$webhook" |
    @curl@/bin/curl -fsS --max-time 15 -K - \
      -X POST -H 'Content-Type: application/json' -d "$payload"; then
    echo "announced join code $code"
    echo "$code" >"$marker"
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
  # comparison would take the whole unit down.
  pcode=
  if [ -f "$pending" ]; then
    read -r pcode _rest <"$pending" || true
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
  printf '%s %s\n' "$code" "$when" >"$pending"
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

# Route one tagged event. The sed programs in the replay and live
# passes own the journal wording.
dispatch() {
  while read -r tag code when; do
    case "$tag" in
      reg) handle_reg "$code" "${when:-$(date +%s)}" ;;
      active) handle_active "$code" ;;
    esac
  done
}

journalctl=@systemd@/bin/journalctl
sed=@gnused@/bin/sed

# Position first, read second — see the cursor constraint in joincode.nix.
# `--show-cursor` appends a `-- cursor: <id>` line after the
# last entry, which is what -n 1 is here to produce cheaply.
#
# `|| true` because NixOS generates this script with `set -e`,
# so with pipefail any stage exiting non-zero aborts the unit.
# No stage here currently does (journalctl exits 0 for a unit
# with no entries); it is insurance for a future filter that
# exits non-zero on no-match, as grep does. An empty cursor
# selects the live pass's follow-from-now branch.
cursor="$("$journalctl" -u podman-valheim.service -b -n 1 -o cat --show-cursor 2>/dev/null |
  "$sed" -n 's/^-- cursor: //p')" || true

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
# shape in the sed filters: not to announce from, but to know that a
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
# `|| true` protects against no-match failures, as in the cursor read.
#
# `-o short-unix` rather than `-o cat` for this pass only.
# The backlog can end on an *unconfirmed* registration, and
# seeding the watchdog's deadline from it needs that line's
# real timestamp — `date +%s` would restart the clock at unit
# start and a restart during an outage would postpone the
# alert indefinitely. The live pass keeps `-o cat`,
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
backlog="$("$journalctl" -u podman-valheim.service -b --lines=all -o short-unix 2>/dev/null |
  "$sed" -n -E \
    -e 's/^([0-9]+)\.[0-9]+ .*with join code ([0-9]+) and IP .* is active.*/active \2 \1/p' \
    -e 's/^([0-9]+)\.[0-9]+ .*registered with join code ([0-9]+).*/reg \2 \1/p' |
  tail -1)" || true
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
"$journalctl" -u podman-valheim.service "$@" -o cat |
  "$sed" -n -E -u \
    -e 's/.*with join code ([0-9]+) and IP .* is active.*/active \1/p' \
    -e 's/.*registered with join code ([0-9]+).*/reg \1/p' |
  dispatch
