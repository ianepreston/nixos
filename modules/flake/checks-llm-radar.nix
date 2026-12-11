# Shortlist, sizing and issue-deduplication policy tests for
# scripts/llm-radar.py, the script behind `task llm:radar` (#1020, #779). The
# test loads its sibling llm-radar.py and llm-radar-policy.json and patches
# `fetch`, so no leaderboard, Hugging Face or GitHub request is made and no
# model service is involved.
#
# It also receives every inference host's real `evalTargets` (llama.cpp's
# `myLlamaCpp` or Basalt's `myBasalt`, same shape), so an alias added or an
# incumbent changed without a matching comparator entry in the policy
# fails here rather than silently falling back to a floor.
{ inputs, lib, ... }:
let
  engineOf =
    host:
    if host.config.myBasalt.enable or false then
      host.config.myBasalt
    else if host.config.myLlamaCpp.enable or false then
      host.config.myLlamaCpp
    else
      null;
  fleetTargets = lib.mapAttrs (_: host: (engineOf host).evalTargets) (
    lib.filterAttrs (_: host: engineOf host != null) inputs.self.nixosConfigurations
  );
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.llm-radar =
        pkgs.runCommand "llm-radar-tests"
          {
            nativeBuildInputs = [ pkgs.python3 ];
            LLM_RADAR_FLEET_TARGETS = pkgs.writeText "llm-radar-fleet-targets.json" (
              builtins.toJSON fleetTargets
            );
          }
          ''
            cp ${../../scripts/llm-radar.py} llm-radar.py
            cp ${../../scripts/llm-radar-policy.json} llm-radar-policy.json
            cp ${../../scripts/llm-radar-test.py} llm-radar-test.py
            python3 llm-radar-test.py
            touch "$out"
          '';
    };
}
