#!/usr/bin/env bash
# Re-lock every flake input whose declared `url` differs between a base
# revision and the working tree.
#
# Renovate's Nix manager is off (the private git+ssh nix-secrets input is out
# of reach of hosted Renovate), so flake inputs it tracks go through narrow
# custom.regex managers that rewrite the URL in flake.nix and nothing else.
# Nix evaluates flake.lock, not the URL, and CI refuses a lock that disagrees
# with flake.nix, so the renovate-hashes workflow runs this on the Renovate
# branch to bring the lock along. Only the changed inputs move; the weekly
# whole-lock updater stays the path for everything else.
#
# Usage: lock-changed-flake-inputs.sh <base-rev>
set -euo pipefail

base=${1:?usage: $0 <base-rev>}
root=$(git rev-parse --show-toplevel)
cd "$root"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git show "${base}:flake.nix" >"$tmp/base.nix"

# flake.nix's `inputs` is plain data, so importing the file and reading it
# never touches `outputs`. Inputs without a url (pure follows) map to null.
input_urls() {
  nix eval --impure --json --expr \
    "builtins.mapAttrs (_: i: i.url or null) (import $1).inputs"
}

mapfile -t changed < <(
  jq -rn --argjson old "$(input_urls "$tmp/base.nix")" \
    --argjson new "$(input_urls "$root/flake.nix")" \
    '$new | to_entries[] | select(.value != null and .value != $old[.key]) | .key'
)

if [[ ${#changed[@]} -eq 0 ]]; then
  echo "branch changed no flake input URL"
  exit 0
fi

printf 'locking changed input: %s\n' "${changed[@]}"
nix flake update "${changed[@]}"
