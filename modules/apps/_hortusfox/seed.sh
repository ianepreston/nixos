#!/usr/bin/env bash
# Run as the mysql OS user: socket auth reaches the bootstrap superuser, so
# no database password is passed. The entrypoint starts Apache only after its
# migrations and first-boot rows exist, so /manifest.json is the ready gate.
set -euo pipefail

: "${CREDENTIALS_DIRECTORY:?CREDENTIALS_DIRECTORY is required}"
: "${HORTUSFOX_URL:?HORTUSFOX_URL is required}"
: "${DB_NAME:?DB_NAME is required}"

api_token=$(tr -d '\n' <"${CREDENTIALS_DIRECTORY}/api_token")
cronjob_token=$(tr -d '\n' <"${CREDENTIALS_DIRECTORY}/cronjob_token")
api_token_sql=${api_token//\'/\'\'}
cronjob_token_sql=${cronjob_token//\'/\'\'}

until curl -fs --max-time 5 -o /dev/null "${HORTUSFOX_URL}/manifest.json"; do
  sleep 5
done

mariadb -u mysql "${DB_NAME}" <<SQL
INSERT INTO ApiModel (token, admin, active)
SELECT '${api_token_sql}', 0, 1 FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM ApiModel WHERE token = '${api_token_sql}');
UPDATE ApiModel SET active = 0, admin = 0 WHERE token <> '${api_token_sql}';
UPDATE ApiModel SET active = 1, admin = 0 WHERE token = '${api_token_sql}';
UPDATE AppModel SET cronjob_pw = '${cronjob_token_sql}' WHERE id = 1;
SQL
