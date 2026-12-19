# shellcheck shell=bash
# postgres-app-runtime: tests-server's rendered myPostgresApp oneshots
# against a throwaway server in the build directory. $extensions,
# $ownerPassword and $grants are the rendered scripts; secret paths under
# /run/secrets are rewritten into the build directory, and their psql runs
# through a wrapper that records its argv (as does `cat`, which psql's
# backtick runs) so the test can prove no password reaches a command line.
set -euo pipefail

export PGDATA="$PWD/data" PGHOST="$PWD/sock" PGUSER=postgres PGDATABASE=postgres
secrets="$PWD/secrets"
mkdir -p "$PGHOST" "$secrets/sparkyfitness"

initdb -U postgres --auth=trust >/dev/null
# The superuser runs the oneshots over the socket, as `postgres` does on the
# host; every other role must authenticate with its password.
printf '%s\n' 'local all postgres trust' 'local all all scram-sha-256' >"$PGDATA/pg_hba.conf"
# Every path that can log statement text is on, so the oneshots must turn
# each off for their own session; log_min_error_statement stays at its
# default (error), as on the hosts.
pgLog="$PWD/postgres.log"
pg_ctl -w -l "$pgLog" -o "-k $PGHOST -c listen_addresses= -c log_statement=all \
  -c log_min_duration_statement=0 -c log_min_duration_sample=0 \
  -c log_statement_sample_rate=1 -c log_transaction_sample_rate=1" start >/dev/null
trap 'pg_ctl -w stop -m immediate >/dev/null || true' EXIT

wrap="$PWD/wrap" argvLog="$PWD/argv.log"
mkdir -p "$wrap"
: >"$argvLog"
for tool in psql cat; do
  printf '%s\n' "#!$(command -v bash)" \
    "printf '%s\\n' $tool \"\$@\" >>'$argvLog'" \
    "exec '$(command -v "$tool")' \"\$@\"" >"$wrap/$tool"
  chmod +x "$wrap/$tool"
done
for s in extensions ownerPassword grants; do
  sed -E -e "s|/run/secrets|$secrets|g" \
    -e "s|/nix/store/[^/ ]+/bin/psql|$wrap/psql|g" "${!s}" >"$s.sh"
done
ownerSecret="$secrets/sparkyfitness/db_password"
appSecret="$secrets/sparkyfitness/app_db_password"

# run <script>: a rendered oneshot, with the recording wrappers first on PATH.
run() { PATH="$wrap:$PATH" bash "$@"; }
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
  if run "$1" 2>"$1.err"; then fail "$1 accepted an empty secret"; fi
  grep -q "is empty — refusing to clear .*$2 postgres password" "$1.err" ||
    fail "$1: unexpected error: $(cat "$1.err")"
}

# What postgresql-setup's ensureDatabases/ensureUsers give both apps.
for r in bookorbit sparkyfitness; do
  q "CREATE ROLE $r LOGIN"
  q "CREATE DATABASE $r OWNER $r"
done

# Extensions: created by the superuser, idempotently.
run extensions.sh >/dev/null
run extensions.sh >/dev/null
expect extensions "$(q "SELECT string_agg(extname, ',' ORDER BY extname) FROM pg_extension WHERE extname <> 'plpgsql'" bookorbit)" "pg_trgm,uuid-ossp,vector"

# Owner password: set, rotated, and never cleared by an empty secret.
echo owner-one >"$ownerSecret"
run ownerPassword.sh >/dev/null
login sparkyfitness owner-one || fail "owner password not set"
: >"$ownerSecret"
refuses ownerPassword.sh sparkyfitness
login sparkyfitness owner-one || fail "empty owner secret changed the password"
echo owner-two >"$ownerSecret"
run ownerPassword.sh >/dev/null
login sparkyfitness owner-two || fail "owner password not rotated"
if login sparkyfitness owner-one; then fail "old owner password still accepted"; fi

# First boot: the grants apply, and the app role is left for the backend.
expect "public owner before grants" "$(q "SELECT nspowner::regrole FROM pg_namespace WHERE nspname = 'public'" sparkyfitness)" "pg_database_owner"
echo app-one >"$appSecret"
run grants.sh >/dev/null
expect createrole "$(q "SELECT rolcreaterole FROM pg_roles WHERE rolname = 'sparkyfitness'")" "t"
expect "public owner" "$(q "SELECT nspowner::regrole FROM pg_namespace WHERE nspname = 'public'" sparkyfitness)" "sparkyfitness"
expect "app role before the backend" "$(q "SELECT count(*) FROM pg_roles WHERE rolname = 'sparkyfitness_app'")" "0"
expect "owner superuser" "$(q "SELECT rolsuper FROM pg_roles WHERE rolname = 'sparkyfitness'")" "f"

# The backend creates its role as the owner, which CREATEROLE allows.
PGPASSWORD=owner-two psql -v ON_ERROR_STOP=1 -U sparkyfitness -d sparkyfitness \
  -c "CREATE ROLE sparkyfitness_app LOGIN PASSWORD 'app-one'" >/dev/null
login sparkyfitness_app app-one || fail "backend-created role cannot log in"

# Later rotations reach the existing role, quoting the value as a literal.
run grants.sh >/dev/null
login sparkyfitness_app app-one || fail "unchanged secret broke the app role"
printf '%s\n' "app'two\"" >"$appSecret"
run grants.sh >/dev/null
login sparkyfitness_app "app'two\"" || fail "app role password not rotated"
if login sparkyfitness_app app-one; then fail "old app password still accepted"; fi
: >"$appSecret"
refuses grants.sh sparkyfitness_app
login sparkyfitness_app "app'two\"" || fail "empty app secret changed the password"

# Owner values that break SQL spliced into text: each is set exactly, the
# previous one stops working, and the injection-shaped one runs no SQL.
prev=owner-two
used=(owner-one owner-two app-one "app'two\"")
for v in "lone'quote\"\\\$x" "doubled''quote\"\\\$x" \
  "x'; ALTER ROLE sparkyfitness SUPERUSER; --\"\\\$x"; do
  printf '%s' "$v" >"$ownerSecret"
  run ownerPassword.sh >/dev/null || fail "owner rotation failed for $v"
  login sparkyfitness "$v" || fail "owner password not set to $v"
  if login sparkyfitness "$prev"; then fail "old owner password $prev still accepted"; fi
  prev=$v
  used+=("$v")
done
expect "owner superuser after injection" "$(q "SELECT rolsuper FROM pg_roles WHERE rolname = 'sparkyfitness'")" "f"
printf '%s' "y'; ALTER ROLE sparkyfitness_app SUPERUSER; --" >"$appSecret"
run grants.sh >/dev/null
login sparkyfitness_app "y'; ALTER ROLE sparkyfitness_app SUPERUSER; --" || fail "app role injection value not set"
expect "app superuser after injection" "$(q "SELECT rolsuper FROM pg_roles WHERE rolname = 'sparkyfitness_app'")" "f"
used+=("y'; ALTER ROLE sparkyfitness_app SUPERUSER; --")

# psql's backtick read drops exactly one trailing newline.
printf 'nl-one\n\n' >"$ownerSecret"
run ownerPassword.sh >/dev/null
login sparkyfitness "nl-one"$'\n' || fail "two trailing newlines: want one kept"
if login sparkyfitness nl-one; then fail "two trailing newlines: both dropped"; fi
used+=(nl-one)
printf 'nl-two' >"$ownerSecret"
run ownerPassword.sh >/dev/null
login sparkyfitness nl-two || fail "no trailing newline: value changed"
used+=(nl-two)

# A failing ALTER exits non-zero (ON_ERROR_STOP) ...
q "ALTER ROLE sparkyfitness RENAME TO sparkyfitness_away"
echo owner-rejected-pw >"$ownerSecret"
if run ownerPassword.sh >/dev/null 2>&1; then fail "owner script exited 0 on a failed ALTER"; fi
q "ALTER ROLE sparkyfitness_away RENAME TO sparkyfitness"
login sparkyfitness nl-two || fail "failed ALTER changed the owner password"
used+=(owner-rejected-pw)
# The probe finds the app role, but the ALTER runs in the read-only
# postgres database and fails.
q "ALTER DATABASE postgres SET default_transaction_read_only = on" sparkyfitness
echo app-rejected-pw >"$appSecret"
if run grants.sh >/dev/null 2>&1; then fail "grants script exited 0 on a failed ALTER"; fi
q "ALTER DATABASE postgres RESET default_transaction_read_only" sparkyfitness
login sparkyfitness_app "y'; ALTER ROLE sparkyfitness_app SUPERUSER; --" ||
  fail "failed ALTER changed the app password"
printf '%s' "y'; ALTER ROLE sparkyfitness_app SUPERUSER; --" >"$appSecret"
used+=(app-rejected-pw)

# ... and so does an unreadable secret, rather than clearing the password.
# unreadable <script> <secret> <role> <current password>
unreadable() {
  chmod 000 "$2"
  if cat "$2" >/dev/null 2>&1; then fail "cannot make $2 unreadable (building as root?)"; fi
  if run "$1" >/dev/null 2>&1; then fail "$1 exited 0 on an unreadable secret"; fi
  chmod 600 "$2"
  login "$3" "$4" || fail "$1: unreadable secret changed the $3 password"
}
unreadable ownerPassword.sh "$ownerSecret" sparkyfitness nl-two
unreadable grants.sh "$appSecret" sparkyfitness_app "y'; ALTER ROLE sparkyfitness_app SUPERUSER; --"

# No password in any argv: the scripts never splice the value, and the
# recorded psql and cat command lines carry only paths.
for s in ownerPassword grants; do
  # shellcheck disable=SC2016 # the literal text `$(cat`
  if grep -qF '$(cat' "$s.sh"; then fail "$s.sh reads the secret through the shell"; fi
done
grep -qxF "$ownerSecret" "$argvLog" || fail "argv log missing the owner secret path"
grep -qxF "$appSecret" "$argvLog" || fail "argv log missing the app secret path"
for v in "${used[@]}"; do
  if grep -qF -- "$v" "$argvLog"; then fail "a password reached argv: $v"; fi
done

# Nor the server log. The canary shows a failed statement is logged with
# its text at the default log_min_error_statement, and both failed ALTERs
# above did reach the server.
if PGOPTIONS="-c log_statement=none -c log_min_duration_statement=-1 -c log_min_duration_sample=-1 -c log_transaction_sample_rate=0" \
  q "ALTER USER no_such_role WITH PASSWORD 'canary-pw'" 2>/dev/null; then
  fail "canary ALTER succeeded"
fi
grep -qF "STATEMENT:  ALTER USER no_such_role WITH PASSWORD 'canary-pw'" "$pgLog" ||
  fail "the server does not log failed statements; the log check proves nothing"
grep -qF 'role "sparkyfitness" does not exist' "$pgLog" || fail "the owner's failed ALTER is not in the log"
grep -qF 'cannot execute ALTER ROLE in a read-only transaction' "$pgLog" ||
  fail "the app role's failed ALTER is not in the log"
# app-one is excluded: the fixture itself sends it, as the backend would.
for v in "${used[@]}"; do
  [ "$v" = app-one ] && continue
  # As sent, a quote is doubled inside the literal.
  sq="'"
  if grep -qF -e "$v" -e "${v//$sq/$sq$sq}" "$pgLog"; then
    fail "a password reached the server log: $v"
  fi
done

echo "postgres-app-runtime: extensions, grants and both rotations behave, quote-safe and off argv and the log"
# shellcheck disable=SC2154 # set by the runCommand builder
touch "$out"
