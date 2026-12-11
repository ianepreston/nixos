# Basalt inference server (#1232): terra's local LLM engine. Source build,
# pack downloads and the systemd unit; notes in _basalt/README.md and
# docs/runbooks/local-llm.md.
{ inputs, ... }:
{
  flake.modules.nixos.basalt = import ./_basalt/nixos.nix { inherit inputs; };
}
