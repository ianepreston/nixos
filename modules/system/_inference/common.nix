# Engine-neutral helpers both inference adapters (`_llama-cpp/nixos.nix`,
# `_basalt/nixos.nix`) import, so the published contract's type, the
# evaluation export, the client allowlist and the checks on models and eval
# targets have one implementation. Engine-specific pieces (sizing fields, model-name
# rules, option descriptions) stay in each adapter and are passed in;
# `prefix` is the adapter's option root, which assertion messages name. The shared
# `firewallFor` helper is also imported by claude-usage's LAN listener.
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

  # The shape of `myInference.published` (published.nix), which each adapter
  # sets in one definition.
  publishedType = lib.types.submodule {
    options = {
      engine = lib.mkOption {
        type = lib.types.enum [
          "llama-cpp"
          "basalt"
        ];
        description = "The engine serving this host's API, for the operator tasks that differ per engine (how weights are fetched, listed and pruned).";
      };
      acceptsMultipleKeys = lib.mkOption {
        type = lib.types.bool;
        description = ''
          Whether the server itself accepts every client key in `llm.yaml`:
          the fleet's primary `llm/api_key` and the coding sandbox's
          `llm/sandbox_api_key`, each separately revocable. When false
          it accepts only the primary key, so a front door that also serves
          the sandbox checks both keys itself and forwards the primary one.
        '';
      };
      cudaCapabilities = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = ''
          CUDA compute capabilities the adapter compiles for on this host;
          empty when the adapter does not use CUDA. Fleet consumers use
          these to compile tools for every inference GPU.
        '';
      };
      # Built by mkEvaluationExport. Typed as a plain attrset so the export's
      # JSON stays exactly what the radar reads (a submodule would add
      # `engine = null` for llama.cpp); evalTargetsProblems checks the shape
      # instead, asserted in published.nix. Its sizing fields stay
      # llama.cpp-shaped until the radar's fit arithmetic needs an
      # engine-neutral shape.
      evalTargets = lib.mkOption {
        type = lib.types.attrs;
        description = ''
          Evaluation export for `task llm:radar` and `task llm:gate`:
          `residentBudgetMiB` and `targets.<alias>`, each with the declared
          `role` and `modalities`, the `incumbent` routing name and
          llama.cpp-shaped sizing (`contextTokens`, `cacheTypeK`,
          `cacheTypeV`, `nGpuLayers`, `nCpuMoeLayers`) that another engine's
          adapter translates its own settings into. Never an engine's
          private server configuration.
        '';
      };
      operator = lib.mkOption {
        description = "Where operator tasks reach the engine on the serving host.";
        type = lib.types.submodule {
          options = {
            platform = lib.mkOption {
              type = lib.types.enum [ "linux" ];
              description = "Where operator commands run.";
            };
            cacheDirectory = lib.mkOption {
              type = lib.types.str;
              description = "Persistent directory of downloaded model weights on the serving host.";
            };
            apiKeyFile = lib.mkOption {
              type = lib.types.str;
              description = ''
                Runtime credential file on the serving host, readable by root;
                never its contents. Operator tooling reads it only through
                `scripts/llm-api-key.sh`, per `apiKeyFormat`.
              '';
            };
            apiKeyFormat = lib.mkOption {
              type = lib.types.enum [
                "env"
                "raw"
              ];
              description = ''
                Encoding of `apiKeyFile`. `env`: a line
                `<apiKeyEnvVar>=<key>[,<key>...]`, the primary key first.
                `raw`: the key alone on the first line.
              '';
            };
            apiKeyEnvVar = lib.mkOption {
              type = lib.types.nullOr (lib.types.strMatching "[A-Za-z_][A-Za-z0-9_]*");
              default = null;
              description = "The variable holding the key list in an `env` file; null for `raw`.";
            };
            port = lib.mkOption {
              type = lib.types.port;
              description = "API port on the serving host.";
            };
            baseUrl = lib.mkOption {
              type = lib.types.str;
              description = "OpenAI API base URL on the serving host.";
            };
            models = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              description = "Configured routing names, including idle or unloaded models.";
            };
            thinkingLevelMaps = lib.mkOption {
              type = lib.types.attrsOf (lib.types.attrsOf (lib.types.nullOr lib.types.str));
              description = "Each non-empty pi `thinkingLevelMap`, keyed by the model's routing name and every alias.";
            };
          };
        };
      };
    };
  };

  # Every way `evalTargets` departs from the export `mkEvaluationExport`
  # builds, as messages; empty when it matches. `engine` is present exactly
  # for engines other than llama.cpp, the radar's default, and names the
  # publishing engine.
  evalTargetsProblems =
    engine: evalTargets:
    let
      isNatural = v: lib.isInt v && v >= 0;
      isPositive = v: lib.isInt v && v > 0;
      targetFields = {
        role = lib.isString;
        modalities = v: lib.isList v && v != [ ] && lib.all lib.isString v;
        incumbent = lib.isString;
        contextTokens = isPositive;
        cacheTypeK = lib.isString;
        cacheTypeV = lib.isString;
        nGpuLayers = isNatural;
        nCpuMoeLayers = isNatural;
      };
      keyProblems =
        where: expected: value:
        let
          actual = lib.attrNames value;
        in
        map (k: "${where}: missing `${k}`") (lib.subtractLists actual expected)
        ++ map (k: "${where}: unexpected `${k}`") (lib.subtractLists expected actual);
      valueProblems =
        where: checks: value:
        lib.concatLists (
          lib.mapAttrsToList (
            k: check: lib.optional (value ? ${k} && !check value.${k}) "${where}.${k}: malformed value"
          ) checks
        );
      targetProblems =
        alias: target:
        let
          where = "evalTargets.targets.${alias}";
        in
        if !lib.isAttrs target then
          [ "${where}: not an attribute set" ]
        else
          keyProblems where (lib.attrNames targetFields) target ++ valueProblems where targetFields target;
      topChecks = {
        residentBudgetMiB = isPositive;
        targets = lib.isAttrs;
        engine = v: v == engine;
      };
      topKeys = [
        "residentBudgetMiB"
        "targets"
      ]
      ++ lib.optional (engine != "llama-cpp") "engine";
    in
    if !lib.isAttrs evalTargets then
      [ "evalTargets: not an attribute set" ]
    else
      keyProblems "evalTargets" topKeys evalTargets
      ++ valueProblems "evalTargets" topChecks evalTargets
      ++ lib.optionals (lib.isAttrs (evalTargets.targets or null)) (
        lib.concatLists (lib.mapAttrsToList targetProblems evalTargets.targets)
      );

  # A read-only `<prefix>.<attr>` that reads `myInference.published.<attr>`
  # while the adapter is enabled, for readers not yet on the contract.
  publishedAlias =
    {
      prefix,
      enabled,
      published,
      attr,
    }:
    lib.mkOption {
      # Untyped: the published contract types the value, and a typed alias
      # would repeat every sub-option in the option reference.
      type = lib.types.attrs;
      readOnly = true;
      default =
        if enabled then
          published.${attr}
        else
          throw "${prefix}.${attr}: ${prefix} is not enabled; read myInference.published.${attr}";
      defaultText = lib.literalExpression "config.myInference.published.${attr}";
      description = ''
        Transitional read-only alias of `myInference.published.${attr}`
        while this adapter is enabled; read the published contract instead.
      '';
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
