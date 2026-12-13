{ inputs, ... }:
{
  config.hostSpecs.iso = {
    hostName = "iso";

    inherit (inputs.nix-secrets) email;
  };
}
