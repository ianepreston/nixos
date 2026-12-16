#!/usr/bin/env bash
# Read an inference host's primary API key in the format its published
# contract declares (`myInference.published.operator.apiKeyFile`,
# `apiKeyFormat`, `apiKeyEnvVar`), so no caller parses a credential file
# itself.
#
#   scripts/llm-api-key.sh spec <host>
#       `key_file=`, `key_format=` and `key_var=` shell assignments, quoted,
#       from the flake; callers `eval` them. No credential is read.
#   scripts/llm-api-key.sh read <host>
#       The key on stdout, read as root on <host>: sudo on the host itself,
#       otherwise over the caller's existing ssh master to <host>.
#
# Prepended to a script fed to `bash -s` on the serving host (or sourced),
# this file only defines `llm_api_key <file> <format> [<env var>]`, which
# prints the key. The key goes to stdout and nowhere else: never argv, a
# log, a file or stderr, whose messages name the file but not its contents.
# The function runs on the serving host with GNU sed.

# `env`: lines of `<var>=<key>[,<key>...]`, the primary key first (a
# llama-server key list). `raw`: the key alone on the first line. A CRLF
# line ending is not part of the key: a stray `\r` would reach an HTTP
# client, which rejects the header with the whole value in its error.
llm_api_key() {
  local file=$1 format=$2 var=${3:-} key LC_ALL=C
  case $format in
    env)
      case $var in '' | [0-9]* | *[!A-Za-z0-9_]*)
        echo "llm_api_key: invalid variable name '$var' for an env key file" >&2
        return 2
        ;;
      esac
      key=$(sed -n "/^${var}=/{s/^${var}=\([^,]*\).*/\1/p;q;}" "$file") || return 1
      ;;
    raw)
      key=$(head -n 1 -- "$file") || return 1
      ;;
    *)
      echo "llm_api_key: unknown key format '$format'" >&2
      return 2
      ;;
  esac
  key=${key%$'\r'}
  if [ -z "$key" ]; then
    echo "llm_api_key: no key in $file" >&2
    return 1
  fi
  case $key in *[![:graph:]]*)
    echo "llm_api_key: the key in $file is not printable ASCII" >&2
    return 1
    ;;
  esac
  printf '%s\n' "$key"
}

if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then
  set -euo pipefail
  usage() {
    echo "usage: $0 spec|read <host>" >&2
    exit 2
  }
  [ $# -eq 2 ] || usage
  action=$1
  host=$2
  spec() {
    "$(dirname -- "$0")/llm-host-attr.sh" "$host" operator --json | python3 -c '
import json, shlex, sys
o = json.load(sys.stdin)
for name, value in (
    ("key_file", o["apiKeyFile"]),
    ("key_format", o["apiKeyFormat"]),
    ("key_var", o["apiKeyEnvVar"] or ""),
):
    print(f"{name}={shlex.quote(value)}")'
  }
  case $action in
    spec) spec ;;
    read)
      key_file='' key_format='' key_var=''
      assignments=$(spec)
      eval "$assignments"
      # The function's source and the file's path, format and variable
      # name go to the host; only the key comes back.
      body="$(declare -f llm_api_key)
llm_api_key \"\$@\""
      if [ "$(hostname)" = "$host" ]; then
        sudo -- bash -s -- "$key_file" "$key_format" "$key_var" <<<"$body"
      else
        # shellcheck disable=SC2029 # client-side expansion is intended
        ssh "$host" "sudo -- bash -s -- $(printf '%q ' "$key_file" "$key_format" "$key_var")" <<<"$body"
      fi
      ;;
    *) usage ;;
  esac
fi
