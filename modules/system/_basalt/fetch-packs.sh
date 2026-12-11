#!/usr/bin/env bash
# Download each configured Basalt pack into the pack directory, pinned to
# a Hugging Face revision and checked against its sha256 (#1232).
#
#   fetch-packs.sh <manifest.json> <pack dir>
#
# The manifest is a JSON list of {file, url, sha256, size}. A pack whose
# `<file>.sha256` marker already names the pinned hash is left alone, so a
# restart costs a stat per pack rather than hashing tens of GB. A pack
# present without the marker (copied in by hand, or a download this
# script didn't finish checking) is hashed once and either marked or
# moved aside. Downloads resume from `<file>.part`.
#
# Packs the manifest no longer names are reported, never deleted: they
# are tens of GB each and the operator decides (docs/runbooks/local-llm.md).
set -euo pipefail

manifest=$1
dir=$2
cd "$dir"

verify() {
  local path=$1 want=$2 got
  got=$(sha256sum "$path" | cut -d' ' -f1)
  [ "$got" = "$want" ]
}

count=$(jq length "$manifest")
wanted=()
for i in $(seq 0 $((count - 1))); do
  file=$(jq -r ".[$i].file" "$manifest")
  url=$(jq -r ".[$i].url" "$manifest")
  sha=$(jq -r ".[$i].sha256" "$manifest")
  size=$(jq -r ".[$i].size" "$manifest")
  wanted+=("$file")

  if [ -f "$file" ] && [ "$(cat "$file.sha256" 2>/dev/null)" = "$sha" ]; then
    echo "$file: present"
    continue
  fi
  if [ -f "$file" ]; then
    echo "$file: present without a matching marker; checking its hash"
    if verify "$file" "$sha"; then
      echo "$sha" >"$file.sha256"
      echo "$file: verified"
      continue
    fi
    echo "$file: hash mismatch; moving it to $file.bad and downloading again" >&2
    mv -f "$file" "$file.bad"
  fi

  echo "$file: downloading $size bytes"
  curl --fail --location --silent --show-error --retry 5 --retry-delay 10 \
    --continue-at - --output "$file.part" "$url"
  if [ "$(stat -c %s "$file.part")" != "$size" ]; then
    echo "$file: downloaded $(stat -c %s "$file.part") bytes, expected $size" >&2
    exit 1
  fi
  if ! verify "$file.part" "$sha"; then
    echo "$file: sha256 mismatch after download; removing the partial file" >&2
    rm -f "$file.part"
    exit 1
  fi
  mv "$file.part" "$file"
  echo "$sha" >"$file.sha256"
  echo "$file: downloaded and verified"
done

for path in *.basalt; do
  [ -e "$path" ] || continue
  keep=
  for file in "${wanted[@]}"; do
    [ "$path" = "$file" ] && keep=1
  done
  [ -n "$keep" ] || echo "$path: not configured any more; remove it by hand to free $(du -h "$path" | cut -f1)"
done
