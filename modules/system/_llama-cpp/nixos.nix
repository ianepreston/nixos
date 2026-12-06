{ inputs }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.myLlamaCpp;
  rendered = import ./render.nix { inherit lib cfg; };
  # Section names are the model names, and the keys are llama-server
  # arguments with their leading dashes stripped — `c` and `ctk` are the
  # short forms of `--ctx-size` and `--cache-type-k`.
  #
  # `hf-repo` repeats the section name on purpose. When the model is
  # already cached the two entries merge and it is a no-op; when it is
  # not, it is the only thing that tells the router where to fetch the
  # weights from, and without it a freshly-provisioned host serves an
  # empty model list.
  preset = pkgs.writeText "llama-models.ini" (lib.generators.toINI { } rendered.modelsPreset);

  # The radar consumes this compact contract instead of `models`, which
  # is an implementation surface for llama-server. The mechanical fields
  # are derived below so a cache, context or offload change cannot drift
  # from the evaluation assumptions.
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

  modelNamesForAlias =
    alias: lib.attrNames (lib.filterAttrs (_: model: lib.elem alias model.aliases) cfg.models);
  modelNameForAlias = alias: lib.head (modelNamesForAlias alias);
  modelForAlias = alias: cfg.models.${modelNameForAlias alias};
  evaluationExport = {
    inherit (cfg.evaluation) residentBudgetMiB;
    targets = lib.mapAttrs (
      alias: target:
      let
        model = modelForAlias alias;
      in
      target
      // {
        incumbent = modelNameForAlias alias;
        contextTokens = model.ctxSize;
        inherit (model)
          cacheTypeK
          cacheTypeV
          nGpuLayers
          nCpuMoeLayers
          ;
      }
    ) cfg.evaluation.targets;
  };

  # From nixpkgs-unstable, not the stable channel: llama.cpp ships a release
  # every week or two and new model architectures land only in new releases,
  # while stable freezes the package for the release cycle (26.11 stayed on
  # 1.0.0 with no backports of 1.1.x). nixpkgs master follows upstream
  # releases within a day or two; a scoped `nixpkgs-unstable` lock bump picks
  # one up. Only the package moves; `services.llama-cpp` stays on stable.
  pkgsCuda = import inputs.nixpkgs-unstable {
    inherit (pkgs.stdenv.hostPlatform) system;
    config = pkgs.config // {
      cudaSupport = true;
      inherit (cfg) cudaCapabilities;
    };
  };

in
{
  imports = [
    ./common.nix
    ./operator.nix
  ];
  options.myLlamaCpp = {
    allowedClients = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "192.0.2.11" ];
      description = ''
        Source addresses (iptables `-s` syntax — a bare IPv4 address
        or a CIDR) allowed to reach `port`. Empty (the default) opens
        nothing, which is correct for a loopback-only bind. Prefer
        listing the single reverse-proxy host over a whole subnet: the
        hop is plaintext HTTP and llama-server's own `--api-key` is
        the only thing in front of it.
      '';
    };

    evaluation = {
      residentBudgetMiB = lib.mkOption {
        type = lib.types.ints.positive;
        description = ''
          GPU memory available to a candidate after this host's desktop
          or NVENC workload has taken its share. This is an evaluation
          budget, not nominal card capacity.
        '';
      };
      targets = lib.mkOption {
        type = lib.types.attrsOf targetType;
        default = { };
        description = ''
          Alias-level evaluation roles. The radar derives active context,
          KV types and offload settings, then consumes only evalTargets.
        '';
      };
    };

    evalTargets = lib.mkOption {
      type = lib.types.attrs;
      readOnly = true;
      default = evaluationExport;
      description = ''
        Read-only evaluation-facing export for local tooling. Combines the
        declared role/budget with the active model's sizing assumptions.
      '';
    };

    cudaCapabilities = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      example = [ "12.0" ];
      description = ''
        CUDA compute capabilities to compile kernels for — exactly the
        host's GPU, nothing else. RTX 5080 (Blackwell) is "12.0",
        RTX 3070 (Ampere) is "8.6". Getting this wrong doesn't fail
        the build; it fails at runtime with no usable kernels.
      '';
    };

  };

  config = lib.mkIf cfg.enable {
    myLlamaCpp.operator = {
      platform = "linux";
      cacheDirectory = "/var/lib/llama-cpp/models";
      apiKeyFile = config.sops.templates."llama-cpp.env".path;
      apiKeyFormat = "env";
    };
    # Child model processes are not units; their state is collected by
    # llm-metrics. The router itself is a normal service worth monitoring.
    myObservability.monitoredSystemdUnits = [ "llama-cpp" ];
    # At llama-server's default verbosity its journal is load/serve
    # diagnostics (model, slot, timing, auth failures), never prompt text, so a sandbox with this host's observation grant may
    # read it (#782).
    myObservability.sandboxInspectableUnits = [ "llama-cpp.service" ];

    assertions = [
      {
        assertion = lib.all (alias: modelNamesForAlias alias != [ ]) (lib.attrNames cfg.evaluation.targets);
        message = ''
          myLlamaCpp.evaluation.targets declares an alias absent from
          myLlamaCpp.models: ${
            lib.concatStringsSep ", " (
              lib.filter (alias: modelNamesForAlias alias == [ ]) (lib.attrNames cfg.evaluation.targets)
            )
          }.
        '';
      }
    ];

    # The key never reaches `settings`/argv — /nix/store and /proc/*/cmdline
    # are both world-readable. llama-server reads `--api-key` from
    # LLAMA_API_KEY, so an EnvironmentFile keeps it off both.
    #
    # Router mode does not weaken this. llama.cpp strips LLAMA_API_KEY
    # from the preset it renders into each child's argv (so it is
    # absent from the argv that `/v1/models` echoes back — an
    # endpoint that was public through b9190), and the children
    # pick the key up from the inherited environment instead.
    #
    # llm.yaml rather than the per-host file because the servers
    # fronting this need the same key: caddy injects it upstream on
    # behalf of an authentik-authenticated browser (see
    # modules/apps/llm-terra.nix). llm.yaml lists exactly the hosts that
    # read either llama key (#505).
    #
    # The coding sandbox's session secret `llm` (#998) is a second,
    # sandbox-only key, so it can be rotated without touching caddy or
    # the fleet's own clients. llama-server takes a comma-separated key
    # list in LLAMA_API_KEY, and router children inherit the whole list.
    # The primary key stays first: every script that reads this file
    # for its own bearer token takes the first entry. Caddy's injected
    # token comes from its own template (llm-caddy-auth.nix) and stays
    # the primary key alone.
    sops = {
      secrets."llama-cpp/api_key".sopsFile = "${inputs.nix-secrets}/sops/llm.yaml";
      secrets."llama-cpp/sandbox_api_key".sopsFile = "${inputs.nix-secrets}/sops/llm.yaml";

      templates."llama-cpp.env" = {
        content = ''
          LLAMA_API_KEY=${config.sops.placeholder."llama-cpp/api_key"},${
            config.sops.placeholder."llama-cpp/sandbox_api_key"
          }
        '';
        restartUnits = [ "llama-cpp.service" ];
      };
    };

    services.llama-cpp = {
      enable = true;
      package = pkgsCuda.llama-cpp;
      # Only host and port go through upstream's `settings`, so its other
      # consumers (openFirewall's port) agree with the real listener. The
      # argv itself is ExecStart below.
      settings = {
        host = cfg.listenAddress;
        inherit (cfg) port;
      };
    };

    systemd.services.llama-cpp = {
      # sops-install-secrets runs as a unit (see modules/system/sops.nix),
      # so the env file is orderable. Without this edge the first start
      # after a switch can read a not-yet-rendered path and come up with
      # no API key at all — which llama-server treats as "auth disabled",
      # a silent open door rather than a crash.
      after = [ "sops-install-secrets.service" ];
      requires = [ "sops-install-secrets.service" ];

      serviceConfig = {
        # nixpkgs 26.11 replaced `extraFlags` and `modelsPreset` with a
        # freeform `settings` attrset rendered in sorted key order. That
        # cannot carry `myLlamaCpp.extraFlags`: raw argv tokens that must
        # come last so they override the flags built here. So this module
        # keeps owning the command line, the same argv the 26.05 module
        # rendered, and upstream contributes only the hardening around it.
        ExecStart = lib.mkForce (
          lib.escapeShellArgs (
            [
              (lib.getExe' config.services.llama-cpp.package "llama-server")
              "--host"
              cfg.listenAddress
              "--port"
              (toString cfg.port)
              "--models-preset"
              "${preset}"
            ]
            # The common renderer pins one resident model and idle sleep
            # (README.md).
            ++ rendered.routerFlags
            ++ [
              # Turns on each *child's* /metrics endpoint (#553). The router
              # itself has no metrics of its own — its `/metrics` is a proxy
              # that routes by `?model=` — so the flag is only useful for
              # what it does on the way down: llama.cpp merges the router's
              # argv into every child's preset, and `--metrics` is not one of
              # the reserved options it strips, so each child comes up with
              # `endpoint_metrics` on. Verified at b9190 by rendering the
              # child argv out of `/v1/models`.
              #
              # Costs nothing when unscraped: the endpoint stays behind
              # `--api-key` and the counters are already maintained.
              "--metrics"
            ]
            ++ cfg.extraFlags
          )
        );

        EnvironmentFile = [ config.sops.templates."llama-cpp.env".path ];

        # Keep the downloaded GGUF in the state directory. Upstream
        # points LLAMA_CACHE at CacheDirectory, which invites a
        # multi-GB re-download from anything that prunes caches.
        Environment = lib.mkForce [ "LLAMA_CACHE=${cfg.operator.cacheDirectory}" ];

        # The NVIDIA userspace driver maps writable-then-executable
        # pages when it JITs kernels; upstream's MemoryDenyWriteExecute
        # kills a CUDA build on the first cuModuleLoad.
        MemoryDenyWriteExecute = lib.mkForce false;
      };
    };

    # Scoped by source address rather than `services.llama-cpp.openFirewall`,
    # which opens the port to everything that can route to the host.
    # iptables rather than nftables rules because the fleet is still on
    # the iptables backend (`networking.nftables.enable = false`), which
    # is what `extraInputRules` would need. IPv4-only: the LAN this
    # serves is v4 and the allowlist is written as v4 addresses.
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
