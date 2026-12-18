# shellcheck shell=bash
set -euo pipefail
if [ ! -s "@secretPath@" ]; then
  echo "ERROR: sops secret @secretPath@ is empty — refusing to clear @dbName@ postgres password" >&2
  exit 1
fi
@postgresql@/bin/psql -tAc \
  "ALTER USER @dbName@ WITH PASSWORD '$(cat @secretPath@)'"
