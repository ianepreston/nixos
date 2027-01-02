#!/usr/bin/env bash
# Usage: pg-collation-fix.sh --host HOST [--target-user USER] [--check]
#
# Repairs PostgreSQL databases on HOST whose recorded collation version no
# longer matches the OS (glibc) collation library: for each one, stop the
# app units that write to it, dump it, REINDEX, REFRESH COLLATION VERSION,
# and start the units again. --check reports the mismatches and changes
# nothing. Procedure and rationale: docs/runbooks/postgresql-collation.md.
#
# Writer units come from HOST's recovery manifest (`myRecovery.manifest`,
# kind = "postgres" entries), so an app that declares its database for
# recovery is covered here too. Databases fixed in reverse recovery order.
#
# Trust boundary (as in scripts/recovery.sh): manifest values are validated
# with jq and reach the target only as @sh-quoted bash assignments prepended
# to scripts/_pg-collation-fix/remote.sh. The program travels on ssh's stdin;
# the ssh command line is a fixed string, and a run succeeds only when the
# target prints this run's random completion marker.
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
remote_script=$script_dir/_pg-collation-fix/remote.sh

usage() {
  sed -n '2,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

host="" target_user=ipreston check=false
while [ $# -gt 0 ]; do
  case "$1" in
    --host) host=${2:-} && shift ;;
    --target-user) target_user=${2:-} && shift ;;
    --check) check=true ;;
    *) usage ;;
  esac
  shift
done
[ -n "$host" ] || usage
[[ $host =~ ^[a-z0-9][a-z0-9-]*$ ]] || {
  echo "invalid host: $host" >&2
  exit 2
}
[[ $target_user =~ ^[a-z_][a-z0-9_-]*$ ]] || {
  echo "invalid user: $target_user" >&2
  exit 2
}

manifest=$(nix eval --json ".#nixosConfigurations.$host.config.myRecovery.manifest")

# Fails on a malformed entry rather than skipping it: a database whose
# writers can't be stopped must not be reindexed under them.
assignments=$(jq -r '
  def ok_db: test("^[A-Za-z0-9_]+$");
  def ok_unit: test("^[A-Za-z0-9@_.:-]+\\.service$");
  [to_entries[] | select(.value.kind == "postgres")]
  | sort_by(-.value.order)
  | map({db: .value.database, units: .value.units}) as $apps
  | if all($apps[]; (.db | ok_db) and (.units | type == "array") and all(.units[]; ok_unit))
    then .
    else error("manifest has a postgres entry with an invalid database or unit name")
    end
  | "APP_DBS=(\($apps | map(.db | @sh) | join(" ")))",
    "declare -A UNITS=(\($apps | map("[\(.db)]=\(.units | join(" ") | @sh)") | join(" ")))"
' <<<"$manifest")

nonce=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
[ -n "$nonce" ]
dump_dir=/var/backup/postgresql/collation-fix-$(date +%F)

# Same staging as scripts/recovery.sh: write the program to a private temp
# file on the target and run it with stdin closed, so nothing it starts can
# read the program or the marker. No single quote, so it nests in one.
# shellcheck disable=SC2016 # expanded on the target
stage_and_run='f=$(mktemp) || exit 1; trap "rm -f -- \"\$f\"" EXIT; cat >"$f" || exit 1; bash "$f" </dev/null'

set +e
{
  printf 'HOST=%q\nCHECK=%q\nDUMP_DIR=%q\n' "$host" "$check" "$dump_dir"
  printf '%s\n' "$assignments"
  cat "$remote_script"
  printf 'pg_collation_main\necho "PG-COLLATION-DONE %s"\n' "$nonce"
} | ssh -T -o StdinNull=no "$target_user@$host" "sudo bash -c '$stage_and_run'" |
  awk -v marker="PG-COLLATION-DONE $nonce" '
    { line = $0; sub(/\r$/, "", line) }
    line == marker { seen = 1; next }
    { print; fflush() }
    END { exit !seen }
  '
status=("${PIPESTATUS[@]}")
set -e
if [ "${status[1]}" -ne 0 ]; then
  exit "${status[1]}"
fi
if [ "${status[2]}" -ne 0 ]; then
  echo "[!] $host: the remote program did not report completion; treating it as failed" >&2
  exit 1
fi
