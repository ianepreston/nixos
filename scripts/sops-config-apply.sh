#!/usr/bin/env bash
# Regenerate SECRETS_DIR/.sops.yaml from this checkout's evaluated config
# (the `sops-config` flake app, scripts/sops-config.py), then
# `sops updatekeys` every existing file whose envelope no longer matches
# its rule. Extra arguments go to the generator (--set-host, --grant-vm,
# --vm-key).
#
# Usage: scripts/sops-config-apply.sh SECRETS_DIR [sops-config args...]
#
# Shared by secrets:sops-config, bootstrap:secrets, vm:sops-authorize and
# vm:sops-revoke, so every path that changes recipients goes through the
# one generator (#508). updatekeys decrypts, so it needs the operator
# identity (a plugged-in YubiKey; docs/agents/secrets.md).
set -euo pipefail

secrets_dir=$(realpath "$1")
shift
repo=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)

# The consumer set depends only on this checkout's config, but evaluating
# it reads hostSpec sopsFile paths under the nix-secrets input, so point
# that input at the checkout being edited rather than fetching the lock.
# On its own line so a failed generator stops here.
stale=$(nix run --override-input nix-secrets "path:$secrets_dir" \
  "$repo#sops-config" -- --secrets-dir "$secrets_dir" --write "$@")

files=()
while IFS= read -r f; do
  if [ -n "$f" ]; then files+=("$f"); fi
done <<<"$stale"

if [ ${#files[@]} -eq 0 ]; then
  echo "[~] every sops file is already wrapped for its rule" >&2
  exit 0
fi
echo "[+] sops updatekeys ${files[*]}" >&2
cd "$secrets_dir"
sops updatekeys --yes "${files[@]}"
