# shellcheck shell=bash
if [ ! -s "@secretPath@" ]; then
  echo "ERROR: sops secret @secretPath@ is empty — refusing to clear the @role@ postgres password" >&2
  exit 1
fi

# Only on an existing role: on first boot the backend
# creates it, from the same secret, a moment later.
if @psql@ -tAc "SELECT 1 FROM pg_roles WHERE rolname='@role@'" | grep -q 1; then
  # Passed as a psql variable and referenced as a quoted SQL
  # literal so the value is escaped rather than interpolated
  # into the statement text.
  printf '%s\n' "ALTER ROLE \"@role@\" WITH PASSWORD :'passwd';" |
    @psql@ -v ON_ERROR_STOP=1 -v passwd="$(cat @secretPath@)"
fi
