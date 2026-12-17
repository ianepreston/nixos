#!/usr/bin/env bash
# Evaluates every malformed fixture case and requires it to fail with the
# expected error lines. Usage: check-malformed.sh FIXTURES LIB OPTIONS EXPECTED
# where EXPECTED holds `<case><TAB><line>` entries, one or more per case, each
# line a substring the case's error must contain. Runs inside a build with a
# dummy store: the evaluation builds nothing.
set -euo pipefail

fixtures=$1 lib=$2 options=$3 expected=$4
export NIX_STATE_DIR=$TMPDIR/nix-state NIX_LOG_DIR=$TMPDIR/nix-log HOME=$TMPDIR
errors=$TMPDIR/errors
mkdir -p "$errors"

failed=0
while IFS=$'\t' read -r case line; do
  err=$errors/$case
  if [[ ! -e $err ]]; then
    if nix-instantiate --store dummy:// --eval --strict "$fixtures" \
      --arg lib "import $lib" --arg options "$options" --argstr case "$case" \
      >/dev/null 2>"$err"; then
      echo "$case: evaluated; it must fail" >&2
      failed=1
      continue
    fi
    echo "$case: fails"
  fi
  if ! grep -qF -- "$line" "$err"; then
    echo "$case: error lacks: $line" >&2
    cat "$err" >&2
    failed=1
  fi
done <"$expected"
exit "$failed"
