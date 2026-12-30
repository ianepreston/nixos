# Coding sandbox - a disposable Lima VM for an individual worktree.
#
# The guest is intentionally Ubuntu + standalone Home Manager, rather than
# NixOS: it builds its Linux closure natively, so the Darwin host never needs
# an aarch64-linux builder.  The launcher is deliberately host-side runtime
# configuration; a work item should not require a Darwin or NixOS rebuild just
# to pick a VM or a network policy.
#
# One launcher serves both host OSes.  Apple Silicon macOS runs an aarch64
# guest under Virtualization.framework (VZ); a Linux workstation runs a guest
# of its own CPU architecture under QEMU/KVM.  The guest always matches the
# host CPU, so nothing is emulated and the guest builds its own closure. A
# Linux host can also build the guest's platform bundles itself, so it seeds
# them into a new guest's store rather than having every VM build them.
{ inputs, hostSpecs, ... }:
let
  # Every host's metadata (modules/flake/host-specs.nix); the Home Manager
  # module below receives only its own host's `hostSpec`.
  allHostSpecs = hostSpecs;
  # The guest flake's inputs are this flake's locked revisions, so a
  # workstation revision identifies the guest's tool bytes. A lock bump
  # reaches new VMs only; an existing VM keeps what it was built from.
  pin = name: {
    inherit (inputs.${name}) rev narHash;
  };
  guestPins = {
    nixpkgs = pin "nixpkgs";
    nixpkgs-unstable = pin "nixpkgs-unstable";
    home-manager = pin "home-manager";
    omnigent = pin "omnigent";
  };
  # A literal attrset in the rendered flake: flake inputs cannot be computed.
  githubInput = owner: repo: name: extra: ''
    {
          type = "github";
          owner = "${owner}";
          repo = "${repo}";
          rev = "${guestPins.${name}.rev}";
          narHash = "${guestPins.${name}.narHash}";
          ${extra}
        }'';
  bundleDir = ./_coding-sandbox/bundles;
  bundleNames =
    let
      inherit (inputs.nixpkgs) lib;
      isBundle = name: type: type == "regular" && lib.hasSuffix ".nix" name;
    in
    map (lib.removeSuffix ".nix") (
      builtins.attrNames (lib.filterAttrs isBundle (builtins.readDir bundleDir))
    );
  # The guest's package sets for one Linux system. The workstation evaluates
  # them only to name store paths; the guest flake imports the same file to
  # build them.
  guestSets =
    system:
    import ./_coding-sandbox/guest-pkgs.nix {
      inherit (inputs) nixpkgs nixpkgs-unstable;
      inherit system;
    };
  importBundle =
    sets: name:
    import (bundleDir + "/${name}.nix") {
      inherit (sets) pkgs pkgsUnstable;
      inherit (inputs.nixpkgs) lib;
    };
in
{
  # Each bundle's fixed-output sources (an optional `sources` attribute), so
  # a `# regen-hash:` marker in a bundle names a flake attribute that
  # scripts/regen-fetch-hashes.sh can build. A fixed-output path depends only
  # on its name and hash, so one builder regenerates every guest system's.
  perSystem =
    { system, lib, ... }:
    {
      legacyPackages = {
        coding-sandbox-bundle-sources = lib.genAttrs bundleNames (
          name: (importBundle (guestSets system) name).sources or { }
        );
      }
      # Every bundle's packages for a Linux guest. CI builds this on hpp-1, so
      # a NixOS workstation seeding a new guest (coding-sandbox.sh) substitutes
      # them from hpp-1's cache instead of building them. Each entry is the
      # guest flake's own `sandboxBundles.<name>` farm, so the paths are the
      # guest's: both evaluate guest-pkgs.nix at the same lock.
      // lib.optionalAttrs (lib.hasSuffix "-linux" system) {
        coding-sandbox-guest-packages =
          let
            sets = guestSets system;
            omnigentHost = inputs.omnigent.packages.${system}.omnigent-host.override {
              harnessPackages = [ ];
              extraPackages = [ ];
            };
          in
          sets.pkgs.linkFarm "coding-sandbox-guest-packages" (
            [
              {
                name = "omnigent-host";
                path = omnigentHost;
              }
            ]
            ++ map (name: {
              inherit name;
              path = sets.pkgs.linkFarmFromDrvs "coding-sandbox-bundle-${name}" (importBundle sets name).packages;
            }) bundleNames
          );
      };
    };

  flake.modules.homeManager.coding-sandbox =
    {
      config,
      lib,
      pkgs,
      hostSpec,
      ...
    }@args:
    let
      inherit (pkgs.stdenv) hostPlatform;
      # Lima's architecture names (aarch64, x86_64) match the Nix CPU names
      # for every platform this module supports.
      cpu = hostPlatform.parsed.cpu.name;
      guestSystem = "${cpu}-linux";
      # The GitHub App behind [github] session grants (#780). Only a NixOS host's
      # Home Manager has the sops module and an age identity (the same test as
      # vibes.nix): the work Mac has neither yet, so its launcher reports
      # [github] as unavailable.
      githubApp = (args ? osConfig) && !hostSpec.isDarwin;
      githubAppSecret = key: {
        sopsFile = "${inputs.nix-secrets}/sops/coding-sandbox.yaml";
        key = "github_app/${key}";
      };
      # Named session secrets a project may grant with [secrets].grants
      # (#998). This catalog is the whole universe: a worktree selects names
      # only, so it can never point the launcher at another sops key. Each
      # entry names its own sops file and key, and its value reaches the
      # guest only as `env` in a shell/exec session. `domains`
      # are what the secret is for; `sandbox plan` reports whether the
      # project's network policy grants them, and grants nothing itself.
      # The same sops test as the GitHub App gates them: on the work Mac
      # every entry reports unavailable.
      sessionSecrets = {
        llm = {
          description = "LLM gateway API key for the fleet's LLM endpoints";
          env = "LLAMA_API_KEY";
          # A sandbox-only key beside the primary one: amos1's llama-server
          # accepts it itself (modules/system/_llama-cpp/nixos.nix), and the
          # `llm-terra` route checks it for terra's Basalt, which takes one
          # key (modules/apps/llm-gateway.nix). llm.yaml, not
          # coding-sandbox.yaml, because the serving hosts must read it too
          # and coding-sandbox.yaml (the GitHub App key) excludes servers.
          sopsFile = "llm.yaml";
          key = "llm/sandbox_api_key";
          # Every route of the workstation gateway
          # (flake.lib.workstationLlmGateway): the front doors the
          # workstations' agents use (vibes.nix).
          domains = lib.mapAttrsToList (_: route: route.host) inputs.self.lib.workstationLlmGateway.routes;
        };
        opencode = {
          description = "OpenCode Go API key for pi's and OpenCode's built-in opencode-go provider";
          # Both agents read this variable natively, so the guest's agent
          # bundles need no provider config. A sandbox-only key, separate
          # from the workstations' one in llm.yaml, so it can be revoked
          # alone if guest code leaks it.
          env = "OPENCODE_API_KEY";
          sopsFile = "coding-sandbox.yaml";
          key = "opencode-go/api_key";
          domains = [ "opencode.ai" ];
        };
      };
      sessionSecretName = name: "coding-sandbox/session_secrets/${name}";
      secretCatalog = pkgs.writeText "coding-sandbox-secrets.json" (
        builtins.toJSON (
          lib.mapAttrs (
            name: secret:
            removeAttrs secret [
              "sopsFile"
              "key"
            ]
            // {
              file = if githubApp then config.sops.secrets.${sessionSecretName name}.path else null;
            }
          ) sessionSecrets
        )
      );
      # SSH observation targets a project may grant with [ssh].grants
      # (#782). Each is a target host's own published manifest
      # (modules/system/sandbox-observe.nix): a host opts in by setting
      # hostSpec.sandboxObserveHostKey, and nothing else names a target.
      # Only a host that holds the CA signer (the same sops test as the
      # GitHub App) offers any: the work Mac's launcher has an empty catalog.
      sshTargets = lib.optionalAttrs githubApp (
        lib.listToAttrs (
          map (
            spec:
            let
              manifest = inputs.self.nixosConfigurations.${spec.hostName}.config.mySandboxObserve.manifest;
            in
            lib.nameValuePair manifest.name manifest
          ) (lib.filter (spec: spec.sandboxObserveHostKey != null) (lib.attrValues allHostSpecs))
        )
      );
      sshCatalog = pkgs.writeText "coding-sandbox-ssh-targets.json" (builtins.toJSON sshTargets);
      vm =
        if hostPlatform.isDarwin then
          {
            type = "vz";
            mountType = "virtiofs";
            description = "Apple Virtualization (VZ)";
          }
        else
          {
            type = "qemu";
            # 9p needs nothing beyond the QEMU that nixpkgs' limactl wrapper
            # already puts on PATH; virtiofs under QEMU would add a host-side
            # virtiofsd daemon to the boundary.
            mountType = "9p";
            description = "QEMU/KVM";
          };
      # The workstation's own activation builds nothing Linux: each bundle's
      # store paths lose their string context before they reach the launcher.
      # A NixOS launcher builds the selected bundles only when it creates a
      # VM, from the guest flake's `sandboxBundles` output.
      guestBundle = importBundle (guestSets guestSystem);
      guestOmnigentHost = inputs.omnigent.packages.${guestSystem}.omnigent-host.override {
        harnessPackages = [ ];
        extraPackages = [ ];
      };
      # The trusted catalog a project selects from by name. Each bundle's
      # source digest is policy (changing it requires recreating a VM); its
      # store paths follow the lock and are displayed and verified, not
      # compared. The Omnigent host package follows the pinned input the same
      # way; its fetch hosts are declared here for restricted-mode checks.
      bundleCatalog = pkgs.writeText "coding-sandbox-bundles.json" (
        builtins.toJSON {
          pins = guestPins;
          omnigent = {
            description = "Omnigent host; runs agent sessions for the server from inside the guest";
            fetch_domains = [
              "registry.npmjs.org"
              "files.pythonhosted.org"
            ];
            packages = [
              {
                name = lib.getName guestOmnigentHost;
                version = lib.getVersion guestOmnigentHost;
                path = builtins.unsafeDiscardStringContext guestOmnigentHost.outPath;
              }
            ];
          };
          bundles = lib.genAttrs bundleNames (
            name:
            let
              source = bundleDir + "/${name}.nix";
              bundle = guestBundle name;
            in
            {
              inherit (bundle) description commands;
              fetch_domains = bundle.fetchDomains;
              digest = "sha256:${builtins.hashFile "sha256" source}";
              packages = map (package: {
                name = lib.getName package;
                version = lib.getVersion package;
                path = builtins.unsafeDiscardStringContext package.outPath;
              }) bundle.packages;
            }
          );
        }
      );
      # The guest profile stays small and fixed. It contains no
      # coding agent, model endpoint, or model credential: work demos often
      # need a separately installed agent pointed at their own AI gateway.
      # Project tools are supplied by a declared project's devShell when one
      # is mounted, platform bundles, or portable project modules. A sandbox
      # may also deliberately have no host mounts, so this source remains
      # separate from project code and cannot be altered by an untrusted
      # checkout.
      guestFlake = pkgs.writeText "flake.nix" ''
        {
          description = "Coding sandbox guest profile";

          inputs = {
            nixpkgs = ${githubInput "NixOS" "nixpkgs" "nixpkgs" ""};
            nixpkgs-unstable = ${githubInput "NixOS" "nixpkgs" "nixpkgs-unstable" ""};
            home-manager = ${
              githubInput "nix-community" "home-manager" "home-manager" ''inputs.nixpkgs.follows = "nixpkgs";''
            };
            omnigent = ${
              githubInput "ianepreston" "omnigent-nix" "omnigent"
                ''inputs.nixpkgs.follows = "nixpkgs-unstable"; inputs.home-manager.follows = "home-manager";''
            };
          };

          outputs = { nixpkgs, nixpkgs-unstable, home-manager, omnigent, ... }:
            let
              system = "${guestSystem}";
              inherit (nixpkgs) lib;
              sets = import ./guest-pkgs.nix { inherit nixpkgs nixpkgs-unstable system; };
              # `coding-sandbox.sh` writes the names the host policy
              # validated against this same catalog.
              selected = builtins.fromJSON (builtins.readFile ./sandbox-bundles.json);
              bundle = name: import (./bundles + "/''${name}.nix") {
                inherit (sets) pkgs pkgsUnstable;
                inherit lib;
              };
              agentBundles = builtins.filter (name: lib.hasPrefix "agent-" name) selected;
              agentPackages = lib.concatMap (name: (bundle name).packages) agentBundles;
              omnigentHost = omnigent.packages.''${system}.omnigent-host;
              omnigentPython = omnigentHost.passthru.pythonEnv;
              systemdEnvironment = import ./systemd-env.nix { inherit lib; };
              # `coding-sandbox.sh` writes this module data only for a project
              # with [omnigent]; existing profiles without it stay unchanged.
              omnigentData =
                if builtins.pathExists ./sandbox-omnigent.json
                then builtins.fromJSON (builtins.readFile ./sandbox-omnigent.json)
                else null;
            in
            {
              # Activation uses this flake's own pinned Home Manager rather
              # than resolving a release branch at first boot.
              packages.''${system}.home-manager = home-manager.packages.''${system}.home-manager;

              # One buildable output per catalog bundle, so a NixOS
              # workstation can realise exactly this flake's bundle paths
              # before the guest boots and seed them into its store.
              # CI builds the same farms (coding-sandbox-guest-packages).
              sandboxBundles = lib.genAttrs [ ${
                lib.concatMapStringsSep " " (name: ''"${name}"'') bundleNames
              } ] (name: sets.pkgs.linkFarmFromDrvs "coding-sandbox-bundle-''${name}" (bundle name).packages);

              # The base host package closure (Omnigent's Python runtime and
              # web assets) can be seeded like the bundles; the guest still
              # builds the small PATH wrapper around the selected harnesses.
              sandboxOmnigentHost = omnigentHost.override {
                harnessPackages = [ ];
                extraPackages = [ ];
              };

              homeConfigurations.agent = home-manager.lib.homeManagerConfiguration {
                inherit (sets) pkgs;
                modules = [
                  {
                    home = {
                      username = "agent";
                      homeDirectory = "/home/agent";
                      stateVersion = "26.05";
                      packages = with sets.pkgs; [
                        bashInteractive
                        coreutils
                        curl
                        gh
                        git
                        jq
                      ];
                    };

                    programs = {
                      direnv = {
                        enable = true;
                        nix-direnv.enable = true;
                      };
                    };
                  }
                  { home.packages = lib.concatMap (name: (bundle name).packages) selected; }
                  # `coding-sandbox.sh` creates this ordinary Home Manager
                  # module from the reviewed per-worktree profile before the
                  # guest evaluates the flake. It imports only guest paths that
                  # the host policy resolved beneath declared mounts.
                  ./sandbox-profile.nix
                ] ++ lib.optionals (omnigentData != null) [
                  omnigent.homeManagerModules.omnigent
                  {
                    programs.omnigent.host = {
                      enable = true;
                      serverUrl = omnigentData.server_url;
                      autoStart = true;
                      harnesses = {
                        codex.enable = false;
                        claude-code.enable = false;
                        opencode.enable = false;
                        goose.enable = false;
                      };
                      extraPackages = agentPackages;
                    };
                    systemd.user.services.omnigent-host = {
                      # The unit is started explicitly after each boot's
                      # provisioning and network narrowing, never by
                      # default.target while lingering.
                      Install.WantedBy = lib.mkForce [ ];
                      Service = {
                        Environment = lib.mapAttrsToList systemdEnvironment (
                          omnigentData.environment // {
                            OMNIGENT_HOST_ID = omnigentData.host_id;
                            OMNIGENT_HOST_NAME = omnigentData.host_name;
                            OMNIGENT_RUNNER_ENV_PASSTHROUGH = lib.concatStringsSep "," omnigentData.runner_env_passthrough;
                          }
                        );
                        ExecStartPre = [
                        (lib.escapeShellArgs [
                          "''${omnigentPython}/bin/python3"
                          "''${./omnigent-identity-check.py}"
                          omnigentData.server_url
                          omnigentData.account
                        ])
                        ];
                      };
                    };
                  }
                ];
              };
            };
        }
      '';
      # A real directory, not symlinks: Lima mounts it into the guest, where
      # the workstation's store paths do not exist.
      guestProfile = pkgs.runCommand "coding-sandbox-guest-profile" { } ''
        mkdir -p "$out/bundles"
        cp ${guestFlake} "$out/flake.nix"
        cp ${./_coding-sandbox/guest-pkgs.nix} "$out/guest-pkgs.nix"
        cp ${./_coding-sandbox/omnigent-identity-check.py} "$out/omnigent-identity-check.py"
        cp ${./_coding-sandbox/systemd-env.nix} "$out/systemd-env.nix"
        cp ${bundleDir}/*.nix "$out/bundles/"
      '';

      launcher = pkgs.writeShellApplication {
        name = "sandbox";
        runtimeInputs = with pkgs; [
          coreutils
          curl
          git
          gawk
          gnugrep
          gnused
          jq
          lima
          openssh
          openssl
          python3
        ];
        text = ''
          export SANDBOX_GUEST_PROFILE=${guestProfile}
          export SANDBOX_POLICY_HELPER=${./coding-sandbox-policy.py}
          export SANDBOX_BUNDLE_CATALOG=${bundleCatalog}
          export SANDBOX_SECRET_CATALOG=${secretCatalog}
          export SANDBOX_SSH_CATALOG=${sshCatalog}
          export SANDBOX_VM_TYPE=${vm.type}
          export SANDBOX_VM_ARCH=${cpu}
          export SANDBOX_VM_MOUNT_TYPE=${vm.mountType}
          export SANDBOX_VM_DESCRIPTION=${lib.escapeShellArg vm.description}
          ${lib.optionalString githubApp ''
            export SANDBOX_GITHUB_APP_ID_FILE=${
              lib.escapeShellArg config.sops.secrets."coding-sandbox/github_app_id".path
            }
            export SANDBOX_GITHUB_APP_KEY_FILE=${
              lib.escapeShellArg config.sops.secrets."coding-sandbox/github_app_private_key".path
            }
            export SANDBOX_SSH_CA_KEY_FILE=${
              lib.escapeShellArg config.sops.secrets."coding-sandbox/ssh_user_ca".path
            }
          ''}
          ${builtins.readFile ./coding-sandbox.sh}
        '';
      };
    in
    {
      imports = lib.optional githubApp {
        sops.secrets = {
          "coding-sandbox/github_app_id" = githubAppSecret "app_id";
          "coding-sandbox/github_app_private_key" = githubAppSecret "private_key";
          # The sandbox SSH user CA (#782); its public half is
          # modules/system/_sandbox-observe/user-ca.pub on target hosts.
          "coding-sandbox/ssh_user_ca" = {
            sopsFile = "${inputs.nix-secrets}/sops/coding-sandbox.yaml";
            key = "ssh_user_ca/private_key";
          };
        }
        // lib.mapAttrs' (
          name: secret:
          lib.nameValuePair (sessionSecretName name) {
            sopsFile = "${inputs.nix-secrets}/sops/${secret.sopsFile}";
            inherit (secret) key;
          }
        ) sessionSecrets;
      };

      home.packages = [
        pkgs.lima
        launcher
      ];
    };
}
