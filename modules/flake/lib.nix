# Flake-level helper library, exported as `flake.lib.*`.
# Host modules under modules/hosts/ consume `mkNixosHost` via
# `config.flake.lib.mkNixosHost` to build their nixosConfiguration.
#
# `inferenceFleet` is the cross-host inference contract; see
# modules/system/_inference/README.md. flake-parts merges `flake.lib` as one
# value, so every attribute is defined in this file.
{
  inputs,
  hostSpecs,
  lib,
  ...
}:
{
  flake.lib = {
    mkNixosHost = import ../../lib/mkNixosHost.nix;
    fleetSshKeys = import ../../lib/fleetSshKeys.nix;
    inferenceFleet = import ../system/_inference/fleet.nix { inherit lib; } {
      inherit hostSpecs;
      inherit (inputs.self) nixosConfigurations;
    };
  };
}
