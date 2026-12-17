# The fleet view of the inference contract, published as
# `flake.lib.inferenceFleet` (modules/flake/lib.nix): each configuration that
# publishes `myInference.published`, keyed by its hostSpecs name, as that
# contract plus `lanAddress`, the hostSpec field other hosts reach it at.
#
# It reads nothing of a configuration but `myInference.published`, so a
# host's other settings (NixOS or Home Manager) may read the fleet, its own
# entry included, without an evaluation cycle. Nothing feeding `published`
# may read it. The `inference-fleet` flake check proves both.
{ lib }:
{ hostSpecs, nixosConfigurations }:
lib.mapAttrs
  (
    host: configuration:
    configuration.config.myInference.published
    // {
      inherit (hostSpecs.${host}) lanAddress;
    }
  )
  (
    lib.filterAttrs (
      _: configuration: (configuration.config.myInference.published or null) != null
    ) nixosConfigurations
  )
