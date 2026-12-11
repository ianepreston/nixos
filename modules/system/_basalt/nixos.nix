{ inputs }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.myBasalt;
  stateDir = "/var/lib/basalt";
  packDir = "${stateDir}/packs";
  allAliases = lib.concatMap (m: m.aliases) (lib.attrValues cfg.models);

  # Same reasoning as llama-cpp's package: CUDA 13 and the newest toolchain
  # come from nixpkgs-unstable, scoped to this one package.
  pkgsCuda = import inputs.nixpkgs-unstable {
    inherit (pkgs.stdenv.hostPlatform) system;
    config = pkgs.config // {
      cudaSupport = true;
      cudaCapabilities = [ cfg.cudaCapability ];
    };
  };
  package = pkgsCuda.callPackage ./package.nix {
    models = lib.unique (lib.mapAttrsToList (_: m: m.architecture) cfg.models);
    inherit (cfg) cudaCapability;
  };

  packFile = name: "${name}.basalt";

  # One model entry per configured model. `alias` is the model's own name
  # followed by its role aliases, comma-separated: the patched server
  # (aliases.patch) lists the first as the entry's `id` and answers to the
  # rest, so /v1/models looks like llama.cpp's router (id = model name,
  # aliases = roles) and the eval tooling resolves names the same way.
  modelEntry =
    name: model:
    {
      model = "${packDir}/${packFile name}";
      alias = lib.concatStringsSep "," ([ name ] ++ model.aliases);
      max-context = model.maxContext;
      inherit (model) kv;
      idle-unload = cfg.idleUnloadSeconds;
    }
    // lib.optionalAttrs model.vision { vision = "dynamic"; };

  serverConfig = pkgs.writeText "basalt.json" (
    builtins.toJSON {
      version = 2;
      models = lib.mapAttrsToList modelEntry cfg.models;
      server = {
        host = cfg.listenAddress;
        inherit (cfg) port;
        # Nothing loads until a request asks for it, so an idle boot holds
        # no VRAM and no pinned RAM; idle-unload returns to this state.
        lazy = true;
        # No `allowed-host`: Basalt checks `Host` (its DNS-rebinding
        # defence) only when it runs without an API key, and this module
        # always passes one, so a reverse proxy's vhost name needs no entry.
        # Next to the config by default, which is the store.
        totals-file = "${stateDir}/totals.json";
      };
    }
  );

  packManifest = pkgs.writeText "basalt-packs.json" (
    builtins.toJSON (
      lib.mapAttrsToList (name: model: {
        file = packFile name;
        url = "https://huggingface.co/${model.hfRepo}/resolve/${model.revision}/${packFile name}";
        inherit (model) sha256 size;
      }) cfg.models
    )
  );

  fetchPacks = pkgs.writeShellApplication {
    name = "basalt-fetch-packs";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      jq
    ];
    text = builtins.readFile ./fetch-packs.sh;
  };

  # The radar and the gate read this, never the server config. The
  # llama.cpp-shaped sizing fields keep the radar's fit arithmetic working:
  # Basalt's 8-bit KV formats cost what llama.cpp's q8_0 does per cell, and
  # it places experts itself, so there is no layer offload to report.
  kvAsLlamaCpp = {
    int8 = "q8_0";
    fp8 = "q8_0";
    fp16 = "f16";
  };
  modelNamesForAlias =
    alias: lib.attrNames (lib.filterAttrs (_: model: lib.elem alias model.aliases) cfg.models);
  evaluationExport = {
    engine = "basalt";
    inherit (cfg.evaluation) residentBudgetMiB;
    targets = lib.mapAttrs (
      alias: target:
      let
        name = lib.head (modelNamesForAlias alias);
        model = cfg.models.${name};
      in
      target
      // {
        incumbent = name;
        contextTokens = model.maxContext;
        cacheTypeK = kvAsLlamaCpp.${model.kv};
        cacheTypeV = kvAsLlamaCpp.${model.kv};
        nGpuLayers = 99;
        nCpuMoeLayers = 0;
      }
    ) cfg.evaluation.targets;
  };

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

  exported =
    type: description: default:
    lib.mkOption {
      inherit type description default;
      readOnly = true;
    };
in
{
  options.myBasalt = {
    enable = lib.mkEnableOption "Basalt, a multi-model inference server for Blackwell GPUs";

    cudaCapability = lib.mkOption {
      type = lib.types.enum [
        "12.0"
        "12.1"
      ];
      example = "12.0";
      description = ''
        The host GPU's compute capability. Basalt compiles for exactly one,
        and only Blackwell: 12.0 (RTX 50-series) or 12.1 (GB10).
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8080;
      description = "TCP port the server listens on.";
    };

    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      example = "0.0.0.0";
      description = ''
        Bind address. Anything but loopback needs `allowedClients`, which
        decides who gets through the firewall.
      '';
    };

    allowedClients = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "192.0.2.11" ];
      description = ''
        Source addresses (iptables `-s` syntax) allowed to reach `port`.
        Empty opens nothing, which is right for a loopback bind.
      '';
    };

    idleUnloadSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      example = 300;
      description = ''
        Idle seconds after which the loaded model's engine process exits
        (`idle-unload`), handing back all of its VRAM and its pinned RAM.
        The next request pays a load (about 4 to 9 s from the SSD).

        Deliberately not `idle-sleep`, which frees VRAM but keeps the RAM
        copy of the experts: on a 32 GB machine that RAM is what a game
        needs (#1232).
      '';
    };

    models = lib.mkOption {
      description = ''
        The packs this host serves, keyed by the pack's file name without
        `.basalt`. The key is also the model's name in `/v1/models`;
        clients should use an alias.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            architecture = lib.mkOption {
              type = lib.types.enum [
                "qwen4exp"
                "gemma4"
              ];
              description = ''
                Basalt's architecture id for the pack (`-DBASALT_MODELS`).
                The package compiles exactly the architectures configured
                here; a pack of one left out fails at load.
              '';
            };
            hfRepo = lib.mkOption {
              type = lib.types.str;
              example = "jesdga/Qwen4-35B-A3B-Basalt";
              description = "Hugging Face repository the pack is downloaded from.";
            };
            revision = lib.mkOption {
              type = lib.types.strMatching "[0-9a-f]{40}";
              description = "Full commit of `hfRepo` to download from.";
            };
            sha256 = lib.mkOption {
              type = lib.types.strMatching "[0-9a-f]{64}";
              description = "The pack's sha256 (Hugging Face's LFS object id).";
            };
            size = lib.mkOption {
              type = lib.types.ints.positive;
              description = "The pack's size in bytes, checked before hashing.";
            };
            aliases = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              example = [ "text" ];
              description = "Role names this model answers to.";
            };
            maxContext = lib.mkOption {
              type = lib.types.ints.positive;
              description = "Longest context (`max-context`).";
            };
            kv = lib.mkOption {
              type = lib.types.enum [
                "fp16"
                "int8"
                "fp8"
              ];
              description = "KV cache format (`kv`). Each model accepts only some.";
            };
            vision = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = ''
                Image input (`vision = "dynamic"`): the encoder borrows the
                prompt path's buffers per request and keeps no VRAM at rest.
              '';
            };
          };
        }
      );
    };

    evaluation = {
      residentBudgetMiB = lib.mkOption {
        type = lib.types.ints.positive;
        description = ''
          GPU memory available to a candidate after the host's desktop
          workload has taken its share. An evaluation budget, not nominal
          card capacity.
        '';
      };
      targets = lib.mkOption {
        type = lib.types.attrsOf targetType;
        default = { };
        description = "Alias-level evaluation roles, as `myLlamaCpp.evaluation.targets`.";
      };
    };

    evalTargets = exported lib.types.attrs ''
      Read-only evaluation export for local tooling, in the shape of
      `myLlamaCpp.evalTargets` plus `engine = "basalt"`.
    '' evaluationExport;

    # The same published operator contract `myLlamaCpp.operator` carries,
    # so `task llm:*` reaches either engine the same way
    # (scripts/llm-host-attr.sh picks the one a host enables).
    operator = {
      platform = exported (lib.types.enum [ "linux" ]) "Where operator commands run." "linux";
      cacheDirectory = exported lib.types.str "Directory holding the downloaded packs." packDir;
      # Set below, with the sops template it names.
      apiKeyFile = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        description = "Runtime credential file on the serving host; never its contents.";
      };
      apiKeyFormat = exported (lib.types.enum [ "env" ]) "Credential file encoding." "env";
      port = exported lib.types.port "API port on the serving host." cfg.port;
      baseUrl =
        exported lib.types.str "OpenAI API base URL on the serving host."
          "http://127.0.0.1:${toString cfg.port}/v1";
      models =
        exported (lib.types.listOf lib.types.str) "Configured model names, including unloaded ones."
          (lib.attrNames cfg.models);
      # Basalt's dialects map every pi level onto what each chat template
      # accepts (Qwen4's `medium` becomes `high`), so none needs a map.
      thinkingLevelMaps = exported (lib.types.attrsOf (
        lib.types.attrsOf (lib.types.nullOr lib.types.str)
      )) "Per-model pi thinkingLevelMap; empty for Basalt." { };
    };
  };

  config = lib.mkIf cfg.enable {
    myBasalt.operator.apiKeyFile = config.sops.templates."basalt-operator.env".path;

    assertions = [
      {
        assertion = cfg.models != { };
        message = "myBasalt.models is empty.";
      }
      {
        assertion = lib.length (lib.unique allAliases) == lib.length allAliases;
        message = "myBasalt.models: duplicate alias in ${lib.concatStringsSep ", " allAliases}.";
      }
      {
        assertion = lib.all (n: lib.match "[A-Za-z0-9._-]+" n != null) (
          lib.attrNames cfg.models ++ allAliases
        );
        message = ''
          myBasalt.models: names and aliases must be plain [A-Za-z0-9._-]
          words; the server config joins them with commas.
        '';
      }
      {
        assertion = lib.all (alias: modelNamesForAlias alias != [ ]) (lib.attrNames cfg.evaluation.targets);
        message = ''
          myBasalt.evaluation.targets declares an alias absent from
          myBasalt.models: ${
            lib.concatStringsSep ", " (
              lib.filter (alias: modelNamesForAlias alias == [ ]) (lib.attrNames cfg.evaluation.targets)
            )
          }.
        '';
      }
    ];

    users.users.basalt = {
      isSystemUser = true;
      group = "basalt";
      home = stateDir;
    };
    users.groups.basalt = { };

    myObservability.monitoredSystemdUnits = [
      "basalt"
      "basalt-packs"
    ];
    # At the default log level the journal is load, swap and per-request
    # timing lines (`[server] s1 done pp=… tg=…`), never prompt text
    # (`debug` and `request-lines` stay off), so a sandbox with this host's
    # observation grant may read it, as it may llama-cpp's (#782).
    myObservability.sandboxInspectableUnits = [ "basalt.service" ];

    # The fleet key from llm.yaml, as myLlamaCpp reads it. Basalt takes
    # exactly one key (`--api-key-file`, its first line), so the coding
    # sandbox's second key is checked by the servers' Caddy routes instead
    # and never reaches this host (modules/apps/llm-terra.nix).
    sops = {
      secrets."llama-cpp/api_key" = {
        sopsFile = "${inputs.nix-secrets}/sops/llm.yaml";
        owner = "basalt";
        # Read directly by ExecStart, so the trigger sits on the secret
        # (docs/agents/app-state.md).
        restartUnits = [ "basalt.service" ];
      };
      # For `task llm:*`, which reads `LLAMA_API_KEY=` from the operator
      # contract's file on every engine.
      templates."basalt-operator.env".content = ''
        LLAMA_API_KEY=${config.sops.placeholder."llama-cpp/api_key"}
      '';
    };

    systemd = {
      tmpfiles.settings.basalt = {
        ${stateDir}.d = {
          user = "basalt";
          group = "basalt";
          mode = "0750";
        };
        ${packDir}.d = {
          user = "basalt";
          group = "basalt";
          mode = "0750";
        };
      };

      # Packs are runtime downloads into the state directory, like llama.cpp's
      # GGUF cache: tens of GB each, and no business in the store.
      services.basalt-packs = {
        description = "Download the configured Basalt packs";
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "basalt";
          Group = "basalt";
          ExecStart = "${lib.getExe fetchPacks} ${packManifest} ${packDir}";
          # A first download is ~50 GB.
          TimeoutStartSec = "infinity";
          ProtectSystem = "strict";
          ReadWritePaths = [ packDir ];
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
        };
      };

      services.basalt = {
        description = "Basalt inference server";
        wantedBy = [ "multi-user.target" ];
        # sops-install-secrets is a unit (modules/system/sops.nix); without
        # the edge a first start can read a not-yet-rendered key file.
        after = [
          "sops-install-secrets.service"
          "basalt-packs.service"
        ];
        requires = [
          "sops-install-secrets.service"
          "basalt-packs.service"
        ];
        environment = {
          HOME = stateDir;
          # The server's sources are in the store.
          PYTHONDONTWRITEBYTECODE = "1";
        };
        serviceConfig = {
          User = "basalt";
          Group = "basalt";
          ExecStart = lib.escapeShellArgs [
            (lib.getExe package)
            "serve"
            "--config"
            "${serverConfig}"
            "--python"
            package.python
            "--api-key-file"
            config.sops.secrets."llama-cpp/api_key".path
          ];
          Restart = "on-failure";
          RestartSec = 10;
          # An unload ends the engine child, not this process; stopping the
          # unit ends both.
          KillMode = "control-group";
          ProtectSystem = "strict";
          ReadWritePaths = [ stateDir ];
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
          # The engine pins host memory through the CUDA driver, which holds
          # the lock itself; LimitMEMLOCK does not cap it (#1232).
          LimitMEMLOCK = "infinity";
        };
      };
    };

    # Scoped by source address, the same iptables rules as myLlamaCpp.
    networking.firewall = lib.mkIf (cfg.allowedClients != [ ]) {
      extraCommands = lib.concatMapStringsSep "\n" (
        src: "iptables -A nixos-fw -p tcp -s ${src} --dport ${toString cfg.port} -j nixos-fw-accept"
      ) cfg.allowedClients;
      extraStopCommands = lib.concatMapStringsSep "\n" (
        src: "iptables -D nixos-fw -p tcp -s ${src} --dport ${toString cfg.port} -j nixos-fw-accept || true"
      ) cfg.allowedClients;
    };
  };
}
