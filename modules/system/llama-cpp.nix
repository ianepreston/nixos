# Inference owner: typed model contract and the CUDA/systemd adapter.
# Operational notes live in _llama-cpp/README.md and docs/runbooks/local-llm.md.
{ inputs, ... }:
{
  flake.modules.nixos.llama-cpp = import ./_llama-cpp/nixos.nix { inherit inputs; };
}
