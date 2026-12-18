# shellcheck shell=bash
set -eu
out=@textfileDir@/rollback-root.prom
mkdir -p "$(dirname "$out")"
failed=0
ts=0
if [ -e @marker@ ]; then
  failed=1
  ts=$(stat -c %Y @marker@ 2>/dev/null || echo 0)
fi
tmp=$(mktemp -p "$(dirname "$out")" .rollback-root.prom.XXXXXX)
{
  echo "# HELP rollback_root_prune_failed Whether the last initrd @old_roots prune failed (1) or not (0)."
  echo "# TYPE rollback_root_prune_failed gauge"
  echo "rollback_root_prune_failed $failed"
  echo "# HELP rollback_root_prune_last_failure_timestamp_seconds Unix time the prune-failed marker was last written (0 if none)."
  echo "# TYPE rollback_root_prune_last_failure_timestamp_seconds gauge"
  echo "rollback_root_prune_last_failure_timestamp_seconds $ts"
} >"$tmp"
chmod 0644 "$tmp"
mv "$tmp" "$out"
