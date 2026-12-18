# shellcheck shell=bash
set -euo pipefail

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Removal candidates: images built more than the retention
# window ago. `until` filters on the build timestamp baked
# into the image manifest, not on when this host pulled it,
# so it is a "how much upstream release history to keep"
# knob and nothing more. It is emphatically not a safety
# net — when #570 was written, 8 of the 15 images backing
# hpp-1's running apps had been built more than 14 days ago.
podman images --filter "until=@retentionHours@h" --format '{{.ID}}' |
  sed 's/^sha256://' | cut -c1-12 | sort -u >"$work/candidates"

{
  # Every image the current generation declares. Refs are
  # resolved to IDs because one image can carry several tags
  # and a re-pull can move a tag off the image we still run
  # (digest-pinned apps show up as <none> in `podman
  # images`). A ref that was never pulled contributes
  # nothing, and says so on stderr.
  while read -r ref; do
    [ -n "$ref" ] || continue
    if ! podman image inspect --format '{{.Id}}' "$ref" 2>/dev/null; then
      # Not fatal — an app that has never started has never
      # pulled its image — but this is the one way the prune
      # could drop something it should have kept, so say so
      # rather than swallowing it.
      echo "podman-image-prune: declared image $ref is not in the local store" >&2
    fi
  done <@declaredImagesFile@

  # Backstop, not the primary guard: anything with a
  # container object attached right now. Covers images pulled
  # by hand outside the configuration; contributes nothing
  # for a stopped app, whose container object the
  # oci-containers units remove on stop.
  podman ps -a --no-trunc --format '{{.ImageID}}'
} | sed 's/^sha256://' | cut -c1-12 | sort -u >"$work/keep"

comm -23 "$work/candidates" "$work/keep" >"$work/remove"

removed=0
skipped=0
while read -r id; do
  [ -n "$id" ] || continue
  if podman rmi "$id" >/dev/null 2>&1; then
    removed=$((removed + 1))
  else
    # Unforced on purpose: `podman rmi` refuses an image a
    # container picked up between the snapshot above and
    # now. Log and carry on rather than failing the unit —
    # the next run retries, and PodmanImageStoreLarge
    # (modules/system/victoriametrics.nix) is the backstop if
    # removals stop working outright.
    echo "podman-image-prune: could not remove $id, leaving it in place" >&2
    skipped=$((skipped + 1))
  fi
done <"$work/remove"

echo "podman-image-prune: removed $removed image(s), skipped $skipped"
