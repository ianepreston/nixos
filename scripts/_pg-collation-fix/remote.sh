# shellcheck shell=bash
# Target-side half of scripts/pg-collation-fix.sh; runs as root.
#
# The driver prepends these assignments (validated, @sh-quoted):
#   HOST       expected hostname of the target
#   CHECK      "true" reports only, changes nothing
#   DUMP_DIR   where per-database pg_dump files go
#   APP_DBS    declared app databases, in the order they are fixed
#   UNITS      associative array: database -> space-separated writer units
# and appends a call to pg_collation_main followed by the run's completion
# marker, so the marker prints only when the function returned 0.
#
# A database is fixed one at a time: stop its writers, dump and list the
# dump, REINDEX, then REFRESH COLLATION VERSION, verify, start the writers.
# REFRESH without the REINDEX only hides the warning and leaves indexes built
# under the old collation order, so it never runs unless the REINDEX
# succeeded. Any failure stops the run with that database's writers still
# stopped and its dump kept: restarting an app over a half-repaired database
# is worse than the downtime.
set -Eeuo pipefail

die() {
  echo "[!] $*" >&2
  exit 1
}

psql_pg() {
  runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -At "$@"
}

pg_collation_main() {
  local db u owner versions entries
  local -a mismatched plan units
  local -A is_mismatched=()

  [ "$(hostname)" = "$HOST" ] || die "target hostname is $(hostname), expected $HOST"

  mapfile -t mismatched < <(psql_pg -d postgres -c "
    SELECT datname FROM pg_database
    WHERE datallowconn
      AND datcollversion IS NOT NULL
      AND datcollversion IS DISTINCT FROM pg_database_collation_actual_version(oid)
    ORDER BY datname")

  if [ ${#mismatched[@]} -eq 0 ]; then
    echo "[+] $HOST: no collation version mismatches"
    return 0
  fi
  for db in "${mismatched[@]}"; do is_mismatched[$db]=1; done

  # Databases no app declares go first: they have no writers to stop. Then
  # the declared ones in APP_DBS order, which the driver sets to reverse
  # recovery order so that providers other apps need at startup (the IdP)
  # are fixed last and already up when the rest restart.
  plan=()
  for db in "${mismatched[@]}"; do
    if [ -z "${UNITS[$db]+x}" ]; then plan+=("$db"); fi
  done
  for db in "${APP_DBS[@]}"; do
    if [ -n "${is_mismatched[$db]:-}" ]; then plan+=("$db"); fi
  done

  echo "[+] $HOST: PostgreSQL $(psql_pg -d postgres -c 'SHOW server_version'), $(getconf GNU_LIBC_VERSION)"
  for db in "${plan[@]}"; do
    versions=$(
      psql_pg -d postgres -v db="$db" <<'SQL'
SELECT datcollversion || ' -> ' || pg_database_collation_actual_version(oid)
FROM pg_database WHERE datname = :'db'
SQL
    )
    case "$db" in
      postgres | template1) owner="(system)" ;;
      *)
        if [ -n "${UNITS[$db]+x}" ]; then
          owner=${UNITS[$db]:-"no local writer units"}
        else
          owner="UNDECLARED: no myRecovery.apps entry (left by a retired app?)"
        fi
        ;;
    esac
    printf '    %-16s %s  %s\n' "$db" "$versions" "$owner"
  done

  if [ "$CHECK" = true ]; then
    return 0
  fi

  install -d -o postgres -g postgres -m 0700 "$DUMP_DIR"

  for db in "${plan[@]}"; do
    read -ra units <<<"${UNITS[$db]:-}"
    echo "[+] $db: $(date +%T)"
    if [ ${#units[@]} -gt 0 ]; then
      systemctl stop "${units[@]}"
      for u in "${units[@]}"; do
        if systemctl is-active --quiet "$u"; then die "$db: $u still active after stop"; fi
      done
    fi
    trap 'echo "[!] $db failed: writers (${units[*]:-none}) left stopped, dump in $DUMP_DIR" >&2' ERR

    runuser -u postgres -- pg_dump -Fc -d "$db" -f "$DUMP_DIR/$db.dump"
    entries=$(runuser -u postgres -- pg_restore --list "$DUMP_DIR/$db.dump")
    echo "    dumped ($(grep -vc '^;' <<<"$entries") entries)"

    # The database name reaches SQL only through current_database() and %I.
    psql_pg -d "$db" <<'SQL'
SELECT format('REINDEX DATABASE %I', current_database()) \gexec
SQL
    psql_pg -d "$db" <<'SQL'
SELECT format('ALTER DATABASE %I REFRESH COLLATION VERSION', current_database()) \gexec
SQL
    # A fresh connection: the stored version is read at connect time.
    [ "$(psql_pg -d "$db" -c "SELECT datcollversion = pg_database_collation_actual_version(oid) FROM pg_database WHERE datname = current_database()")" = t ] ||
      die "$db: versions still differ after refresh"
    trap - ERR

    if [ ${#units[@]} -gt 0 ]; then
      systemctl start "${units[@]}"
      echo "    started: $(systemctl is-active "${units[@]}" | paste -sd' ')"
    fi
  done

  echo "[+] $HOST: final state"
  psql_pg -d postgres -c "SELECT datname, datcollversion, pg_database_collation_actual_version(oid) FROM pg_database WHERE datcollversion IS NOT NULL ORDER BY 1" |
    sed 's/^/    /'
  echo "[+] dumps in $DUMP_DIR: delete them once the apps are confirmed healthy"
}
