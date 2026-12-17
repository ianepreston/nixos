# The engine-neutral contract a host's inference adapter publishes for
# operator tooling (`task llm:*`, scripts/llm-host-attr.sh, the llm-radar
# check). Each adapter imports this module and, when enabled, adds its
# contract to `myInference.adapters`; `published` is the one entry.
#
# Adapters never define `published` itself: the module system counts every
# definition of a read-only option, `mkIf false` ones included, so a host
# importing both adapter modules could not evaluate it.
{ config, lib, ... }:
let
  inference = import ./common.nix { inherit lib; };
  cfg = config.myInference;
  evalTargetsProblems = lib.concatMap (
    a: map (p: "${a.engine}: ${p}") (inference.evalTargetsProblems a.engine a.evalTargets)
  ) cfg.adapters;
in
{
  options.myInference = {
    published = lib.mkOption {
      type = lib.types.nullOr inference.publishedType;
      readOnly = true;
      default = if cfg.adapters == [ ] then null else lib.head cfg.adapters;
      defaultText = lib.literalMD "the enabled adapter's contract; `null` when none is enabled";
      description = ''
        What this host's inference adapter publishes: its engine, CUDA
        capabilities, evaluation export and operator endpoint. Read this,
        never an engine's own options.
      '';
    };

    adapters = lib.mkOption {
      type = lib.types.listOf inference.publishedType;
      default = [ ];
      internal = true;
      description = "The contract of each enabled inference adapter; a host runs at most one.";
    };
  };

  config.assertions = [
    {
      assertion = lib.length cfg.adapters <= 1;
      message = ''
        myInference: ${
          lib.concatMapStringsSep " and " (a: a.engine) cfg.adapters
        } are enabled; a host runs one inference adapter.
      '';
    }
    {
      # With two adapters enabled the one-adapter message is the useful one,
      # and an adapter's export may not evaluate.
      assertion = lib.length cfg.adapters > 1 || evalTargetsProblems == [ ];
      message = ''
        myInference.published: the evaluation export departs from its contract:
        ${lib.concatStringsSep "\n" evalTargetsProblems}
      '';
    }
    {
      assertion = lib.all (
        a: (a.operator.apiKeyFormat == "env") == (a.operator.apiKeyEnvVar != null)
      ) cfg.adapters;
      message = ''
        myInference.published.operator: apiKeyEnvVar names the variable of an
        `env` key file and must be null for any other apiKeyFormat.
      '';
    }
  ];
}
