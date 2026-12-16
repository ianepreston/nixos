# shellcheck shell=bash
set -eu
oldest=0
if [ -d "$INCOMPLETE_DIR" ]; then
  oldest_mtime=$(find "$INCOMPLETE_DIR" -type f -printf '%T@\n' 2>/dev/null | sort -n | head -1 || true)
  if [ -n "$oldest_mtime" ]; then
    now=$(date +%s)
    oldest=$(awk -v now="$now" -v t="$oldest_mtime" 'BEGIN { printf "%d", now - t }')
  fi
fi
bytes=$(du -sb "$INCOMPLETE_DIR" 2>/dev/null | awk '{print $1}')
# du emits a numeric byte count; the fallback supplies zero for empty output.
# shellcheck disable=SC2223
: ${bytes:=0}
tmp=$(mktemp -p "$(dirname "$OUT")" .sabnzbd.prom.XXXXXX)
{
  echo "# HELP sabnzbd_incomplete_oldest_seconds Age in seconds of the oldest file under sabnzbd's incomplete dir."
  echo "# TYPE sabnzbd_incomplete_oldest_seconds gauge"
  echo "sabnzbd_incomplete_oldest_seconds $oldest"
  echo "# HELP sabnzbd_incomplete_dir_bytes Total bytes under sabnzbd's incomplete dir."
  echo "# TYPE sabnzbd_incomplete_dir_bytes gauge"
  echo "sabnzbd_incomplete_dir_bytes $bytes"
} >"$tmp"
chmod 0644 "$tmp"
mv "$tmp" "$OUT"
