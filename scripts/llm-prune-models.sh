#!/usr/bin/env bash
# Prune GGUFs from llama-server's model cache that this host is no longer
# configured to serve. Runs *on* the llama-cpp host as root; driven by
# `task llm:models:prune` (see taskfiles/llm.yaml), which pipes it to
# `sudo bash -s --`.
#
# Usage: llm-prune-models.sh <cache-dir> <port> <env-file> <apply> <name>...
#
# where each <name> is a configured model, in llama-server's own
# `<owner>/<repo>:<TAG>` form (i.e. an attribute name from
# `myLlamaCpp.models`).
#
# ## What decides "in use"
#
# The Nix config, cross-checked against the running router.
#
# That is a change from the pre-#519 script, which asked `/props` for the
# single `model_path` and kept only that. In router mode the server holds
# at most one model resident out of several configured, so "what is loaded
# right now" is no longer the keep-set — running the old logic against a
# two-model host would have deleted whichever model happened to be idle,
# several GB, silently.
#
# The server is still consulted, for two things that config alone can't
# tell us:
#
#   1. It has to answer at all, and every configured name has to name an
#      entry in its `/v1/models`. That proves the router is running *this*
#      config rather than an older generation — deleting weights on the
#      strength of a config the running service hasn't picked up yet is
#      exactly the failure this guards. A name names an entry by its `id`,
#      an alias, or the `--hf-repo` in its `status.args`: llama.cpp 1.1.0
#      lists a `UD-` quant's preset entry under the tag it derives from the
#      filename (`…:UD-IQ3_XXS` as `…:IQ3_XXS`), so the configured name
#      survives only as `--hf-repo` (#1221). scripts/llm_router.py applies
#      the same rule for the eval harness.
#   2. Any model currently loaded has its `model_path` fetched from
#      `/props?model=<id>`, and the prune aborts if that path is in the
#      doomed set. A belt-and-braces check on the matching below. It asks
#      by the entry's id, because the router rejects a request by a `UD-`
#      name it lists under another id.
#
# ## Matching cache files to configured models
#
# Directory level is exact: a configured `owner/repo:TAG` lives in
# `models--owner--repo`, so the mapping is built forwards (name to
# directory) and any directory no configured name maps to is deleted
# whole. No parsing of directory names back into repo ids, which is
# ambiguous for a repo whose own name contains `--`.
#
# File level asks the question llama.cpp asks: would any configured
# `repo:TAG` *select* this file? That is `find_best_model`
# (common/download.cpp), which searches the filename case-insensitively
# for `TAG[.-]`. It is deliberately not a round-trip through a derived
# tag, because the two do not agree: `get_gguf_split_info` derives the
# tag from a filename by taking the last `[-.]([A-Za-z0-9_]+)` run, which
# turns `...-UD-Q4_K_XL.gguf` into `Q4_K_XL` and so fails to match a
# configured `UD-Q4_K_XL` — unsloth's dynamic quants all have that shape,
# and the dry run duly offered to delete a 17 GB model the host was
# configured to serve.
#
# `get_gguf_split_info`'s derivation is still used, but only to answer
# "is this filename tagged at all?". Deletion stays allowlisted rather
# than denylisted: a file is removed only if it carries a parseable tag
# *and* no configured name selects it, so an untagged or unparseable
# filename survives.
#
# ## Cache layout
#
# Standard HuggingFace cache under <cache-dir>:
#
#   models--<owner>--<repo>/
#     refs/main                          -> revision id
#     snapshots/<rev>/<file>.gguf        -> symlink into ../../blobs/
#     blobs/<sha256>                     the actual bytes
#
# Bytes live in blobs/; everything in snapshots/ is a symlink. So the
# prune works by removing snapshot entries and then garbage-collecting
# blobs nothing points at any more.
set -euo pipefail

CACHE_DIR=${1:?cache dir}
PORT=${2:?port}
ENV_FILE=${3:?env file}
APPLY=${4:-false}
shift 4
CONFIGURED=("$@")

log() { printf '%s\n' "$*"; }

if ! command -v jq >/dev/null; then
  log "[!] jq is not on PATH. Refusing to prune — it is how the configured"
  log "    names are checked against the router's /v1/models."
  exit 1
fi

if [ ${#CONFIGURED[@]} -eq 0 ]; then
  log "[!] no configured models passed in. Refusing to prune — an empty"
  log "    keep-set would delete the entire cache."
  exit 1
fi

if [ ! -d "$CACHE_DIR" ]; then
  log "[!] no model cache at $CACHE_DIR — nothing to prune"
  exit 0
fi

api_key=$(grep -oP 'LLAMA_API_KEY=\K[^,]*' "$ENV_FILE" 2>/dev/null || true)
api() {
  curl -sf --max-time 15 "http://127.0.0.1:${PORT}$1" \
    ${api_key:+-H "Authorization: Bearer ${api_key}"} 2>/dev/null || true
}

# --- confirm the router is running this config -----------------------------
models_json=$(api /v1/models)
if [ -z "$models_json" ]; then
  log "[!] llama-server on 127.0.0.1:${PORT} did not answer /v1/models."
  log "    Refusing to prune — an unreachable server is exactly the state"
  log "    where we know least. Check: systemctl status llama-cpp"
  exit 1
fi

# The id of the entry a configured name names: by id or alias first, then
# by the `--hf-repo` it was configured with (see the header). Empty when
# none does; jq failing (unparseable JSON) is a non-zero exit.
router_id() {
  printf '%s' "$models_json" | jq -r --arg n "$1" '
    def hf_repo:
      (.status.args // []) as $a
      | [range(0; ($a | length) - 1) as $i
         | select($a[$i] == "--hf-repo" or $a[$i] == "-hf" or $a[$i] == "-hfr")
         | $a[$i + 1]]
        + [$a[] | strings | select(startswith("--hf-repo=")) | ltrimstr("--hf-repo=")];
    [(.data // [])[] | select(.id == $n or any((.aliases // [])[]; . == $n))]
      + [(.data // [])[] | select(any(hf_repo[]; . == $n))]
    | first(.[].id) // empty'
}

declare -A listed_as=() # configured name -> /v1/models id
for name in "${CONFIGURED[@]}"; do
  if ! id=$(router_id "$name"); then
    log "[!] could not parse the router's /v1/models. Refusing to prune."
    exit 1
  fi
  if [ -z "$id" ]; then
    log "[!] configured model '$name' is not in the router's /v1/models."
    log "    The running service is on a different generation than the"
    log "    config this prune was derived from. Deploy first, then prune."
    exit 1
  fi
  listed_as[$name]=$id
done

log "[+] router knows all ${#CONFIGURED[@]} configured model(s):"
for name in "${CONFIGURED[@]}"; do
  if [ "${listed_as[$name]}" = "$name" ]; then
    log "      $name"
  else
    log "      $name (listed as ${listed_as[$name]})"
  fi
done

# --- expected cache locations for the configured set -----------------------
# name -> repo dir basename, and the set of tags kept per repo dir.
declare -A keep_dir=()  # dir basename -> 1
declare -A keep_tags=() # dir basename -> " TAG1 TAG2 "

for name in "${CONFIGURED[@]}"; do
  repo=${name%:*}
  tag=${name##*:}
  if [ "$repo" = "$name" ] || [ -z "$tag" ]; then
    log "[!] configured model '$name' has no ':<quant>' tag. Refusing to"
    log "    prune: llama.cpp derives its own tag for such a model and the"
    log "    cache entry would not be the one this name describes."
    exit 1
  fi
  dir="models--${repo//\//--}"
  tag=${tag^^}
  keep_dir[$dir]=1
  keep_tags[$dir]="${keep_tags[$dir]:-} $tag "
done

# --- collect what to remove ------------------------------------------------
declare -a doomed=()

# The same derivation llama.cpp uses in `get_gguf_split_info`. Used only
# as a "is this tagged at all?" test — see the header for why it is not
# the thing compared against the configured tags.
derive_tag() {
  local n=${1%.gguf}
  n=$(printf '%s' "$n" | sed -E 's/-[0-9]{5}-of-[0-9]{5}$//')
  printf '%s' "$n" | sed -nE 's/.*[-.]([A-Za-z0-9_]+)$/\1/p' | tr '[:lower:]' '[:upper:]'
}

# llama.cpp's own file-selection test (`find_best_model`): a configured
# tag selects a file when the filename contains `TAG` followed by `.` or
# `-`, case-insensitively. Metacharacters in the tag are escaped so a tag
# is matched literally.
tag_selects_file() {
  local tag=$1 filename=$2 escaped
  escaped=$(printf '%s' "$tag" | sed -E 's/[][\.^$*+?(){}|\/]/\\&/g')
  printf '%s' "$filename" | grep -qiE "${escaped}[.-]"
}

for d in "$CACHE_DIR"/models--*; do
  [ -d "$d" ] || continue
  base=$(basename "$d")

  # 1. Whole repos nothing configured maps to.
  if [ -z "${keep_dir[$base]:-}" ]; then
    doomed+=("$d")
    continue
  fi

  # 2. Superseded revisions of a kept repo. `refs/main` is the cache's own
  #    record of the current revision, so this needs no guessing.
  current_rev=$(cat "$d/refs/main" 2>/dev/null || true)
  if [ -z "$current_rev" ]; then
    log "    skip  $base — no refs/main, cannot tell which revision is current"
    continue
  fi
  for s in "$d"/snapshots/*; do
    [ -d "$s" ] || continue
    [ "$(basename "$s")" = "$current_rev" ] && continue
    doomed+=("$s")
  done

  # 3. Superseded quants inside the current revision. mmproj/imatrix/mtp
  #    sidecars are never models in their own right — llama.cpp excludes
  #    them by the same substring test in `gguf_filename_is_model` when it
  #    enumerates the cache — and their filenames carry an unrelated tag,
  #    so they are never matched here and go only with their repo.
  for f in "$d/snapshots/$current_rev"/*.gguf; do
    [ -e "$f" ] || continue
    n=$(basename "$f")
    case "$n" in
      *mmproj* | *imatrix* | *mtp-*) continue ;;
    esac
    # Untagged or unparseable filenames survive; see the header.
    [ -n "$(derive_tag "$n")" ] || continue
    keep=false
    for t in ${keep_tags[$base]}; do
      if tag_selects_file "$t" "$n"; then
        keep=true
        break
      fi
    done
    [ "$keep" = true ] && continue
    doomed+=("$f")
  done
done

# --- belt and braces: nothing loaded may be in the doomed set --------------
# Only a loaded model answers /props; an unloaded one 400s, which is fine —
# there is nothing to protect for a model that isn't resident.
for name in "${CONFIGURED[@]}"; do
  encoded=$(printf '%s' "${listed_as[$name]}" | sed -e 's|/|%2F|g' -e 's|:|%3A|g')
  live=$(api "/props?model=${encoded}&autoload=false" |
    grep -oP '"model_path"\s*:\s*"\K[^"]+' || true)
  [ -n "$live" ] || continue
  live=$(readlink -f "$live")
  for p in ${doomed[@]+"${doomed[@]}"}; do
    if [ "$live" = "$(readlink -f "$p")" ] || [ -z "${live##"$(readlink -f "$p")"/*}" ]; then
      log "[!] the prune would delete $p, which holds the currently loaded"
      log "    model $name ($live). Refusing — this is a bug in the matching"
      log "    above, not a stale cache."
      exit 1
    fi
  done
done

# --- plan the blob garbage collection --------------------------------------
# A blob no surviving snapshot symlink points at can't be loaded by
# anything. Removing a snapshot entry frees only the symlink; collecting
# the blob it pointed at is what reclaims the space, and only when no
# surviving entry shares that blob (a superseded revision usually does).
# Planned before anything is removed, from the entries that will survive,
# so the dry run lists and counts exactly what the apply removes.
is_doomed() {
  local p=$1 d
  for d in ${doomed[@]+"${doomed[@]}"}; do
    if [ "$p" = "$d" ] || [ -z "${p##"$d"/*}" ]; then
      return 0
    fi
  done
  return 1
}

declare -a orphans=()
for repo in "$CACHE_DIR"/models--*; do
  [ -d "$repo/blobs" ] || continue
  # A whole doomed repo takes its blobs with it; they count with its dir.
  is_doomed "$repo" && continue
  referenced=$(find "$repo/snapshots" -type l 2>/dev/null |
    while IFS= read -r l; do is_doomed "$l" || readlink -f "$l"; done | sort -u)
  for b in "$repo"/blobs/*; do
    [ -e "$b" ] || continue
    # A live download writes continuously; an hour of no writes means it
    # was interrupted.
    case "$b" in
      *.downloadInProgress)
        [ -n "$(find "$b" -mmin +60 2>/dev/null)" ] || continue
        ;;
      *)
        printf '%s\n' "$referenced" | grep -qxF "$(readlink -f "$b")" && continue
        ;;
    esac
    orphans+=("$b")
  done
done

# --- apply -----------------------------------------------------------------
# Each path is charged its own bytes, never a symlink's target: a snapshot
# entry is a few bytes of symlink, a repo dir its blobs once each, an
# orphaned blob its size. The sum is what the cache directory shrinks by.
# `du --dereference` charged a shared blob to every entry pointing at it,
# and an orphaned one a second time when the GC removed it (#1222).
freed=0
size_of() { du -sb "$1" 2>/dev/null | cut -f1 || echo 0; }
verb=$([ "$APPLY" = "true" ] && echo remove || echo "would remove")
removing=$((${#doomed[@]} + ${#orphans[@]}))

[ "$removing" -gt 0 ] ||
  log "[+] nothing superseded — cache holds only the configured models"
for p in ${doomed[@]+"${doomed[@]}"}; do
  sz=$(size_of "$p")
  freed=$((freed + sz))
  log "    $verb $(numfmt --to=iec --suffix=B "$sz" | tr -d ' ')	${p#"$CACHE_DIR"/}"
  [ "$APPLY" = "true" ] && rm -rf -- "$p"
done
for b in ${orphans[@]+"${orphans[@]}"}; do
  sz=$(size_of "$b")
  freed=$((freed + sz))
  log "    $verb $(numfmt --to=iec --suffix=B "$sz" | tr -d ' ')	orphan blob ${b#"$CACHE_DIR"/}"
  [ "$APPLY" = "true" ] && rm -f -- "$b"
done

# --- refresh the router's cache listing ------------------------------------
# The router scans the cache at startup and keeps listing what it found, so
# a pruned model stayed in /v1/models as a removable cache entry until
# llama-cpp restarted (#1222). `GET /models?reload=1` (llama.cpp 1.1.x,
# get_router_models -> load_models) rescans: an entry whose files are gone
# is dropped, and only a running model whose files went is unloaded. A
# configured model's preset is untouched by the prune, so a loaded one
# keeps serving — unlike restarting the service, which would drop it
# mid-request.
#
# The reload is checked rather than trusted. A cache entry is stale when
# its repo dir is gone or no file in its current snapshot is one its tag
# selects; any stale entry still listed afterwards gets the restart note.
cache_ids() {
  printf '%s' "$1" | jq -r '(.data // [])[] | select(.source == "cache") | .id' 2>/dev/null || true
}
cache_entry_present() {
  local id=$1 repo tag dir rev f
  repo=${id%:*}
  tag=${id##*:}
  # Untagged: nothing to match a file against, so assume it is present.
  { [ "$repo" != "$id" ] && [ -n "$tag" ]; } || return 0
  dir="$CACHE_DIR/models--${repo//\//--}"
  [ -d "$dir" ] || return 1
  # No refs/main: the prune skipped this repo, so its files are untouched.
  rev=$(cat "$dir/refs/main" 2>/dev/null) || return 0
  for f in "$dir/snapshots/$rev"/*.gguf; do
    [ -e "$f" ] && tag_selects_file "$tag" "$(basename "$f")" && return 0
  done
  return 1
}

if [ "$APPLY" = "true" ] && [ "$removing" -gt 0 ]; then
  log ""
  before=$(cache_ids "$models_json")
  after_json=$(api "/models?reload=1")
  if [ -z "$after_json" ]; then
    log "[!] llama-server did not answer the reload request."
    after=$before
  else
    after=$(cache_ids "$after_json")
    for id in $before; do
      printf '%s\n' "$after" | grep -qxF "$id" || log "[+] router dropped $id"
    done
  fi
  stale=()
  for id in $after; do
    cache_entry_present "$id" || stale+=("$id")
  done
  if [ ${#stale[@]} -gt 0 ]; then
    log "[!] the router still lists pruned cache entries:"
    for id in "${stale[@]}"; do log "      $id"; done
    log "    They stay listed until llama-cpp restarts, and a request naming"
    log "    one fails. Restart it when no model is serving a request."
  fi
fi

log ""
if [ "$APPLY" = "true" ]; then
  log "[+] freed $(numfmt --to=iec --suffix=B "$freed" | tr -d ' ') ($freed bytes)"
else
  log "[+] would free $(numfmt --to=iec --suffix=B "$freed" | tr -d ' ') ($freed bytes) — re-run with APPLY=true to delete"
fi
