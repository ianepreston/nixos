#!/usr/bin/env bash
# Run a command as root on a local-LLM host for `task llm:models*`, with
# stdin passed through (the task bodies feed a script on it).
#
#   scripts/llm-host-run.sh <host> <ssh user> <command> [arg...]
#
# On the host itself this is plain `sudo`. Hopping to yourself over ssh
# needs a signature from the operator's FIDO key, which an unattended
# agent session on that host cannot give (#1222). Elsewhere it is
# `ssh <user>@<host> sudo <command> ...`, each argument quoted so the
# remote shell sees the argv given here. The arguments come from the
# flake's operator contract (paths, ports, model names), never user input.
set -euo pipefail

host=$1
user=$2
shift 2

if [ "$(hostname)" = "$host" ]; then
  exec sudo -- "$@"
fi
# shellcheck disable=SC2029 # client-side expansion is intended
exec ssh "$user@$host" "sudo -- $(printf '%q ' "$@")"
