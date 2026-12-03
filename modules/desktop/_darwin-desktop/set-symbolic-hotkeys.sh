#!/bin/sh
# Merge symbolic hotkeys into com.apple.symbolichotkeys one ID at a time.
#
# `defaults write <domain> AppleSymbolicHotKeys -dict ...` replaces the whole
# dictionary and wipes every hotkey the user set themselves (#1144).
# `-dict-add <id> <plist>` replaces only that ID's entry and creates the
# dictionary if it is missing, so the write is idempotent and leaves every
# other ID alone.
#
# Usage: set-symbolic-hotkeys.sh ID PLIST [ID PLIST ...]
#   ID    the AppleSymbolicHotKeys key (e.g. 118)
#   PLIST XML plist value for that ID ({enabled, value = {type, parameters}})
#
# Run as the primary user inside their GUI session so the write goes through
# their cfprefsd, not root's.
set -eu

domain=com.apple.symbolichotkeys
key=AppleSymbolicHotKeys

if [ $(($# % 2)) -ne 0 ] || [ $# -eq 0 ]; then
  echo "usage: $0 ID PLIST [ID PLIST ...]" >&2
  exit 2
fi

while [ $# -gt 0 ]; do
  id=$1
  plist=$2
  shift 2
  /usr/bin/defaults write "$domain" "$key" -dict-add "$id" "$plist"
  # Fail visibly if the entry did not land.
  /usr/bin/defaults read "$domain" "$key" | grep -q "^    $id = " ||
    {
      echo "symbolic hotkey $id missing after write" >&2
      exit 1
    }
done
