# shellcheck shell=bash
set -eu
out=@textfileDir@/podman-images.prom
mkdir -p "$(dirname "$out")"

# `podman system df` reports sizes podman already tracks
# (~0.4s on a 125-image store); `du` over the overlay tree
# takes ~13s and is not worth putting on a timer. It is
# podman's own accounting, not a byte count of the
# directory — RawSize sums per-image sizes (a shared layer
# counted once per image) while the tree also holds
# container rw layers and metadata it does not report.
# Post-prune on hpp-1: RawSize 15 GB against 26 GB of
# /var/lib/containers/storage. Good for attribution and
# trend, not for exact space.
stats=$(podman system df --format json |
  jq -r '.[] | select(.Type == "Images") | "\(.Total) \(.Active) \(.RawSize) \(.RawReclaimable)"')
if [ -z "$stats" ]; then
  echo "podman-image-metrics: podman system df reported no Images row" >&2
  exit 1
fi
# shellcheck disable=SC2086
set -- $stats

tmp=$(mktemp -p "$(dirname "$out")" .podman-images.prom.XXXXXX)
{
  echo "# HELP podman_images_total Images present in the local podman store."
  echo "# TYPE podman_images_total gauge"
  echo "podman_images_total $1"
  echo "# HELP podman_images_active Images currently attached to a container."
  echo "# TYPE podman_images_active gauge"
  echo "podman_images_active $2"
  echo "# HELP podman_image_store_bytes Summed size of images in the local podman store (shared layers counted per image)."
  echo "# TYPE podman_image_store_bytes gauge"
  echo "podman_image_store_bytes $3"
  echo "# HELP podman_image_store_reclaimable_bytes Portion of podman_image_store_bytes podman considers unused."
  echo "# TYPE podman_image_store_reclaimable_bytes gauge"
  echo "podman_image_store_reclaimable_bytes $4"
} >"$tmp"
chmod 0644 "$tmp"
mv "$tmp" "$out"
