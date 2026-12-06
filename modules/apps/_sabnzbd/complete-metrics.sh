# shellcheck shell=bash
set -eu

# Publishes, per top-level category under the sabnzbd complete dir, the age of
# the oldest file still there and the bytes held, as node_exporter
# textfile-collector metrics. Everything in complete/ is meant to be moved out
# by an importer, so a file that lingers is orphaned. Inputs (set by the unit):
#   COMPLETE_DIR  directory to scan
#   OUT           .prom file to write
#   RUN_UID/RUN_GID  owner of the NFS tree; root is squashed there and cannot
#                    read the job folders, so the scan drops to this identity

if [ ! -d "$COMPLETE_DIR" ]; then
  echo "downloads-complete-metrics: $COMPLETE_DIR is not a directory" >&2
  exit 1
fi

# Scan as the share's owner. Any find error (unreadable folder, NFS fault)
# fails the unit and leaves the previous .prom, rather than publishing a
# partial scan as truth. Files directly in complete/ (.DS_Store and the like)
# have no category and are skipped by the awk below.
scan=$(mktemp)
trap 'rm -f "$scan"' EXIT
setpriv --reuid="$RUN_UID" --regid="$RUN_GID" --clear-groups \
  find "$COMPLETE_DIR" -type f -printf '%T@\t%s\t%P\n' >"$scan"

now=$(date +%s)
tmp=$(mktemp -p "$(dirname "$OUT")" .downloads-complete.prom.XXXXXX)
{
  echo "# HELP downloads_complete_oldest_seconds Age in seconds of the oldest file under a category of the sabnzbd complete dir."
  echo "# TYPE downloads_complete_oldest_seconds gauge"
  echo "# HELP downloads_complete_bytes Total bytes under a category of the sabnzbd complete dir."
  echo "# TYPE downloads_complete_bytes gauge"
  awk -F'\t' -v now="$now" '
    index($3, "/") == 0 { next }
    {
      cat = substr($3, 1, index($3, "/") - 1)
      age = now - $1
      if (!(cat in oldest) || age > oldest[cat]) oldest[cat] = age
      bytes[cat] += $2
    }
    END {
      for (c in oldest) {
        l = c
        gsub(/\\/, "\\\\", l); gsub(/"/, "\\\"", l)
        printf "downloads_complete_oldest_seconds{category=\"%s\"} %d\n", l, oldest[c]
        printf "downloads_complete_bytes{category=\"%s\"} %d\n", l, bytes[c]
      }
    }
  ' "$scan" | sort
} >"$tmp"
chmod 0644 "$tmp"
mv "$tmp" "$OUT"
