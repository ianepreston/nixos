# Terra - AMD desktop workstation
{
  inputs,
  hostSpecs,
  config,
  ...
}:
{
  # networking.hostName is single-sourced from hostSpec by mkNixosHost.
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
        # `myAuthentik.forwardAuthApps.llm-terra` route on the servers that
        # proxies here over the LAN — see modules/apps/llm-terra.nix. Both
        # hpp-1 (dev) and amos1 (prod) carry it. Those routes resolve
        # `terra.ipreston.net`, which is a DHCP-registered name: terra needs
        # a DHCP reservation on the router or the address (and the route
        # with it) drifts on lease renewal.
        #
        # Basalt, not llama.cpp, since #1232. On this card it runs Qwen4
        # 2.6-3.5x faster than llama.cpp (16,701-token prompt: 21.6k vs
        # 1.7k tok/s prefill; 274 vs 77 tok/s generation with its default
        # drafter, 198 without one) and it serves vision as well as the
        # Qwen3-VL-8B it replaces. Two models, one loaded at a time; the
        # router swaps by restarting its engine (4-9 s from the NVMe).
        #
        # The cost is memory while loaded: Qwen4's experts that don't fit
        # the card sit in ~19 GB of pinned RAM, which a game can't reclaim
        # (a 14 GB stress-ng "game" took MemAvailable to 768 MiB with 12 s
        # of full-pressure stalls). `idleUnloadSeconds` is what makes that
        # acceptable: the engine process exits after five idle minutes and
        # takes all of it along (back to ~215 MiB RSS and 1.4 GiB on the
        # card; the same proxy then ran with no swap and no stalls).
        #
        # Nothing loads at boot (`lazy`). The packs (~52 GB) download once
        # into /var/lib/basalt/packs from basalt-packs.service, which
        # basalt.service waits for.
        myBasalt = {
          enable = true;
          cudaCapability = "12.0"; # RTX 5080, Blackwell / sm_120
          idleUnloadSeconds = 300;

          models = {
            # `text` and `code`, adopted on llama.cpp by #1197 (9/10 on
            # #1199's agentic tasks against Qwen3.8-27B's 7/10; tier-1
            # replay tied gpt-oss-20b, pairwise review 6-0). One entry
            # answering to both names (aliases.patch) means a switch
            # between the roles never restarts the engine.
            #
            # NVFP4 experts and int8 dense weights (32.0 GiB). The engine
            # places as many experts on the card as fit beside the KV
            # cache and keeps the rest in pinned RAM, hottest first by the
            # shipped profile. The 11 GiB n-gram table is read from the
            # SSD (`ple-io direct`, the default); `ram` would lock it too.
            # 262,144 fits as well (265 / 251 tok/s); 131,072 matches what
            # the clients are configured for.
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

            # `vision`: 20.7/23 on the paperless-ocr replay against
            # Qwen3-VL-8B's 21/23 (Qwen4 scored 17/23 on either engine, so
            # it can't take this role). Thinking stays on, the template's
            # default: 10.5 s a document against 2.0 s with it off, for
            # one more check (19.7/23); the callers are background jobs.
            #
            # The image encoder caps a picture at 280 tokens. Gemma 3 lost
            # #524 to a 256-token cap, but this model read both
            # handwritten documents as well as the incumbent.
            #
            # Loaded: 10.6 GiB on the card, 5.4 GiB of RAM, card peak
            # 14.1 GiB while reading images.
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

          # Evaluation-facing contract for `task llm:radar` and
          # `task llm:gate`, as on llama.cpp hosts.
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

        # Omnigent host: terra executes agent work for the prod Omnigent
        # server on amos1. The desktop client comes from the `omnigent` HM
        # aspect above; this turns on the host half for the primary user only
        # (not a sharedModule), because a host runs agents with that user's
        # files, network and credentials.
        #
        # The server URL is built from amos1's hostSpec plus the
        # `omnigent.<serverDomain>` vhost convention of
        # modules/apps/omnigent.nix. There is no cross-host published contract
        # for a server's public URL (`config.services.omnigent.publicUrl` lives
        # in amos1's evaluation, not terra's), so if that vhost name changes,
        # change it here too. This resolves to
        # https://omnigent.amos.ipreston.net.
        #
        # First run needs a one-time interactive login on terra before the
        # unit can connect (a device-code flow against amos1's authentik):
        #   omnigent login --server https://omnigent.amos.ipreston.net
        # The token and host_id land in ~/.omnigent. terra is not impermanent
        # (no preservation; plain btrfs root), so that survives reboots with
        # nothing to declare. Until the login is done the unit fails and
        # retries every 10s (Restart=on-failure).
        #
        # Harnesses: the host runs the same Claude Code, OpenCode and pi that
        # the `vibes` aspect installs for interactive use, taken from its
        # published `myVibes.agentPackages`, so there is one version of each.
        # omnigent-nix's own `harnesses.*` toggles are all off on purpose:
        # they bundle the HM `pkgs` copy (stable nixpkgs), which lags vibes'
        # unstable pins, and they have no pi entry at all. Codex is off because
        # terra doesn't use it (it is omnigent-nix's default). omnigent finds
        # each CLI by name on the host's PATH, which `extraPackages` prefixes.
        #
        # QMD (vault search) goes on the same PATH from its published
        # `myQmd.packages`, next to the harnesses. Agent terminal sessions
        # (tmux under the host) don't inherit that prefix and currently
        # resolve `qmd`, like `claude`, through the HM profile bin, which
        # reaches the user manager's PATH via the desktop session's
        # environment import (#1044 verification).
        home-manager.users.${hostSpecs.terra.username} =
          { config, ... }:
          {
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
          };

        system.stateVersion = "25.05";
      }
    ];
  };
}
