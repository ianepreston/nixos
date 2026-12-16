# Engine-neutral helpers both inference adapters (`_llama-cpp/nixos.nix`,
# `_basalt/nixos.nix`) import, so the evaluation export, the client
# allowlist and the checks on models and eval targets have one
# implementation. Engine-specific pieces (sizing fields, model-name
# rules, option descriptions) stay in each adapter and are passed in;
# `prefix` is the adapter's option root, which assertion messages name.
{ lib }:
let
  modelNamesForAlias =
    models: alias: lib.attrNames (lib.filterAttrs (_: model: lib.elem alias model.aliases) models);
  allAliases = models: lib.concatMap (m: m.aliases) (lib.attrValues models);
in
{
  inherit modelNamesForAlias allAliases;

  targetType = lib.types.submodule {
    options = {
      role = lib.mkOption {
        type = lib.types.enum [
          "generalist"
          "coding"
          "vision"
        ];
        description = "The job this alias is evaluated to replace.";
      };
      modalities = lib.mkOption {
        type = lib.types.listOf (
          lib.types.enum [
            "text"
            "image"
          ]
        );
        default = [ "text" ];
        description = "Input modalities a candidate must support for this alias.";
      };
    };
  };

  # `sizing` maps the alias's incumbent model to the engine's sizing
  # fields (contextTokens, cacheTypeK/V, nGpuLayers, nCpuMoeLayers).
  mkEvaluationExport =
    {
      evaluation,
      models,
      sizing,
    }:
    {
      inherit (evaluation) residentBudgetMiB;
      targets = lib.mapAttrs (
        alias: target:
        let
          name = lib.head (modelNamesForAlias models alias);
        in
        target // { incumbent = name; } // sizing models.${name}
      ) evaluation.targets;
    };

  allowedClientsOption =
    description:
    lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "192.0.2.11" ];
      inherit description;
    };

  # iptables rather than nftables rules because the fleet is still on
  # the iptables backend (`networking.nftables.enable = false`), which
  # is what `extraInputRules` would need. IPv4-only: the LAN this
  # serves is v4 and the allowlist is written as v4 addresses.
  firewallFor =
    { port, allowedClients }:
    lib.mkIf (allowedClients != [ ]) {
      extraCommands = lib.concatMapStringsSep "\n" (
        src: "iptables -A nixos-fw -p tcp -s ${src} --dport ${toString port} -j nixos-fw-accept"
      ) allowedClients;
      extraStopCommands = lib.concatMapStringsSep "\n" (
        src: "iptables -D nixos-fw -p tcp -s ${src} --dport ${toString port} -j nixos-fw-accept || true"
      ) allowedClients;
    };

  commonAssertions =
    {
      prefix,
      models,
      evaluationTargets,
      emptyModelsMessage ? "${prefix}.models is empty.",
    }:
    let
      aliases = allAliases models;
    in
    [
      {
        assertion = models != { };
        message = emptyModelsMessage;
      }
      {
        assertion = lib.length (lib.unique aliases) == lib.length aliases;
        message = "${prefix}.models: duplicate alias in ${lib.concatStringsSep ", " aliases}.";
      }
      {
        assertion = lib.all (alias: modelNamesForAlias models alias != [ ]) (
          lib.attrNames evaluationTargets
        );
        message = ''
          ${prefix}.evaluation.targets declares an alias absent from
          ${prefix}.models: ${
            lib.concatStringsSep ", " (
              lib.filter (alias: modelNamesForAlias models alias == [ ]) (lib.attrNames evaluationTargets)
            )
          }.
        '';
      }
    ];
}
