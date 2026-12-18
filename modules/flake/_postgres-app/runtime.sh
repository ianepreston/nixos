# shellcheck shell=bash
# postgres-app-runtime: tests-server's rendered myPostgresApp oneshots
# against a throwaway server in the build directory. $extensions,
# $ownerPassword and $grants are the rendered scripts; secret paths under
# /run/secrets are rewritten into the build directory.
set -euo pipefail

export PGDATA="$PWD/data" PGHOST="$PWD/sock" PGUSER=postgres PGDATABASE=postgres
secrets="$PWD/secrets"
mkdir -p "$PGHOST" "$secrets/sparkyfitness"

initdb -U postgres --auth=trust >/dev/null
# The superuser runs the oneshots over the socket, as `postgres` does on the
# host; every other role must authenticate with its password.
printf '%s\n' 'local all postgres trust' 'local all all scram-sha-256' >"$PGDATA/pg_hba.conf"
pg_ctl -w -l "$PWD/postgres.log" -o "-k $PGHOST -c listen_addresses=" start >/dev/null
trap 'pg_ctl -w stop -m immediate >/dev/null || true' EXIT

for s in extensions ownerPassword grants; do
  sed "s|/run/secrets|$secrets|g" "${!s}" >"$s.sh"
done
ownerSecret="$secrets/sparkyfitness/db_password"
appSecret="$secrets/sparkyfitness/app_db_password"

q() { psql -v ON_ERROR_STOP=1 -tAc "$1" "${2:-postgres}"; }
fail() {
  echo "postgres-app-runtime: $*" >&2
  exit 1
}
expect() { [ "$2" = "$3" ] || fail "$1: got '$2', want '$3'"; }
# login <role> <password>: succeeds only with the role's current password.
login() { PGPASSWORD="$2" psql -U "$1" -d sparkyfitness -tAc 'SELECT 1' >/dev/null 2>&1; }
# refuses <script> <role>: exits non-zero naming the empty secret.
refuses() {
  if bash "$1" 2>"$1.err"; then fail "$1 accepted an empty secret"; fi
  grep -q "is empty — refusing to clear .*$2 postgres password" "$1.err" ||
    fail "$1: unexpected error: $(cat "$1.err")"
}

# What postgresql-setup's ensureDatabases/ensureUsers give both apps.
for r in bookorbit sparkyfitness; do
  q "CREATE ROLE $r LOGIN"
  q "CREATE DATABASE $r OWNER $r"
done

# Extensions: created by the superuser, idempotently.
bash extensions.sh >/dev/null
bash extensions.sh >/dev/null
expect extensions "$(q "SELECT string_agg(extname, ',' ORDER BY extname) FROM pg_extension WHERE extname <> 'plpgsql'" bookorbit)" "pg_trgm,uuid-ossp,vector"

# Owner password: set, rotated, and never cleared by an empty secret.
echo owner-one >"$ownerSecret"
bash ownerPassword.sh >/dev/null
login sparkyfitness owner-one || fail "owner password not set"
: >"$ownerSecret"
refuses ownerPassword.sh sparkyfitness
login sparkyfitness owner-one || fail "empty owner secret changed the password"
echo owner-two >"$ownerSecret"
bash ownerPassword.sh >/dev/null
login sparkyfitness owner-two || fail "owner password not rotated"
if login sparkyfitness owner-one; then fail "old owner password still accepted"; fi

# First boot: the grants apply, and the app role is left for the backend.
expect "public owner before grants" "$(q "SELECT nspowner::regrole FROM pg_namespace WHERE nspname = 'public'" sparkyfitness)" "pg_database_owner"
echo app-one >"$appSecret"
bash grants.sh >/dev/null
expect createrole "$(q "SELECT rolcreaterole FROM pg_roles WHERE rolname = 'sparkyfitness'")" "t"
expect "public owner" "$(q "SELECT nspowner::regrole FROM pg_namespace WHERE nspname = 'public'" sparkyfitness)" "sparkyfitness"
expect "app role before the backend" "$(q "SELECT count(*) FROM pg_roles WHERE rolname = 'sparkyfitness_app'")" "0"
expect "owner superuser" "$(q "SELECT rolsuper FROM pg_roles WHERE rolname = 'sparkyfitness'")" "f"

# The backend creates its role as the owner, which CREATEROLE allows.
PGPASSWORD=owner-two psql -v ON_ERROR_STOP=1 -U sparkyfitness -d sparkyfitness \
  -c "CREATE ROLE sparkyfitness_app LOGIN PASSWORD 'app-one'" >/dev/null
login sparkyfitness_app app-one || fail "backend-created role cannot log in"

# Later rotations reach the existing role, quoting the value as a literal.
bash grants.sh >/dev/null
login sparkyfitness_app app-one || fail "unchanged secret broke the app role"
printf '%s\n' "app'two\"" >"$appSecret"
bash grants.sh >/dev/null
login sparkyfitness_app "app'two\"" || fail "app role password not rotated"
if login sparkyfitness_app app-one; then fail "old app password still accepted"; fi
: >"$appSecret"
refuses grants.sh sparkyfitness_app
login sparkyfitness_app "app'two\"" || fail "empty app secret changed the password"

echo "postgres-app-runtime: extensions, grants and both rotations behave"
# shellcheck disable=SC2154 # set by the runCommand builder
touch "$out"
