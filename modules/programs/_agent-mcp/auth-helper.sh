#!/usr/bin/env bash
# Print an MCP Authorization header or headers JSON from a runtime token
# file. Usage: auth-helper.sh header|json TOKEN_FILE
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: auth-helper.sh header|json TOKEN_FILE" >&2
  exit 2
fi

mode=$1
token_file=$2
token=$(<"$token_file")
token=${token//$'\r'/}
token=${token//$'\n'/}

case "$mode" in
  header)
    printf 'Bearer %s\n' "$token"
    ;;
  json)
    jq -cn --arg value "Bearer $token" '{Authorization: $value}'
    ;;
  *)
    echo "usage: auth-helper.sh header|json TOKEN_FILE" >&2
    exit 2
    ;;
esac
