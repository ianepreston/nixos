# shellcheck shell=bash
set -eu
out=@textfileDir@/valheim.prom
mkdir -p "$(dirname "$out")"

up=0
rss=0
uptime=0
cgmem=0
players=
@joincodeGaugeReadLine@

# `|| true` so `set -e` survives the no-match case: pgrep exits
# 1 when the server is down, which is a value we want to
# publish (up=0), not an error that should kill the unit.
pid=$(pgrep -f valheim_server.x86_64 | head -1 || true)
if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
  up=1

  rss_kb=$(awk '/^VmRSS:/{print $2}' "/proc/$pid/status" 2>/dev/null || true)
  [ -n "$rss_kb" ] || rss_kb=0
  rss=$((rss_kb * 1024))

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
if [ -e @rosterReady@ ]; then
  players=$(awk 'END { print NR }' @roster@ 2>/dev/null || true)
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
if [ -r @relayTotalsFile@ ]; then
  read -r stalls timeouts <@relayTotalsFile@ || true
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
tailcursor=$(journalctl -u podman-valheim.service -n 1 -o cat --show-cursor 2>/dev/null |
  awk '/^-- cursor: /{ print substr($0, 12) }' || true)

if [ -s @relayCursorFile@ ]; then
  # awk rather than grep for the tally: one pass has to yield
  # three things — two independent counts and the trailing
  # cursor.
  delta=$(journalctl -u podman-valheim.service -o cat --show-cursor \
    --after-cursor="$(cat @relayCursorFile@)" \
    --grep=@relayJournalPattern@ 2>/dev/null |
    awk '
        /@relayStallMatch@/   { s++ }
        /@relayTimeoutMatch@/ { t++ }
        /^-- cursor: /         { c = substr($0, 12) }
        END { printf "%d %d %s\n", s, t, c }
      ' || true)
  read -r dstalls dtimeouts dcursor <<<"$delta" || true
  case "$dstalls" in "" | *[!0-9]*) dstalls=0 ;; esac
  case "$dtimeouts" in "" | *[!0-9]*) dtimeouts=0 ;; esac
  stalls=$((stalls + dstalls))
  timeouts=$((timeouts + dtimeouts))
  # `--show-cursor` reports the position the scan *ended* at,
  # not the last matching entry (observed: a run with an
  # impossible --grep pattern still prints the unit's tail
  # cursor). So the cursor advances to the tail every run,
  # matches or not, and an idle server never re-scans a
  # growing span.
  #
  # The fallback covers the one case that prints nothing at
  # all: a unit with no journal entries yet. Kept because the
  # end-cursor behaviour is observed rather than documented.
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
# reason the .prom is: a torn write is silent here, and
# worse than a crash. A half-written cursor makes journalctl
# fail its seek ("Failed to seek to cursor: Invalid
# argument") — which prints no `-- cursor:` line at all, so
# the empty-cursor fallback quietly jumps to the tail and every
# entry in between goes uncounted, with nothing in the log to
# say so. A torn totals file just reads back as garbage and
# is floored to 0 by the numeric guards, silently discarding
# the running total.
#
# `if` rather than `[ -n … ] && …`: the script runs under the
# `set -e` NixOS injects into `script =`, and a bare `&&` list
# whose left side is false returns non-zero, which would kill
# the unit on the ordinary "unit has no journal entries yet"
# path.
if [ -n "$dcursor" ]; then
  ctmp=$(mktemp -p @stateDir@ .journal-cursor.XXXXXX)
  printf '%s\n' "$dcursor" >"$ctmp"
  mv "$ctmp" @relayCursorFile@
fi
ttmp=$(mktemp -p @stateDir@ .relay-totals.XXXXXX)
printf '%s %s\n' "$stalls" "$timeouts" >"$ttmp"
mv "$ttmp" @relayTotalsFile@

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
  echo "# HELP valheim_peer_relay_stall_total PlayFab relay faults that suspended TX to a peer ('Failed to send, suspend TX'). Each one freezes every ZDO that peer owned for up to the 90s ZRpc timeout. Counted incrementally from a saved journal cursor, so it survives journald vacuuming; resets only if @stateDir@ is lost."
  echo "# TYPE valheim_peer_relay_stall_total counter"
  echo "valheim_peer_relay_stall_total $stalls"
  echo "# HELP valheim_zrpc_timeout_total Peers evicted by Valheim's 90s ZRpc timeout ('ZRpc timeout detected'), which is when the objects a stalled peer owned unfreeze. Trails valheim_peer_relay_stall_total, since a peer that reconnects in time never times out."
  echo "# TYPE valheim_zrpc_timeout_total counter"
  echo "valheim_zrpc_timeout_total $timeouts"
  if [ -n "$players" ]; then
    echo "# HELP valheim_players_online Players currently connected, from the valheim-player-notify roster. Absent rather than 0 whenever that roster is missing or mid-rebuild, so no-data and nobody-online stay distinguishable."
    echo "# TYPE valheim_players_online gauge"
    echo "valheim_players_online $players"
  fi
  @joincodeGaugeEmitLine@
} >"$tmp"
chmod 0644 "$tmp"
mv "$tmp" "$out"
