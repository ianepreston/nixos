# shellcheck shell=bash
set -euo pipefail
if [ ! -s "@secretPath@" ]; then
  echo "ERROR: sops secret @secretPath@ is empty — refusing to clear @dbName@ postgres password" >&2
  exit 1
fi
# psql reads the secret itself (the backtick \set, which drops one trailing
# newline) and sends it as a quoted literal (:'passwd'), so the value is never
# parsed as SQL and never sits in any process's argv. A failed read leaves
# passwd empty, which ALTER would take as "clear the password", so it aborts
# instead; ON_ERROR_STOP turns any error into a non-zero exit. -X keeps a
# psqlrc from enabling ECHO, which would print the statement.
# The escaped literal is still part of the statement text, so the session
# first turns off every server path that logs statement text: on error
# (log_min_error_statement defaults to error, so a failed ALTER would be
# logged with its password), on receipt, by duration and by sampling.
@postgresql@/bin/psql -X -v ON_ERROR_STOP=1 -tA <<'SQL'
SET log_min_error_statement = panic;
SET log_statement = none;
SET log_min_duration_statement = -1;
SET log_min_duration_sample = -1;
SET log_transaction_sample_rate = 0;
\set passwd `cat @secretPath@`
\if :SHELL_ERROR
DO $$BEGIN RAISE EXCEPTION 'could not read @secretPath@'; END$$;
\endif
ALTER USER @dbName@ WITH PASSWORD :'passwd';
SQL
