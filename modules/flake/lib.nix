# Flake-level helper library, exported as `flake.lib.*`.
# Host modules under modules/hosts/ consume `mkNixosHost` via
# `config.flake.lib.mkNixosHost` to build their nixosConfiguration.
#
# `inferenceFleet` is the cross-host inference contract and
# `workstationLlmGateway` the gateway workstations and operator tasks reach it
# through; see modules/system/_inference/README.md. `hostInventory` is the
# host list and user metadata Task wrappers read; see
# docs/agents/testing-and-bootstrap.md#host-inventory. flake-parts merges
# `flake.lib` as one value, so every attribute is defined in this file.
{
  config,
  inputs,
  hostSpecs,
  lib,
  ...
}:
let
  # The one choice of the server whose gateway (modules/apps/llm-gateway.nix)
  # the workstations' agents, the coding sandbox's `llm` secret and
  # `task llm:agent-eval` use. Server apps choose their own gateway.
  workstationGatewayHost = "amos1";
in
{
  flake.lib = {
    mkNixosHost = import ../../lib/mkNixosHost.nix;
    fleetSshKeys = import ../../lib/fleetSshKeys.nix;
    inferenceFleet = import ../system/_inference/fleet.nix { inherit lib; } {
      inherit hostSpecs;
      inherit (inputs.self) nixosConfigurations;
    };
    workstationLlmGateway = import ../system/_inference/workstation-gateway.nix { inherit lib; } {
      host = workstationGatewayHost;
      backends = lib.attrNames inputs.self.lib.inferenceFleet;
      inherit (inputs.self) nixosConfigurations;
    };
    hostInventory = import ../../lib/hostInventory.nix { inherit lib; } {
      inherit hostSpecs;
      configurations = {
        nixos = inputs.self.nixosConfigurations;
        darwin = inputs.self.darwinConfigurations;
        home = inputs.self.homeConfigurations;
      };
      inherit (config.myHostInventory) externalSshTargets;
    };
  };
}
