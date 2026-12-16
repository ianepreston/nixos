#!/usr/bin/env bash
# Print one attribute of HOST's `myInference.published` contract, the one
# both inference adapters fill, so `task llm:*` never names an engine's own
# options.
#
#   scripts/llm-host-attr.sh <host> <attr path> [--json]
#
# `engine` prints `llama-cpp` or `basalt`. Without --json a value prints
# raw: numbers as decimal strings, null as an empty string.
set -euo pipefail

host=$1
attr=$2
mode=${3:-raw}

case $host in *[!A-Za-z0-9_-]*)
  echo "invalid host name: $host" >&2
  exit 2
  ;;
esac
case $attr in *[!A-Za-z0-9_.]*)
  echo "invalid attribute path: $attr" >&2
  exit 2
  ;;
esac

published="let p = c.myInference.published or null; in if p == null then throw \"${host} publishes no myInference.published\" else p"
if [ "$mode" = --json ]; then
  expr="c: (${published}).${attr}"
else
  expr="c: let v = (${published}).${attr}; in if builtins.isInt v then toString v else if v == null then \"\" else v"
fi

if [ "$mode" = --json ]; then
  nix eval --json ".#nixosConfigurations.${host}.config" --apply "$expr"
else
  nix eval --raw ".#nixosConfigurations.${host}.config" --apply "$expr"
fi
