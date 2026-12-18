# shellcheck shell=bash
set -euo pipefail

@psql@ -d @dbName@ -v ON_ERROR_STOP=1 <<'SQL'
ALTER ROLE @dbName@ WITH CREATEROLE;
ALTER SCHEMA public OWNER TO @dbName@;
SQL

if [ ! -s "@appPwPath@" ]; then
  echo "ERROR: sops secret @appPwPath@ is empty — refusing to clear the @appDbUser@ postgres password" >&2
  exit 1
fi

# Only on an existing role: on first boot the backend
# creates it, from the same secret, a moment later.
if @psql@ -tAc "SELECT 1 FROM pg_roles WHERE rolname='@appDbUser@'" | grep -q 1; then
  # Passed as a psql variable and referenced as a quoted SQL
  # literal so the value is escaped rather than interpolated
  # into the statement text.
  printf '%s\n' "ALTER ROLE \"@appDbUser@\" WITH PASSWORD :'passwd';" |
    @psql@ -v ON_ERROR_STOP=1 -v passwd="$(cat @appPwPath@)"
fi
