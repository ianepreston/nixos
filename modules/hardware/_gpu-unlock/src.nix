# gpu-unlock source, shared by the kernel module and the firmware
# extraction (its Python extractors live in the same repo).
#
# Pinned by hand on purpose, with no `# renovate:` comment: this is an
# out-of-tree module that DMAs signed firmware into the GPU's Falcon/GSP,
# so a bump means reading the diff first (#1250). After moving `rev`,
# run `task hashes`.
{ fetchFromGitHub }:
fetchFromGitHub {
  owner = "zagitta";
  repo = "gpu-unlock";
  rev = "7eb51bccae0a0b7e599e084d971170e9a1e82d0c"; # v2.0.0 + 3, 2026-10-28
  hash = "sha256-1KD/J1S1uyI5GGoTwQ1cU/sXeEKlG54exSvi6U+j73M=";
}
