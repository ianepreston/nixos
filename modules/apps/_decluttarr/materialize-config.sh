# shellcheck shell=bash
set -euo pipefail

@readers@
read_key() {
  local label="$1"
  local val=""
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    val="$("read_${label}_key" 2>/dev/null | tr -d '\n\r' || true)"
    [ -n "$val" ] && {
      printf '%s' "$val"
      return 0
    }
    sleep 3
  done
  echo "decluttarr-config: failed to read $label after retries" >&2
  return 1
}

@keys@

tmp="@configFile@.tmp"
# The substituted format and argument list contain the upstream URL/key pairs.
# shellcheck disable=SC2182
printf @configFormat@ \
  @configArgs@ >"$tmp"
chmod 0444 "$tmp"
mv "$tmp" @configFile@
