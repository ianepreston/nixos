#!/usr/bin/env bash
# Print one attribute of HOST's published local-LLM contract, from
# whichever engine the host enables (#1232).
#
#   scripts/llm-host-attr.sh <host> engine
#   scripts/llm-host-attr.sh <host> <attr path> [--json]
#
# `myLlamaCpp` (amos1) and `myBasalt` (terra) publish the same `operator`
# and `evalTargets` shapes, so `task llm:*` asks for an attribute here
# instead of naming the engine's option. `engine` prints `llama-cpp` or
# `basalt`. Without --json a value prints raw, numbers as decimal strings.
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

select='if c.myBasalt.enable or false then { name = "basalt"; value = c.myBasalt; } else { name = "llama-cpp"; value = c.myLlamaCpp; }'
if [ "$attr" = engine ]; then
  expr="c: (${select}).name"
elif [ "$mode" = --json ]; then
  expr="c: (${select}).value.${attr}"
else
  expr="c: let v = (${select}).value.${attr}; in if builtins.isInt v then toString v else v"
fi

if [ "$mode" = --json ]; then
  nix eval --json ".#nixosConfigurations.${host}.config" --apply "$expr"
else
  nix eval --raw ".#nixosConfigurations.${host}.config" --apply "$expr"
fi
