# shellcheck shell=bash
input=$(cat)
model=$(jq -r '.model.display_name' <<<"$input")
cwd=$(jq -r '.workspace.current_dir' <<<"$input")
cost=$(jq -r '.cost.total_cost_usd // 0' <<<"$input")

# context_window.* is populated by Claude Code from the most recent
# API response, so the limit tracks the active model (200k vs 1M).
# current_usage is null before the first API call and after /compact.
pct=$(jq -r '.context_window.used_percentage // 0' <<<"$input" | cut -d. -f1)
limit=$(jq -r '.context_window.context_window_size // 200000' <<<"$input")
tokens=$(jq -r '
  (.context_window.current_usage // {}) as $u
  | ($u.input_tokens // 0)
    + ($u.cache_read_input_tokens // 0)
    + ($u.cache_creation_input_tokens // 0)
' <<<"$input")

# Subscription rate limits arrive on stdin only after the session's first
# API response, and either window can be absent.
mapfile -t rl_values < <(jq -r '
  (.rate_limits // {}) as $r
  | [
      ($r.five_hour.used_percentage // ""),
      ($r.five_hour.resets_at // ""),
      ($r.seven_day.used_percentage // ""),
      ($r.seven_day.resets_at // ""),
      (if ($r.five_hour.used_percentage // "") == "" then ""
       else ($r.five_hour.used_percentage | floor | tostring) end),
      (if ($r.seven_day.used_percentage // "") == "" then ""
       else ($r.seven_day.used_percentage | floor | tostring) end)
    ] | map(tostring) | .[]
' <<<"$input")
five_pct="${rl_values[0]:-}"
five_reset="${rl_values[1]:-}"
seven_pct="${rl_values[2]:-}"
seven_reset="${rl_values[3]:-}"
five_show="${rl_values[4]:-}"
seven_show="${rl_values[5]:-}"

branch=$(git -C "$cwd" branch --show-current 2>/dev/null || true)
dir=$(basename "$cwd")

usage=""
if [ -n "$five_show" ]; then
  usage="$usage 5h ${five_show}%"
fi
if [ -n "$seven_show" ]; then
  usage="$usage 7d ${seven_show}%"
fi
if [ -n "$usage" ]; then
  usage=" |$usage"
fi

num_gt() {
  jq -ne --arg a "$1" --arg b "$2" '($a | tonumber) > ($b | tonumber)' >/dev/null 2>&1
}

num_eq() {
  jq -ne --arg a "$1" --arg b "$2" '($a | tonumber) == ($b | tonumber)' >/dev/null 2>&1
}

# Concurrent Claude sessions re-render independently, and an idle session can
# still carry older window values. Merge per window under flock: a later
# resets_at replaces the previous window, and for the same reset only a higher
# percentage updates it. Only a real change advances the update timestamp.
# Any failure here is swallowed so the status line still prints.
write_metrics() {
  local dir="$1"
  local in_five_pct="$2"
  local in_five_reset="$3"
  local in_seven_pct="$4"
  local in_seven_reset="$5"
  local prom="$dir/claude-usage.prom"
  local lock="$dir/.claude-usage.lock"
  local line
  local old_five_pct=""
  local old_five_reset=""
  local old_seven_pct=""
  local old_seven_reset=""
  local changed=0
  local updated
  local tmp
  local nl=$'\n'
  local content

  exec 9>"$lock" || return 0
  # Bound the wait so a stuck holder cannot stall the status line.
  flock -x -w 5 9 || return 0

  if [ -f "$prom" ]; then
    while IFS= read -r line; do
      case "$line" in
        'claude_usage_percent{window="five_hour"} '*) old_five_pct="${line##* }" ;;
        'claude_usage_resets_at_seconds{window="five_hour"} '*) old_five_reset="${line##* }" ;;
        'claude_usage_percent{window="seven_day"} '*) old_seven_pct="${line##* }" ;;
        'claude_usage_resets_at_seconds{window="seven_day"} '*) old_seven_reset="${line##* }" ;;
      esac
    done <"$prom"
  fi

  local new_five_pct="$old_five_pct"
  local new_five_reset="$old_five_reset"
  local new_seven_pct="$old_seven_pct"
  local new_seven_reset="$old_seven_reset"

  if [ -n "$in_five_pct" ] && [ -n "$in_five_reset" ]; then
    if [ -z "$old_five_pct" ] || [ -z "$old_five_reset" ] ||
      num_gt "$in_five_reset" "$old_five_reset" ||
      { num_eq "$in_five_reset" "$old_five_reset" && num_gt "$in_five_pct" "$old_five_pct"; }; then
      if [ "$in_five_reset" != "$old_five_reset" ] || [ "$in_five_pct" != "$old_five_pct" ]; then
        changed=1
      fi
      new_five_pct="$in_five_pct"
      new_five_reset="$in_five_reset"
    fi
  fi

  if [ -n "$in_seven_pct" ] && [ -n "$in_seven_reset" ]; then
    if [ -z "$old_seven_pct" ] || [ -z "$old_seven_reset" ] ||
      num_gt "$in_seven_reset" "$old_seven_reset" ||
      { num_eq "$in_seven_reset" "$old_seven_reset" && num_gt "$in_seven_pct" "$old_seven_pct"; }; then
      if [ "$in_seven_reset" != "$old_seven_reset" ] || [ "$in_seven_pct" != "$old_seven_pct" ]; then
        changed=1
      fi
      new_seven_pct="$in_seven_pct"
      new_seven_reset="$in_seven_reset"
    fi
  fi

  if [ "$changed" = 0 ]; then
    flock -u 9 || true
    return 0
  fi

  updated=$(date +%s) || return 0

  content="# HELP claude_usage_percent Share of each Claude subscription rate-limit window used, 0-100.${nl}"
  content+="# TYPE claude_usage_percent gauge${nl}"
  if [ -n "$new_five_pct" ] && [ -n "$new_five_reset" ]; then
    content+="claude_usage_percent{window=\"five_hour\"} ${new_five_pct}${nl}"
  fi
  if [ -n "$new_seven_pct" ] && [ -n "$new_seven_reset" ]; then
    content+="claude_usage_percent{window=\"seven_day\"} ${new_seven_pct}${nl}"
  fi
  content+="# HELP claude_usage_resets_at_seconds When this Claude subscription rate-limit window resets, as Unix time.${nl}"
  content+="# TYPE claude_usage_resets_at_seconds gauge${nl}"
  if [ -n "$new_five_pct" ] && [ -n "$new_five_reset" ]; then
    content+="claude_usage_resets_at_seconds{window=\"five_hour\"} ${new_five_reset}${nl}"
  fi
  if [ -n "$new_seven_pct" ] && [ -n "$new_seven_reset" ]; then
    content+="claude_usage_resets_at_seconds{window=\"seven_day\"} ${new_seven_reset}${nl}"
  fi
  content+="# HELP claude_usage_updated_timestamp_seconds When the Claude usage metrics last changed, as Unix time.${nl}"
  content+="# TYPE claude_usage_updated_timestamp_seconds gauge${nl}"
  content+="claude_usage_updated_timestamp_seconds ${updated}${nl}"

  tmp=$(mktemp "$dir/.claude-usage.prom.XXXXXX") || return 0
  if ! printf '%s' "$content" >"$tmp"; then
    rm -f "$tmp"
    return 0
  fi
  if ! chmod 0644 "$tmp"; then
    rm -f "$tmp"
    return 0
  fi
  if ! mv -f "$tmp" "$prom"; then
    rm -f "$tmp"
    return 0
  fi
  flock -u 9 || true
  return 0
}

# Publish only where the module created the directory (terra). The old
# updated timestamp is preserved when an idle session re-renders old values.
output_dir="${CLAUDE_USAGE_DIR:-/var/lib/claude-usage}"
has_window=0
if [ -n "$five_pct" ] && [ -n "$five_reset" ]; then
  has_window=1
fi
if [ -n "$seven_pct" ] && [ -n "$seven_reset" ]; then
  has_window=1
fi
if [ -d "$output_dir" ] && [ "$has_window" = 1 ]; then
  (
    write_metrics "$output_dir" "$five_pct" "$five_reset" "$seven_pct" "$seven_reset"
  ) >/dev/null 2>&1 || true
fi

printf '%s | %s%s | ctx %d%% (%dk/%dk) | $%.2f%s' \
  "$model" "$dir" "${branch:+ ($branch)}" \
  "$pct" "$((tokens / 1000))" "$((limit / 1000))" "$cost" "$usage"
