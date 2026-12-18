# shellcheck shell=bash
@psql@ -d @dbName@ -v ON_ERROR_STOP=1 <<'SQL'
@statements@
SQL
