# shellcheck shell=bash
set -eu
count=""
oldest=""
if [ -r "$DB" ]; then
  # `.timeout` (dot-command via -cmd) sets the busy timeout
  # without emitting a result row — a `PRAGMA busy_timeout=…`
  # inside the SQL would print its value and pollute the
  # scalar output. Read-only against a rollback-journal db,
  # so the timeout only matters for the brief window Mylar
  # holds an EXCLUSIVE write lock.
  count=$(sqlite3 -readonly -cmd '.timeout 5000' -batch "$DB" \
    "SELECT (SELECT COUNT(*) FROM issues WHERE Status='Snatched') + (SELECT COUNT(*) FROM annuals WHERE Status='Snatched' AND NOT Deleted);" 2>/dev/null || echo "")
  oldest=$(sqlite3 -readonly -cmd '.timeout 5000' -batch "$DB" \
    "SELECT COALESCE(MAX(strftime('%s','now','localtime') - strftime('%s', latest)), 0) FROM (SELECT MAX(s.DateAdded) AS latest FROM issues i JOIN snatched s ON s.IssueID=i.IssueID WHERE i.Status='Snatched' GROUP BY i.IssueID UNION ALL SELECT MAX(s.DateAdded) AS latest FROM annuals a JOIN snatched s ON s.IssueID=a.IssueID WHERE a.Status='Snatched' AND NOT a.Deleted GROUP BY a.IssueID);" 2>/dev/null || echo "")
fi
# On a read failure (db locked / query error) leave the
# previous .prom in place rather than publishing a misleading
# zero, and still exit 0 so the unit doesn't trip
# SystemdUnitFailed for a transient lock.
case "$count" in "" | *[!0-9]*)
  echo "mylar3-snatched-metrics: query failed, leaving previous metrics" >&2
  exit 0
  ;;
esac
case "$oldest" in "" | *[!0-9]*) oldest=0 ;; esac
tmp=$(mktemp -p "$(dirname "$OUT")" .mylar3.prom.XXXXXX)
{
  echo "# HELP mylar3_snatched_issues Issues (incl. annuals) currently in Mylar's Snatched state (awaiting download/import)."
  echo "# TYPE mylar3_snatched_issues gauge"
  echo "mylar3_snatched_issues $count"
  echo "# HELP mylar3_snatched_oldest_seconds Age in seconds of the longest-outstanding Snatched issue, measured from its most recent snatch."
  echo "# TYPE mylar3_snatched_oldest_seconds gauge"
  echo "mylar3_snatched_oldest_seconds $oldest"
} >"$tmp"
chmod 0644 "$tmp"
mv "$tmp" "$OUT"
