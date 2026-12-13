# Derive networking.hostName from hostSpec so host renames have one source.
{
  inputs,
  hostSpec,
  system ? "x86_64-linux",
  extraModules ? [ ],
}:
inputs.nixpkgs.lib.nixosSystem {
  inherit system;
  specialArgs = {
    inherit inputs hostSpec;
  };
  modules = extraModules ++ [
    { networking.hostName = hostSpec.hostName; }
  ];
}
