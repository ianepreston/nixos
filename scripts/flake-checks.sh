#!/usr/bin/env bash
# Shared flake validation driver. `task check` and the CI stages in
# .github/workflows/check.yml run the same modes, so local and CI validation
# follow one implementation. Scheduling, fork/trust guards, runner selection
# and the split between lint (no private inputs) and private-input evaluation
# stay in the workflow YAML; this script only decides WHAT to evaluate/build,
# in what order, and how to report what it did not run. Output-shape and
# derivation validation is nix's own: `eval-outputs` IS
# `nix flake check --no-build --all-systems`, not a re-implementation.
# Requires nix, bash and jq on PATH; compare-configs also needs git.
#
#   flake-checks.sh [--flake REF] MODE [options]
#
# Modes (validation modes also serve as individual CI steps):
#   lock           assert flake.lock matches flake.nix without re-locking
#   eval-configs   evaluate the drvPath of every nixos/darwin configuration
#                  toplevel and home activationPackage, one at a time;
#                  names are discovered, never listed here, and each of
#                  the three kinds must exist and be non-empty
#   compare-configs compare base/head configuration drvPaths, normalizing the
#                  self registry source; differences are informational unless
#                  --expect-same or --expect-same-all asserts equality
#   eval-outputs   `nix flake check --no-build --all-systems`: nix's own
#                  output-shape, derivation, overlay, module and app checks
#                  for every system, evaluated but not built (local only; its
#                  parallel evaluation can race on the CI runner)
#   lint           build checks.<system>.pre-commit (git-hooks.nix settings)
#   build-checks   evaluate selected checks.<system>.* one at a time, then
#                  build their drv paths in one invocation; the system must
#                  have at least one check after --exclude
#   local          the `task check` preset: lock, eval-configs, eval-outputs,
#                  lint and build-checks for THIS machine's system; checks of
#                  every other system are reported as DEFERRED, never passed
#
# Options:
#   --flake REF       flake to check (default: the checkout holding this script);
#                     every stage passes REF to nix verbatim (git metadata,
#                     ?dir= and all), so every stage checks the same flake;
#                     compare-configs also evaluates the resolved --base
#   --system S        lint/build-checks platform (default: `nix config show system`)
#   --remote-builder  allow a --system this machine cannot build natively, once
#                     `nix config show builders` declares a machine for it with
#                     at least one build slot; without this flag it is refused.
#                     That is all this verifies: nix picks the machine per
#                     build, reachability is not probed, and an output already
#                     in the store or a substituter is not rebuilt.
#   --exclude NAME    build-checks: skip this check (repeatable), e.g. pre-commit
#                     when the lint stage builds it
#   --shard I/N       build-checks: build only shard I of N (1 <= I <= N). The
#                     checks left after --exclude, in attrNames order, are dealt
#                     round-robin: the k-th (from 0) goes to shard k mod N + 1.
#                     Deterministic, every check lands in exactly one shard, and
#                     a family of adjacent heavy checks (registry-conflicts-*,
#                     download-contracts-*) is spread evenly across shards. An
#                     empty shard fails, like an empty selection.
#   --list            build-checks: print the selected check names (after
#                     --exclude and --shard) and build nothing; the platform
#                     gate is skipped, since nothing is built
#   --exclude-config NAME
#                     eval-configs: do not evaluate nixosConfigurations.NAME
#                     (repeatable); it is reported DEFERRED, never PASS. For CI,
#                     where the build matrix evaluates those hosts anyway. Every
#                     NAME must be a discovered nixosConfiguration, or it FAILs.
#   --base REV        compare-configs: required Git revision in the head's local
#                     repository (or this script's checkout for a remote head)
#   --expect-same NAME...
#                     compare-configs: require these names to be SAME across all
#                     kinds containing them (repeatable; unknown names fail)
#   --expect-same-all  compare-configs: require every configuration to be SAME
#
# Every nix call passes --no-update-lock-file: the committed lock is what is
# checked, and nothing here writes flake.lock. Every build requests all of a
# derivation's outputs (`^*`). Configurations and selected checks are evaluated
# in separate, sequential nix eval processes to bound evaluator memory by the
# heaviest single item and avoid the parallel-evaluation addToStore race. Check
# drv paths then build together without further evaluation. Separate
# invocations in separate CI jobs are a different case: several ran at once on
# hpp-1's runner pool on 2026-12-14 (build jobs alongside checks shards) with
# no addToStore error, an observation for those jobs rather than a guarantee.
# Every attribute name passes one validator (read_names): a whole-string match
# of [A-Za-z0-9_][A-Za-z0-9_+.-]*, decoded from JSON without rewriting;
# anything else fails the whole list. A result is recorded only after the exit
# status of every command producing it was checked. Nothing is written to a
# temporary file: lists are held in bash arrays filled from status-checked
# command substitutions and split without redirects (split_on), so no
# unchecked write or read can truncate a list. A failed item does not stop the
# rest of its stage, so one run reports every failure. Exit status:
#   0  every executed item passed (DEFERRED items were not executed)
#   1  at least one item failed, or a stage could not run
#   2  usage error, a nix setting could not be read, or a platform this
#      machine may not build, or an unsafe comparison worktree
set -euo pipefail

# Empty until main: --flake, or default_flake (the checkout holding this file).
FLAKE=""
BASE_FLAKE=""
COMPARE_APPLY=""
COMPARE_DRV=""
NIX_FLAGS=(--no-update-lock-file)
# Normalizes both registry JSON and NIX_PATH derived from registry.self.to.
SELF_PIN='c.extendModules { modules = [ ({ lib, ... }: { nix.registry.self.to = lib.mkForce { type = "path"; path = "/nix/store/00000000000000000000000000000000-self"; }; }) ]; }'
NAME_RE='^[A-Za-z0-9_][A-Za-z0-9_+.-]*$'
SYSTEM_RE='^[a-z0-9_]+-[a-z0-9_]+$'
# nixosConfigurations/darwinConfigurations share the toplevel path; Home
# Manager configurations expose activationPackage instead.
CONFIG_KINDS=(
  "nixosConfigurations config.system.build.toplevel"
  "darwinConfigurations config.system.build.toplevel"
  "homeConfigurations activationPackage"
)

RESULTS=()
FAILED=0
EVAL_OUTPUTS=not-run
NAMES=()
PARTS=()
BUILDERS=()
NATIVES=()
TRIMMED=""
URI_PATH=""

die_usage() {
  echo "flake-checks: $*" >&2
  echo "usage: flake-checks.sh [--flake REF] {lock|eval-configs|compare-configs|eval-outputs|lint|build-checks|local} [--system S] [--remote-builder] [--exclude NAME]... [--shard I/N] [--list] [--exclude-config NAME]... [--base REV] [--expect-same NAME...] [--expect-same-all]" >&2
  exit 2
}

refuse() {
  echo "flake-checks: $*" >&2
  exit 2
}

# default_flake — sets FLAKE to the checkout holding this script. Every step
# is status-checked and the result verified: dirname must succeed and name an
# existing directory that really holds this file (so a failing or lying
# dirname, or bash 3.2 accepting `cd ""` as a no-op, cannot point the checks at
# another directory); cd runs with CDPATH cleared (CDPATH would choose another
# directory and print it into the captured path); the parent must exist.
default_flake() {
  local src=${BASH_SOURCE[0]-} dir root
  if [ -z "$src" ]; then
    refuse "cannot locate this script to find the default flake; pass --flake"
  fi
  dir=$(dirname -- "$src") || refuse "dirname failed for $src; pass --flake"
  if [ -z "$dir" ] || [ ! -d "$dir" ]; then
    refuse "dirname of $src is not a directory (${dir:-empty}); pass --flake"
  fi
  if [ ! "$dir/${src##*/}" -ef "$src" ]; then
    refuse "dirname of $src ($dir) does not contain it; pass --flake"
  fi
  root=$(CDPATH='' cd -- "$dir/.." && pwd) || refuse "could not resolve the parent of $dir; pass --flake"
  if [ -z "$root" ] || [ ! -d "$root" ]; then
    refuse "default flake ${root:-(empty)} is not a directory; pass --flake"
  fi
  FLAKE=$root
}

in_ci() { [ "${GITHUB_ACTIONS:-}" = true ]; }
group_start() { if in_ci; then echo "::group::$1"; else echo "==> $1"; fi; }
group_end() { if in_ci; then echo "::endgroup::"; fi; }

# record STATUS LABEL [DETAIL] — validation or comparison status.
# Must run in the main shell (never inside $(...)), or the result is lost;
# DETAIL must already be computed and status-checked by the caller.
record() {
  local line
  printf -v line '%-8s %s%s' "$1" "$2" "${3:+  ($3)}"
  RESULTS+=("$line")
  case $1 in FAIL | NOT-RUN | ADDED | REMOVED | EVAL-FAIL) FAILED=1 ;; esac
}

summary() {
  local line
  echo
  echo "flake-checks summary:"
  for line in ${RESULTS[@]+"${RESULTS[@]}"}; do echo "  $line"; done
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      echo '```'
      for line in ${RESULTS[@]+"${RESULTS[@]}"}; do echo "$line"; done
      echo '```'
    } >>"$GITHUB_STEP_SUMMARY"
  fi
}

finish() {
  summary
  if [ "$FAILED" -ne 0 ]; then
    echo "flake-checks: FAILED" >&2
    exit 1
  fi
  exit 0
}

# split_on SEP TEXT — sets PARTS to TEXT split on the characters in SEP, with
# no redirect or subprocess (word splitting with globbing off, so `*` and `?`
# stay literal). Empty fields from whitespace separators are dropped.
split_on() {
  local saved_ifs=$IFS
  set -f
  IFS=$1
  # shellcheck disable=SC2206 # deliberate split on IFS; globbing is off
  PARTS=($2)
  IFS=$saved_ifs
  set +f
}

trim() {
  TRIMMED=${1#"${1%%[![:space:]]*}"}
  TRIMMED=${TRIMMED%"${TRIMMED##*[![:space:]]}"}
}

# read_names INSTALLABLE LABEL — the ONE choke point for attribute names. Sets
# NAMES to `builtins.attrNames` of INSTALLABLE: every name is decoded from its
# JSON form and accepted only if it contained no escape (so no newline, quote
# or control character) and matches NAME_RE as a whole string; nothing is
# rewritten. nix and jq run in status-checked command substitutions and the
# list never touches disk. On ANY failure — nix, jq, or a single unsupported
# name — a FAIL is recorded under LABEL, NAMES is empty and it returns 1, so a
# caller never sees a partial list. Callers must treat 1 as failure.
read_names() {
  local installable=$1 label=$2 json decoded line name bad=0
  local -a accepted=() lines=()
  NAMES=()
  if ! json=$(nix eval --json "$installable" --apply builtins.attrNames "${NIX_FLAGS[@]}"); then
    record FAIL "$label" "could not enumerate"
    return 1
  fi
  if ! decoded=$(jq -c 'if type == "array" then .[] else error("not a list of names") end' <<<"$json"); then
    record FAIL "$label" "could not decode attribute names"
    return 1
  fi
  split_on $'\n' "$decoded"
  lines=(${PARTS[@]+"${PARTS[@]}"})
  for line in ${lines[@]+"${lines[@]}"}; do
    name=""
    case $line in
      *\\*) ;;
      \"*\")
        name=${line#\"}
        name=${name%\"}
        ;;
    esac
    if [ -n "$name" ] && [[ $name =~ $NAME_RE ]]; then
      accepted+=("$name")
    else
      record FAIL "$label" "unsupported attribute name $line"
      bad=1
    fi
  done
  if [ "$bad" -ne 0 ]; then
    return 1
  fi
  NAMES=(${accepted[@]+"${accepted[@]}"})
  return 0
}

# ---- platform handling -----------------------------------------------------

# native_systems — sets NATIVES to `system` plus `extra-platforms`; exits 2
# if either setting cannot be read.
native_systems() {
  local sys extra
  sys=$(nix config show system) || refuse "could not read \`nix config show system\`"
  extra=$(nix config show extra-platforms) || refuse "could not read \`nix config show extra-platforms\`"
  split_on $' \t\n' "$sys $extra"
  NATIVES=(${PARTS[@]+"${PARTS[@]}"})
}

# path_missing PATH — status 0 only if opening PATH would fail with ENOENT,
# the one include error Nix skips (src/libstore/machines.cc). `[ -e ]` alone is
# false for ENOENT, ENOTDIR (a component is a regular file), EACCES (a parent
# is not searchable), ELOOP and a dangling symlink alike, so: PATH must not
# exist and must not be a symlink, and its parent must be a searchable
# directory or itself genuinely missing. Anything else is "present", and the
# caller's checked read then fails and refuses. A dangling symlink is refused,
# not skipped (stricter than Nix, which reports ENOENT for it). Tests only:
# no subprocess or redirect.
path_missing() {
  local p=$1 parent
  # A trailing slash needs no special case: "dir/" recurses to "dir".
  if [ -e "$p" ] || [ -L "$p" ]; then
    return 1
  fi
  case $p in
    */*) parent=${p%/*} ;;
    *) parent=. ;;
  esac
  [ -n "$parent" ] || parent=/
  if [ -d "$parent" ]; then
    [ -x "$parent" ]
    return
  fi
  if [ "$parent" = "$p" ]; then
    return 1
  fi
  path_missing "$parent"
}

# builder_entries SPEC — appends each machine entry to BUILDERS, following
# Nix's expandBuilderLines (src/libstore/machines.cc): split SPEC on newlines,
# drop everything from '#' to the end of each line, THEN split on ';', trim,
# skip blanks, and expand `@FILE` recursively. Only a genuinely missing FILE
# (ENOENT, see path_missing) is skipped, as nix does; any other error (a path
# under a regular file, an unsearchable parent, unreadable, a directory, a
# symlink loop or a failed read) is fatal in nix, so it returns 1 here. The
# file is read into a variable with cat's own status checked before use.
builder_entries() {
  local spec=$1 depth=${2:-0} line entry path content
  local -a lines entries
  [ "$depth" -le 8 ] || return 1
  split_on $'\n' "$spec"
  lines=(${PARTS[@]+"${PARTS[@]}"})
  for line in ${lines[@]+"${lines[@]}"}; do
    split_on ';' "${line%%#*}"
    entries=(${PARTS[@]+"${PARTS[@]}"})
    for entry in ${entries[@]+"${entries[@]}"}; do
      trim "$entry"
      entry=$TRIMMED
      [ -n "$entry" ] || continue
      case $entry in
        @*)
          trim "${entry#@}"
          path=$TRIMMED
          if path_missing "$path"; then
            continue
          fi
          if ! content=$(cat -- "$path"); then
            echo "flake-checks: builders file $path could not be read" >&2
            return 1
          fi
          builder_entries "$content" $((depth + 1)) || return 1
          ;;
        *) BUILDERS+=("$entry") ;;
      esac
    done
  done
  return 0
}

in_list() {
  local word=$1 item
  shift
  for item in "$@"; do
    if [ "$item" = "$word" ]; then return 0; fi
  done
  return 1
}

# require_buildable SYSTEM REMOTE — exit 2 unless SYSTEM may be built here.
require_buildable() {
  local system=$1 remote=$2 spec entry uri systems maxjobs usable="" unusable=""
  local -a fields
  native_systems
  if in_list "$system" ${NATIVES[@]+"${NATIVES[@]}"}; then
    return 0
  fi
  if [ "$remote" != true ]; then
    refuse "$system is not native here (native: ${NATIVES[*]-none}). Pass --remote-builder to allow delegation to a configured builder, or leave it to CI."
  fi
  spec=$(nix config show builders) || refuse "--remote-builder given, but \`nix config show builders\` failed; refusing $system"
  BUILDERS=()
  builder_entries "$spec" || refuse "--remote-builder given, but the builders setting could not be expanded; refusing $system"
  for entry in ${BUILDERS[@]+"${BUILDERS[@]}"}; do
    split_on $' \t' "$entry"
    fields=(${PARTS[@]+"${PARTS[@]}"})
    uri=${fields[0]-}
    [ -n "$uri" ] || continue
    # Field 2 unset or "-" means the local system, never a non-native one.
    systems=${fields[1]:--}
    maxjobs=${fields[3]:--}
    split_on ',' "$systems"
    in_list "$system" ${PARTS[@]+"${PARTS[@]}"} || continue
    case $maxjobs in
      -) maxjobs=1 ;;
      *[!0-9]*) maxjobs=0 ;;
    esac
    if [ "$maxjobs" -gt 0 ]; then
      usable="$usable $uri ($maxjobs jobs)"
    else
      unusable="$unusable $uri"
    fi
  done
  if [ -z "$usable" ]; then
    refuse "--remote-builder given, but no configured builder declares $system with a build slot${unusable:+ (zero-slot or malformed entries ignored:$unusable)}"
  fi
  echo "flake-checks: $system is not native here; \`nix config show builders\` declares it on:$usable."
  echo "flake-checks: nix picks the machine per build and reachability is not probed here; an output already in the store or a substituter is not rebuilt, so a pass shows the output exists, not that a builder ran it."
}

# ---- stages ----------------------------------------------------------------

stage_lock() {
  group_start "lock: flake.lock matches flake.nix"
  if nix flake metadata "$FLAKE" "${NIX_FLAGS[@]}" >/dev/null; then
    record PASS lock
  else
    record FAIL lock "flake.lock does not match flake.nix, or the flake could not be read; nothing was rewritten"
  fi
  group_end
}

# stage_eval_configs [EXCLUDED_NIXOS_NAMES...]
stage_eval_configs() {
  local kind_spec kind path name drv
  local -a names
  for kind_spec in "${CONFIG_KINDS[@]}"; do
    kind=${kind_spec%% *}
    path=${kind_spec#* }
    if ! read_names "$FLAKE#$kind" "eval $kind"; then
      record NOT-RUN "eval $kind" "configuration names could not be enumerated and validated"
      continue
    fi
    if [ "${#NAMES[@]}" -eq 0 ]; then
      record FAIL "eval $kind" "no configurations; every configuration kind must be non-empty"
      continue
    fi
    names=("${NAMES[@]}")
    if [ "$kind" = nixosConfigurations ]; then
      for name in "$@"; do
        in_list "$name" "${names[@]}" ||
          record FAIL "eval $kind.$name" "--exclude-config names no such configuration"
      done
    fi
    for name in "${names[@]}"; do
      if [ "$kind" = nixosConfigurations ] && in_list "$name" "$@"; then
        record DEFERRED "eval $kind.$name" "--exclude-config: not evaluated here"
        continue
      fi
      group_start "eval $kind.$name"
      if drv=$(nix eval --raw "$FLAKE#$kind.\"$name\".$path.drvPath" "${NIX_FLAGS[@]}") &&
        [ -n "$drv" ] && printf '%s\n' "$drv"; then
        record PASS "eval $kind.$name"
      else
        record FAIL "eval $kind.$name"
      fi
      group_end
    done
  done
}

# URI paths must be decoded before inspecting Git state, or an encoded path
# could bypass the merge/rebase guard. Plain filesystem references stay literal.
decode_uri_path() {
  local rest=$1 hex char
  URI_PATH=""
  while [[ $rest == *%* ]]; do
    URI_PATH="$URI_PATH${rest%%\%*}"
    rest=${rest#*%}
    hex=${rest:0:2}
    [[ $hex =~ ^[0-9A-Fa-f]{2}$ ]] && [ "$hex" != 00 ] || refuse "invalid escape in local flake URI"
    printf -v char '%b' "\\x$hex"
    URI_PATH="$URI_PATH$char"
    rest=${rest:2}
  done
  URI_PATH="$URI_PATH$rest"
}

# Resolve REV once, so a moving branch cannot change the base between hosts.
# Only local head refs have a worktree to guard; remote heads use this script's
# repository for the base. Nix still receives the head reference verbatim.
comparison_base() {
  local rev=$1 head_dir=${FLAKE%%\?*} repo saved prefix query field state state_path sha encoded
  case $head_dir in
    path:*)
      decode_uri_path "${head_dir#path:}"
      head_dir=$URI_PATH
      ;;
    git+file://*)
      decode_uri_path "${head_dir#git+file://}"
      head_dir=$URI_PATH
      ;;
    *:*) head_dir="" ;;
  esac
  if [ -n "$head_dir" ] && [ -d "$head_dir" ]; then
    repo=$head_dir
    for state in MERGE_HEAD rebase-merge rebase-apply; do
      state_path=$(git -C "$repo" rev-parse --path-format=absolute --git-path "$state") || refuse "cannot inspect head worktree $repo"
      if [ -e "$state_path" ] || [ -L "$state_path" ]; then
        refuse "head worktree has an in-progress merge or rebase ($state); finish it before comparing"
      fi
    done
    prefix=$(git -C "$repo" rev-parse --show-prefix) || refuse "cannot locate head flake in its repository"
    prefix=$(jq -nr --arg path "$prefix" '$path | split("/") | map(@uri) | join("/")') || refuse "cannot encode base flake directory"
  else
    saved=$FLAKE
    default_flake
    repo=$FLAKE
    FLAKE=$saved
    prefix=""
  fi
  repo=$(git -C "$repo" rev-parse --show-toplevel) || refuse "cannot locate Git repository for --base"
  sha=$(git -C "$repo" rev-parse --verify --end-of-options "$rev^{commit}") || refuse "--base does not resolve to a commit: $rev"
  encoded=$(jq -nr --arg path "$repo" '$path | split("/") | map(@uri) | join("/")') || refuse "cannot encode base repository path"
  # Keep a subflake's directory on the base as well as the verbatim head.
  query=""
  case $FLAKE in *\?*) query=${FLAKE#*\?} ;; esac
  split_on '&' "$query"
  for field in ${PARTS[@]+"${PARTS[@]}"}; do
    case $field in dir=*) prefix="$prefix${field#dir=}" ;; esac
  done
  BASE_FLAKE="git+file://$encoded?rev=$sha"
  if [ -n "$prefix" ]; then
    prefix=${prefix%/}
    BASE_FLAKE="$BASE_FLAKE&dir=$prefix"
  fi
}

# Darwin's unmanaged-Nix defaults throw if registry is accessed, so test enable
# first. Do not add self to a registry that does not already embed it.
comparison_apply() {
  local kind=$1 path=$2 condition='c.config.nix.registry ? self'
  if [ "$kind" = darwinConfigurations ]; then
    condition="c.config.nix.enable && $condition"
  fi
  COMPARE_APPLY="c: let pinned = $condition; rendered = if pinned then $SELF_PIN else c; in (if pinned then \"pinned \" else \"unpinned \") + rendered.$path.drvPath"
}

# The pin marker and drvPath come from the same evaluation, so reporting does
# not need another read of a potentially changing head tree.
comparison_drv() {
  local installable=$1 label=$2 side=$3 output pin
  COMPARE_DRV=ERROR
  if ! output=$(nix eval --raw "$installable" --apply "$COMPARE_APPLY" "${NIX_FLAGS[@]}"); then
    return 1
  fi
  case $output in
    "pinned "*)
      pin=pinned
      output=${output#pinned }
      ;;
    "unpinned "*)
      pin=unpinned
      output=${output#unpinned }
      ;;
    *) return 1 ;;
  esac
  [ -n "$output" ] || return 1
  COMPARE_DRV=$output
  if [ "$pin" = unpinned ]; then
    record INFO "compare $label" "compared unpinned at $side"
  fi
  return 0
}

stage_compare_configs() {
  local base=$1 expect_all=$2 kind_spec kind path name base_ok head_ok b h status
  local same=0 diff=0 added=0 removed=0 errors=0 total=0
  local -a base_names head_names names seen=()
  shift 2
  comparison_base "$base"
  echo "flake-checks: compare base=$BASE_FLAKE head=$FLAKE"
  echo "flake-checks: do not change the head tree during this run; each configuration reads it separately."
  echo "flake-checks: self is pinned only when registered (Darwin also requires nix.enable); otherwise compared unpinned."
  for kind_spec in "${CONFIG_KINDS[@]}"; do
    kind=${kind_spec%% *}
    path=${kind_spec#* }
    base_ok=true head_ok=true
    base_names=() head_names=() names=()
    if read_names "$BASE_FLAKE#$kind" "compare base $kind"; then
      base_names=(${NAMES[@]+"${NAMES[@]}"})
    else
      base_ok=false
    fi
    if read_names "$FLAKE#$kind" "compare head $kind"; then
      head_names=(${NAMES[@]+"${NAMES[@]}"})
    else
      head_ok=false
    fi
    for name in ${base_names[@]+"${base_names[@]}"} ${head_names[@]+"${head_names[@]}"}; do
      in_list "$name" ${names[@]+"${names[@]}"} || names+=("$name")
    done
    if [ ${#names[@]} -eq 0 ] && { [ "$base_ok" = false ] || [ "$head_ok" = false ]; }; then
      record EVAL-FAIL "$kind * ERROR ERROR"
      errors=$((errors + 1))
    fi
    comparison_apply "$kind" "$path"
    for name in ${names[@]+"${names[@]}"}; do
      seen+=("$name")
      total=$((total + 1))
      b=- h=-
      if [ "$base_ok" = false ]; then
        b=ERROR
      elif in_list "$name" ${base_names[@]+"${base_names[@]}"}; then
        if comparison_drv "$BASE_FLAKE#$kind.\"$name\"" "$kind.$name" base; then
          b=$COMPARE_DRV
        else
          b=ERROR
        fi
      fi
      if [ "$head_ok" = false ]; then
        h=ERROR
      elif in_list "$name" ${head_names[@]+"${head_names[@]}"}; then
        if comparison_drv "$FLAKE#$kind.\"$name\"" "$kind.$name" head; then
          h=$COMPARE_DRV
        else
          h=ERROR
        fi
      fi
      if [ "$b" = ERROR ] || [ "$h" = ERROR ]; then
        status=EVAL-FAIL errors=$((errors + 1))
      elif [ "$b" = - ]; then
        status=ADDED added=$((added + 1))
      elif [ "$h" = - ]; then
        status=REMOVED removed=$((removed + 1))
      elif [ "$b" = "$h" ]; then
        status=SAME same=$((same + 1))
      else
        status=DIFF diff=$((diff + 1))
      fi
      record "$status" "$kind $name $b $h"
      if [ "$status" != SAME ] && { [ "$expect_all" = true ] || in_list "$name" "$@"; }; then
        record FAIL "compare $kind.$name" "expected SAME, got $status"
      fi
    done
  done
  for name in "$@"; do
    in_list "$name" ${seen[@]+"${seen[@]}"} || record FAIL "compare $name" "--expect-same names no such configuration"
  done
  [ "$total" -gt 0 ] || record FAIL "compare configs" "no configurations"
  record INFO "compare configs: SAME=$same DIFF=$diff ADDED=$added REMOVED=$removed EVAL-FAIL=$errors"
}

stage_eval_outputs() {
  group_start "eval outputs: nix flake check --no-build --all-systems"
  if nix flake check --no-build --all-systems "$FLAKE" "${NIX_FLAGS[@]}"; then
    EVAL_OUTPUTS=pass
    record PASS "eval outputs" "nix flake check --no-build --all-systems"
  else
    EVAL_OUTPUTS=fail
    record FAIL "eval outputs" "nix flake check --no-build --all-systems"
  fi
  group_end
}

stage_lint() {
  local system=$1
  group_start "lint: checks.$system.pre-commit"
  if nix build --no-link --print-build-logs "$FLAKE#checks.$system.pre-commit^*" "${NIX_FLAGS[@]}"; then
    record PASS "lint checks.$system.pre-commit"
  else
    record FAIL "lint checks.$system.pre-commit"
  fi
  group_end
}

# stage_build_checks SYSTEM SHARD LIST [EXCLUDED...] — SHARD is I/N (1/1 for
# all), LIST is true to print the selection instead of building it.
stage_build_checks() {
  local system=$1 shard=$2 list=$3 name drv index count total=0 failed=0
  local -a names selected=() evaluated=() installables=()
  shift 3
  index=${shard%/*}
  count=${shard#*/}
  if ! read_names "$FLAKE#checks.$system" "build checks.$system"; then
    record NOT-RUN "build checks.$system" "check names could not be enumerated and validated"
    return
  fi
  if [ "${#NAMES[@]}" -eq 0 ]; then
    record FAIL "build checks.$system" "no checks; a selected system must have at least one"
    return
  fi
  names=("${NAMES[@]}")
  for name in "${names[@]}"; do
    if in_list "$name" "$@"; then
      continue
    fi
    if [ $((total % count + 1)) -eq "$index" ]; then
      selected+=("$name")
    fi
    total=$((total + 1))
  done
  if [ "$count" -ne 1 ]; then
    echo "flake-checks: shard $shard of checks.$system: ${#selected[@]} of $total checks"
  fi
  if [ "${#selected[@]}" -eq 0 ]; then
    if [ "$count" -ne 1 ]; then
      record FAIL "build checks.$system" "nothing left to build after exclusions in shard $shard"
    else
      record FAIL "build checks.$system" "nothing left to build after exclusions"
    fi
    return
  fi
  if [ "$list" = true ]; then
    printf '%s\n' "${selected[@]}"
    record PASS "list checks.$system" "${#selected[@]} selected, nothing built"
    return
  fi
  for name in "${selected[@]}"; do
    group_start "eval checks.$system.$name"
    if drv=$(nix eval --raw "$FLAKE#checks.$system.\"$name\".drvPath" "${NIX_FLAGS[@]}") &&
      [ -n "$drv" ] && printf '%s\n' "$drv"; then
      evaluated+=("$name")
      installables+=("$drv^*")
    else
      record FAIL "build checks.$system.$name" "evaluation failed"
    fi
    group_end
  done
  [ "${#evaluated[@]}" -gt 0 ] || return 0
  group_start "build checks.$system (shard $shard)"
  if nix build --keep-going --no-link --print-build-logs "${installables[@]}" "${NIX_FLAGS[@]}"; then
    group_end
    for name in "${evaluated[@]}"; do
      record PASS "build checks.$system.$name"
    done
    return
  fi
  group_end
  # A failed combined build emits no usable per-check results. Retry the
  # instantiated drv paths to attribute build failures without re-evaluation.
  echo "flake-checks: combined build failed; retrying checks individually to identify failures" >&2
  for index in "${!evaluated[@]}"; do
    name=${evaluated[$index]}
    group_start "build checks.$system.$name"
    if nix build --keep-going --no-link --print-build-logs "${installables[$index]}" "${NIX_FLAGS[@]}"; then
      record PASS "build checks.$system.$name"
    else
      record FAIL "build checks.$system.$name"
      failed=1
    fi
    group_end
  done
  if [ "$failed" -eq 0 ]; then
    record FAIL "build checks.$system" "combined build failed but individual retries passed"
  fi
}

# The `task check` preset: everything this machine can execute, and an
# explicit DEFERRED (or NOT-RUN, when evaluation failed) line per system it
# cannot build. Names of deferred checks go through read_names like any other.
stage_local() {
  local native=$1 system footer=""
  local -a systems=()
  stage_lock
  if [ "$FAILED" -ne 0 ]; then
    record NOT-RUN "eval, lint and check builds" "lock check failed"
    return
  fi
  stage_eval_configs
  stage_eval_outputs
  stage_lint "$native"
  stage_build_checks "$native" 1/1 false pre-commit
  if read_names "$FLAKE#checks" "enumerate checks systems"; then
    systems=(${NAMES[@]+"${NAMES[@]}"})
  else
    record NOT-RUN "build checks of non-native systems" "check systems could not be enumerated and validated"
  fi
  for system in ${systems[@]+"${systems[@]}"}; do
    [ "$system" != "$native" ] || continue
    if [[ ! $system =~ $SYSTEM_RE ]]; then
      record FAIL "enumerate checks systems" "invalid system name $system"
      continue
    fi
    if [ "$EVAL_OUTPUTS" != pass ]; then
      record NOT-RUN "build checks.$system" "nix flake check --no-build failed, see above"
      footer="$footer
flake-checks: $system checks FAILED evaluation; nothing for $system was built."
      continue
    fi
    if ! read_names "$FLAKE#checks.$system" "build checks.$system"; then
      record NOT-RUN "build checks.$system" "check names could not be enumerated and validated"
      continue
    fi
    record DEFERRED "build checks.$system" \
      "${#NAMES[@]} checks evaluated by nix flake check --no-build, not built on $native: ${NAMES[*]-}"
    case $system in
      x86_64-linux) footer="$footer
flake-checks: x86_64-linux checks were evaluated but NOT built here; build them with \`task check:linux\` (remote builder) or rely on the CI checks/lint jobs." ;;
      *) footer="$footer
flake-checks: $system checks were evaluated but NOT built; they remain deferred (no local task or CI job builds them)." ;;
    esac
  done
  if [ -n "$footer" ]; then
    echo "$footer"
  fi
}

# ---- argument parsing ------------------------------------------------------

main() {
  local mode="" system="" remote=false shard="" list=false excludes=() config_excludes=()
  local base="" expect_all=false expected=()
  while [ $# -gt 0 ]; do
    case $1 in
      --flake)
        [ $# -ge 2 ] && [ -n "$2" ] || die_usage "--flake needs a non-empty value"
        FLAKE=$2
        shift 2
        ;;
      --system)
        [ $# -ge 2 ] || die_usage "--system needs a value"
        system=$2
        shift 2
        ;;
      --remote-builder)
        remote=true
        shift
        ;;
      --exclude)
        [ $# -ge 2 ] || die_usage "--exclude needs a value"
        excludes+=("$2")
        shift 2
        ;;
      --shard)
        [ $# -ge 2 ] || die_usage "--shard needs a value"
        [ -z "$shard" ] || die_usage "--shard given twice"
        [[ $2 =~ ^[1-9][0-9]{0,3}/[1-9][0-9]{0,3}$ ]] || die_usage "--shard needs I/N with 1 <= I <= N (got $2)"
        [ "${2%/*}" -le "${2#*/}" ] || die_usage "--shard needs I/N with 1 <= I <= N (got $2)"
        shard=$2
        shift 2
        ;;
      --list)
        list=true
        shift
        ;;
      --exclude-config)
        [ $# -ge 2 ] || die_usage "--exclude-config needs a value"
        [[ $2 =~ $NAME_RE ]] || die_usage "invalid configuration name: $2"
        config_excludes+=("$2")
        shift 2
        ;;
      --base)
        [ $# -ge 2 ] && [ -n "$2" ] || die_usage "--base needs a non-empty revision"
        [ -z "$base" ] || die_usage "--base given twice"
        base=$2
        shift 2
        ;;
      --expect-same)
        shift
        [ $# -gt 0 ] && [[ $1 =~ $NAME_RE ]] || die_usage "--expect-same needs configuration names"
        while [ $# -gt 0 ]; do
          case $1 in --*) break ;; esac
          [[ $1 =~ $NAME_RE ]] || die_usage "invalid configuration name: $1"
          expected+=("$1")
          shift
        done
        ;;
      --expect-same-all)
        expect_all=true
        shift
        ;;
      -h | --help)
        sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
        exit 0
        ;;
      lock | eval-configs | compare-configs | eval-outputs | lint | build-checks | local)
        [ -z "$mode" ] || die_usage "one mode per invocation (got $mode and $1)"
        mode=$1
        shift
        ;;
      *) die_usage "unknown argument: $1" ;;
    esac
  done
  [ -n "$mode" ] || die_usage "no mode given"
  [ -n "$FLAKE" ] || default_flake
  case $mode in
    lint | build-checks) ;;
    *)
      [ -z "$system" ] && [ "$remote" = false ] || die_usage "--system/--remote-builder apply to lint and build-checks only"
      ;;
  esac
  [ "$mode" = build-checks ] || [ ${#excludes[@]} -eq 0 ] || die_usage "--exclude applies to build-checks only"
  [ "$mode" = build-checks ] || { [ -z "$shard" ] && [ "$list" = false ]; } || die_usage "--shard/--list apply to build-checks only"
  [ "$mode" = eval-configs ] || [ ${#config_excludes[@]} -eq 0 ] || die_usage "--exclude-config applies to eval-configs only"
  if [ "$mode" = compare-configs ]; then
    [ -n "$base" ] || die_usage "compare-configs requires --base REV"
  else
    [ -z "$base" ] && [ "$expect_all" = false ] && [ ${#expected[@]} -eq 0 ] || die_usage "--base/--expect-same/--expect-same-all apply to compare-configs only"
  fi
  command -v jq >/dev/null || refuse "jq is required on PATH"

  if [ "$mode" = lint ] || [ "$mode" = build-checks ] || [ "$mode" = local ]; then
    if [ -z "$system" ]; then
      system=$(nix config show system) || refuse "could not read \`nix config show system\`"
    fi
    [[ $system =~ $SYSTEM_RE ]] || die_usage "invalid system name: $system"
    # --list builds nothing, so it needs no builder for the system.
    [ "$list" = true ] || require_buildable "$system" "$remote"
  fi

  case $mode in
    lock) stage_lock ;;
    eval-configs) stage_eval_configs ${config_excludes[@]+"${config_excludes[@]}"} ;;
    compare-configs) stage_compare_configs "$base" "$expect_all" ${expected[@]+"${expected[@]}"} ;;
    eval-outputs) stage_eval_outputs ;;
    lint) stage_lint "$system" ;;
    build-checks) stage_build_checks "$system" "${shard:-1/1}" "$list" ${excludes[@]+"${excludes[@]}"} ;;
    local) stage_local "$system" ;;
  esac
  finish
}

main "$@"
