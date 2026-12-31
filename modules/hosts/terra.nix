# Terra - AMD desktop workstation
{
  inputs,
  hostSpecs,
  config,
  ...
}:
{
  flake.nixosConfigurations.terra = config.flake.lib.mkNixosHost {
    inherit inputs;
    hostSpec = hostSpecs.terra;
    extraModules = [
      ./_terra-hardware.nix
      inputs.hardware.nixosModules.common-cpu-amd
      inputs.disko.nixosModules.disko
      ./_terra-disks.nix
    ]
    ++ (with inputs.self.modules.nixos; [
      workstation
      gnome
      docker
      flatpak
      gaming
      keyd
      basalt
      claude-usage
      moonshine
      nix-cache-client
      nvidia-rtx5080
      printing
      rgb
      smbclient
      quickemu
      xreal-headset
      zsa-keeb
    ])
    ++ [
      {
        home-manager.sharedModules = with inputs.self.modules.homeManager; [
          vibes
          # Authoring workstation: `sops` CLI operator identity (#504).
          sops-operator
          coding-sandbox
          # Read-only server inspection aliases and their dedicated key (#1583).
          agent-observe-client
          adb
          calibre
          freecad
          mesh-tools
          obsidian
          # Vault search (keyword + semantic) for the shell and agent
          # sessions; the vault itself is Obsidian-owned (#1044).
          qmd
          # Desktop client; the host half is enabled for the primary user
          # below (programs.omnigent.host).
          omnigent
          # Read-only Paperless search for those agent sessions (#1045).
          paperless-lookup
          # Vault-scoped MCP servers (Wealthfolio read-only) for sessions
          # started in the vault; see docs/runbooks/vault-scoped-mcp.md.
          agent-mcp
          # orca-slicer — code kept but dormant; printing through bambuddy is
          # blocked upstream (see #298). Re-add when fixed.
          browser
          ssh-homelan
          wealthsimple-convert
        ];

        boot = {
          loader = {
            systemd-boot.enable = true;
            efi.canTouchEfiVariables = true;
          };
        };

        networking = {
          networkmanager.enable = true;
        };

        # Local LLM inference on the RTX 5080. terra has no caddy/authentik
        # of its own (workstation profile), so HTTPS + SSO come from a
        # `llm-terra` route the servers' LLM gateway generates and proxies
        # here over the LAN — see modules/apps/llm-gateway.nix. Both hpp-1
        # (dev) and amos1 (prod) list terra in `myLlmGateway.backends`. Those routes resolve
        # `terra.ipreston.net`, which is a DHCP-registered name: terra needs
        # a DHCP reservation on the router or the address (and the route
        # with it) drifts on lease renewal.
        #
        # Basalt loads one model at a time and restarts its engine to swap.
        # Qwen4 keeps ~19 GB of experts in pinned RAM that games cannot reclaim.
        # Idle unloading releases that RAM and VRAM after five minutes; lazy
        # loading leaves them free at boot. Packs download via basalt-packs.service
        # into /var/lib/basalt/packs before basalt.service starts.
        myBasalt = {
          enable = true;
          cudaCapability = "12.0"; # RTX 5080, Blackwell / sm_120
          idleUnloadSeconds = 300;

          models = {
            # One entry for text and code avoids restarting between those roles.
            #
            # NVFP4 experts and int8 dense weights (32.0 GiB). The engine
            # places as many experts on the card as fit beside the KV
            # cache and keeps the rest in pinned RAM, hottest first by the
            # shipped profile. The 11 GiB n-gram table is read from the
            # SSD (`ple-io direct`, the default); `ram` would lock it too.
            Qwen4-35B-A3B-NVFP4 = {
              architecture = "qwen4exp";
              hfRepo = "jesdga/Qwen4-35B-A3B-Basalt";
              revision = "4fb875b2d5464e9e0db9071a43d78f9786720b03";
              sha256 = "09bc931b1a7b8e2544fcc2b9d8c567f72e778fd4b4cbad0d7c21f7a74e3d07c0";
              size = 34384266513;
              aliases = [
                "text"
                "code"
              ];
              maxContext = 131072;
              kv = "int8";
            };

            # Vision uses Gemma: Qwen4 scores lower on the paperless-ocr fixtures.
            # Thinking stays on for OCR accuracy; these are background jobs.
            # Its 280-token image cap still covers the handwriting fixtures.
            # Loaded: 10.6 GiB VRAM, 5.4 GiB RAM; image-reading peak 14.1 GiB VRAM.
            Gemma-4-26B-A4B-it-NVFP4-F8 = {
              architecture = "gemma4";
              hfRepo = "jesdga/Gemma-4-Basalt";
              revision = "aec7c37c4ed2c0066d56d8597aa064f0114c81e6";
              sha256 = "47b5c5a4fcabee663544a4a6b1f7551bfe780b4925b02b6f1cd0ff5ae8e2db9d";
              size = 18425226881;
              aliases = [ "vision" ];
              maxContext = 131072;
              kv = "fp8";
              vision = true;
            };
          };

          # Shared evaluation contract for task llm:radar and task llm:gate.
          evaluation = {
            residentBudgetMiB = 15360;
            targets = {
              text.role = "generalist";
              code.role = "coding";
              vision = {
                role = "vision";
                modalities = [
                  "text"
                  "image"
                ];
              };
            };
          };

          # Bound on the LAN so the servers can reach it, but only they
          # get through the firewall; every other client goes via one of
          # their HTTPS routes. Addresses come from the hostSpecs so the
          # allowlist can't drift from the servers' pinned IPs.
          listenAddress = "0.0.0.0";
          allowedClients = [
            hostSpecs.amos1.serverLanIp
            hostSpecs.hpp-1.serverLanIp
          ];
        };

        # Agents run with the primary user's files, network and credentials,
        # so enable the host for that user only. The control plane is on amos1.
        # The URL follows modules/apps/omnigent.nix's vhost convention; update
        # both if it changes. `myServiceEndpoints` is host-local, and reading
        # amos1's configuration from here would join the two hosts'
        # evaluations, so a remote URL needs a fleet-level contract
        # (docs/agents/architecture.md, checklist item 2). The one that exists,
        # `flake.lib.inferenceFleet`, carries inference backends only; none
        # covers other services yet.
        #
        # First run requires `omnigent login --server https://omnigent.amos.ipreston.net`
        # on terra. The token/host_id persist in ~/.omnigent; the unit retries
        # until login succeeds.
        #
        # Omnigent starts each harness by looking up its CLI (`pi`, `opencode`,
        # `claude`, ...) on the host's PATH, so a harness needs no upstream
        # toggle: the toggles only prepend a package from this HM `pkgs` (stable
        # nixpkgs) and upstream has none for pi. extraPackages prepends
        # myVibes.agentPackages instead, so sessions run the same harness
        # versions as interactive use and read the same ~/.pi/agent and
        # ~/.config/opencode configs. QMD comes from myQmd.packages. Agent
        # terminal sessions resolve other tools through the HM profile on the
        # user manager's PATH.
        #
        # Omnigent accepts opencode only inside the version range its
        # opencode_native client pins (OPENCODE_MIN_VERSION up to
        # OPENCODE_MAX_VERSION_EXCLUSIVE) and reports anything else as
        # `version-too-low`. The vibes opencode is newer than that range, so the
        # host unit sets OMNIGENT_OPENCODE_SKIP_VERSION_CHECK to start it anyway.
        # The host checks the range for readiness, and each session's runner
        # checks it again before launching `opencode serve`. Runners inherit
        # only an allowlisted environment, so OMNIGENT_RUNNER_ENV_PASSTHROUGH
        # (comma-separated names) forwards the variable to them. Whether
        # Omnigent's client speaks that opencode's server protocol is unverified
        # until a live session completes a task. Drop both variables once the
        # omnigent input's range admits the vibes opencode. The upstream module
        # has no host environment option, so this extends the unit it defines
        # (omnigent-host); list entries merge with upstream's.
        home-manager.users.${hostSpecs.terra.username} =
          { config, ... }:
          let
            wealthfolioMcpTokenPath = "${config.xdg.configHome}/sops-nix/secrets/wealthfolio-mcp-api-token";
          in
          {
            # The read-only Wealthfolio PAT goes in terra's nix-secrets file
            # as `wealthfolio-mcp/api_token`; never in the store or vault.
            # The key must be published and pinned before this declaration
            # merges: sops-nix aborts the whole terra secret manifest on a
            # missing key, breaking all HM secrets and terra's auto-upgrade.
            sops.secrets."wealthfolio-mcp/api_token".path = wealthfolioMcpTokenPath;

            myAgentMcp.servers.wealthfolio = {
              url = "https://wealthfolio.${hostSpecs.amos1.serverDomain}/mcp";
              description = "Read-only Wealthfolio portfolio: accounts, holdings, valuations, performance, activities, income, goals, health, spending and budgets.";
              auth.bearerTokenFile = wealthfolioMcpTokenPath;
              # Direct so a small router model can call the read tools
              # without writing a codemode script; the PAT is read-only.
              pi.exposure = "direct";
            };

            programs.omnigent.host = {
              enable = true;
              serverUrl = "https://omnigent.${hostSpecs.amos1.serverDomain}";
              autoStart = true;
              harnesses = {
                codex.enable = false;
                claude-code.enable = false;
                opencode.enable = false;
              };
              extraPackages =
                builtins.attrValues config.myVibes.agentPackages ++ builtins.attrValues config.myQmd.packages;
            };
            systemd.user.services.omnigent-host.Service.Environment = [
              "OMNIGENT_OPENCODE_SKIP_VERSION_CHECK=1"
              "OMNIGENT_RUNNER_ENV_PASSTHROUGH=OMNIGENT_OPENCODE_SKIP_VERSION_CHECK"
            ];
          };

        system.stateVersion = "25.05";
      }
    ];
  };
}
