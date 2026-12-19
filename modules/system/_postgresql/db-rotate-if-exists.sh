# shellcheck shell=bash
if [ ! -s "@secretPath@" ]; then
  echo "ERROR: sops secret @secretPath@ is empty — refusing to clear the @role@ postgres password" >&2
  exit 1
fi

# Only on an existing role: on first boot the backend
# creates it, from the same secret, a moment later.
if @psql@ -tAc "SELECT 1 FROM pg_roles WHERE rolname='@role@'" | grep -q 1; then
  # psql reads the secret itself and sends it as a quoted
  # literal, so the value is never parsed as SQL and never
  # sits in any process's argv; a failed read aborts rather
  # than clear the password. The SETs keep the statement, and
  # so the literal, out of the server log. Same pattern and
  # reasons as db-password.sh.
  @psql@ -X -v ON_ERROR_STOP=1 <<'SQL'
SET log_min_error_statement = panic;
SET log_statement = none;
SET log_min_duration_statement = -1;
SET log_min_duration_sample = -1;
SET log_transaction_sample_rate = 0;
\set passwd `cat @secretPath@`
\if :SHELL_ERROR
DO $$BEGIN RAISE EXCEPTION 'could not read @secretPath@'; END$$;
\endif
ALTER ROLE "@role@" WITH PASSWORD :'passwd';
SQL
fi
