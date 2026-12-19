# shellcheck shell=bash
set -eu
[ -d "$DIR" ] || exit 0
find "$DIR" -type d ! -perm -0555 -exec chmod a+rx {} + || true
find "$DIR" -type f ! -perm -0444 -exec chmod a+r {} + || true
