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

  inference = import ../_inference/common.nix { inherit lib; };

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
    # The GGUF cache under impermanence (docs/runbooks/local-llm.md): a
    # few GB that Hugging Face hands back on demand, so preserved but kept
    # out of restic, and with nothing in restic there is no `recovery:`
    # dispatcher. `myAppState` is declared only where the server profile
    # imports modules/system/app-state.nix, hence the guard.
    #
    # DynamicUser + StateDirectory, so the real storage is the private
    # path. systemd chowns an existing StateDirectory to the on-disk
    # sentinel (nobody:nogroup 0755) before ExecStart, but only then: a
    # tmpfiles re-setup on a later switch re-applies whatever owner
    # preservation declares, under the running unit. `dynamicUser` declares
    # the sentinel so the two agree (#949).
    (
      { options, ... }:
      {
        config = lib.optionalAttrs (options ? myAppState) {
          myAppState.llama-cpp = lib.mkIf cfg.enable {
            stateDir = "/var/lib/private/llama-cpp";
            dynamicUser = true;
            backup = false;
          };
        };
      }
    )
  ];
  options.myLlamaCpp = {
    allowedClients = inference.allowedClientsOption ''
      Source addresses (iptables `-s` syntax — a bare IPv4 address
      or a CIDR) allowed to reach `port`. Empty (the default) opens
      nothing, which is correct for a loopback-only bind. Prefer
      listing the single reverse-proxy host over a whole subnet: the
      hop is plaintext HTTP and llama-server's own `--api-key` is
      the only thing in front of it.
    '';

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
        type = lib.types.attrsOf inference.targetType;
        default = { };
        description = ''
          Alias-level evaluation roles. The radar derives active context,
          KV types and offload settings, then consumes only evalTargets.
        '';
      };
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
    # Child model processes are not units; their state is collected by
    # llm-metrics. The router itself is a normal service worth monitoring.
    myObservability.monitoredSystemdUnits = [ "llama-cpp" ];
    # At llama-server's default verbosity its journal is load/serve
    # diagnostics (model, slot, timing, auth failures), never prompt
    # text, so a sandbox with this host's observation grant may read it
    # (#782).
    myObservability.sandboxInspectableUnits = [ "llama-cpp.service" ];

    assertions = inference.commonAssertions {
      prefix = "myLlamaCpp";
      inherit (cfg) models;
      evaluationTargets = cfg.evaluation.targets;
      emptyModelsMessage = ''
        myLlamaCpp.models is empty. The router would still serve
        whatever GGUFs happen to be in LLAMA_CACHE, with llama.cpp's
        default context and no GPU offload, so an empty set is a
        silently-degraded service rather than a disabled one.
      '';
    };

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
    # modules/apps/llm-gateway.nix). llm.yaml lists exactly the hosts that
    # read either llama key (#505).
    #
    # The coding sandbox's session secret `llm` (#998) is a second,
    # sandbox-only key, so it can be rotated without touching caddy or
    # the fleet's own clients. llama-server takes a comma-separated key
    # list in LLAMA_API_KEY, and router children inherit the whole list.
    # The primary key stays first: every script that reads this file
    # for its own bearer token takes the first entry. Caddy's injected
    # token comes from its own template (llm-gateway.nix) and stays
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
        # Upstream's freeform `settings` attrset renders in sorted key
        # order, so it cannot carry `myLlamaCpp.extraFlags`: raw argv
        # tokens that must come last so they override the flags built
        # here. So this module owns the command line, and upstream
        # contributes only the hardening around it.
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
        Environment = lib.mkForce [
          "LLAMA_CACHE=${config.myInference.published.operator.cacheDirectory}"
        ];

        # The NVIDIA userspace driver maps writable-then-executable
        # pages when it JITs kernels; upstream's MemoryDenyWriteExecute
        # kills a CUDA build on the first cuModuleLoad.
        MemoryDenyWriteExecute = lib.mkForce false;
      };
    };

    # Scoped by source address rather than `services.llama-cpp.openFirewall`,
    # which opens the port to everything that can route to the host.
    networking.firewall = inference.firewallFor { inherit (cfg) port allowedClients; };
  };
}
