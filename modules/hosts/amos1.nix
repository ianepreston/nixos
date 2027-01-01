# amos1 - Prod server
{
  inputs,
  hostSpecs,
  config,
  ...
}:
{
  flake.nixosConfigurations.amos1 = config.flake.lib.mkNixosHost {
    inherit inputs;
    hostSpec = hostSpecs.amos1;
    extraModules = [
      ./_amos1-hardware.nix
      inputs.disko.nixosModules.disko
      ./_amos1-disks.nix
    ]
    ++ (with inputs.self.modules.nixos; [
      nvidia-server
      nvidia-exporter
      server
      server-apps
      # TLS + authentik front doors for amos1's own llama-server and
      # terra's Basalt server (`myLlmGateway.backends` below).
      llm-gateway
      # amos1's *own* llama-server daemon.
      llama-cpp
      # Substitute CI-built paths from hpp-1's store (#936).
      nix-cache-client
    ])
    ++ [
      (
        { config, lib, ... }:
        {
          home-manager.sharedModules = with inputs.self.modules.homeManager; [
            ssh-homelan
          ];
          boot = {
            loader = {
              systemd-boot.enable = true;
              efi.canTouchEfiVariables = true;
            };

            # Fan RPM and board temperatures distinguish fan failure from load.
            #
            # The board is a ROG STRIX B350-F GAMING and its Super I/O
            # is an ITE IT8665E. Nothing in-tree binds it:
            #   - nct6775 is Nuvoton-only, and this board is ITE: its
            #     ACPI unlock sequence (\_SB.PCI0.SBRG.SIO1.ENFG writes
            #     0x87, 0x01, 0x55, 0x55 to 0x2e) is ITE's, not
            #     Nuvoton's 0x87/0x87.
            #   - the in-tree it87 knows no IT8665E, so it probes and
            #     returns -ENODEV.
            #   - asus-ec-sensors and asus_wmi_sensors each gate on a
            #     DMI board list this board is absent from, and the WMI
            #     methods asus_wmi_sensors calls (RWEC/PWEC/PWEr/PWEt)
            #     are not among the ones this board's \AMW0.WMBD
            #     implements.
            # frankcrawford/it87 — nixpkgs' `it87` — is the maintained
            # fork that does carry IT8665E. Give it priority in the
            # modules tree: it shares a path with the in-tree driver.
            #
            # No `acpi_enforce_resources=lax`, despite that being the
            # stock ASUS advice: the DSDT declares the hwmon window
            # (0x290-0x29f) only in the PNP0C02 motherboard-resources
            # _CRS, never as an OperationRegion, so
            # acpi_check_resource_conflict() has nothing to refuse and
            # the driver's `ignore_resource_conflict=1` escape hatch
            # stays unset.
            #
            # Loaded explicitly because the driver's DMI autoload table
            # lists PRIME B350-PLUS, not this board; detection itself is
            # by chip ID, so the missing alias is the only gap.
            extraModulePackages = [ (lib.hiPrio config.boot.kernelPackages.it87) ];
            kernelModules = [ "it87" ];
          };

          networking = {
            networkmanager.enable = true;
          };

          # One front door per backend: `llm` for this host's own server,
          # `llm-terra` for terra's (modules/apps/llm-gateway.nix).
          myLlmGateway.backends = [
            "amos1"
            "terra"
          ];
          # The fleet's one poller for both, beside prod's LLM dashboard and
          # alerts; hpp-1 fronts terra without polling it.
          myLlmGateway.pollMetrics = [
            "amos1"
            "terra"
          ];

          # Always-on RTX 3070 inference; the fleet's only model while terra is off.
          # One model serves text and vision, so switching aliases never evicts/reloads it.
          # Router and idle-eviction contracts: modules/system/_llama-cpp/README.md.
          #
          # The vision path accepts images only: PDF callers must rasterize pages.
          # Nothing loads until requested; idle eviction returns VRAM to Jellyfin.
          #
          # At 32768 context the model uses 7186 MiB: ~5.3 GB weights,
          # ~0.85 GB F16 projector, ~0.5 GB q8_0 KV cache, plus buffers/state.
          # Only 8 layers use full attention; 24 Gated DeltaNet layers keep fixed
          # state. GPU memory is shared with Jellyfin NVENC transcoding.
          myLlamaCpp = {
            enable = true;
            cudaCapabilities = [ "8.6" ]; # RTX 3070, Ampere / sm_86

            models = {
              # One entry gives text and vision the same 32768 context budget.
              # Thinking defaults on: OCR can take ~50 s/page and approach the
              # 4096-token hook limit. Per-request enable_thinking=false takes
              # ~6 s/page; the Paperless handwriting hook sends it, other callers
              # do not. There is no per-model server default for this flag.
              # Validate vision changes against paperless-ocr fixtures because
              # the handwriting hook calls both servers' vision aliases.
              "unsloth/Qwen3.5-9B-GGUF:Q4_K_M" = {
                aliases = [
                  "text"
                  "vision"
                ];
                ctxSize = 32768;
                cacheTypeK = "q8_0";
                cacheTypeV = "q8_0";
              };
            };

            # 8192 MiB less 352 reserved by the driver leaves 7840 for processes;
            # 7680 leaves a margin for compute spikes missed by post-request gates.
            # This is not a Jellyfin-safe share: a concurrent transcode may fail.
            # Idle eviction returns the card once inference becomes inactive.
            evaluation = {
              residentBudgetMiB = 7680;
              targets = {
                text.role = "generalist";
                vision = {
                  role = "vision";
                  modalities = [
                    "text"
                    "image"
                  ];
                };
              };
            };

            # Keep 8091, not the 8080 default: the endpoint is established, and moving it would be churn for a cosmetic default.
            # Loopback-only: Caddy is the sole client; no firewall hole.
            port = 8091;
            # The GPU has a second job here, and handing VRAM back to
            # transcoding promptly matters more than avoiding an occasional
            # model reload.
            sleepIdleSeconds = 300;
          };

          # Each Valheim host behind this NAT needs a distinct game port; see
          # Endpoint exclusivity in ../apps/valheim.nix. amos1 uses 2456, hpp-1 2466.
          # Notifications go to the players' channel for this instance.
          # FiresGhettoNetworking is server-side, so clients need no mods.
          # Enabling BepInEx restarts the server and rotates its join code.
          # Plugin rationale: Packaged plugins in ../apps/_valheim/README.md.
          myValheim = {
            enable = true;
            crossplay = true;
            gamePort = 2456;
            worldModifiers.raids = "none";
            bepinex = true;
            bepinexPlugins = [ config.myValheim.availablePlugins.firesGhettoNetworking ];
          };

          # Production Omnigent control plane; terra connects as a host.
          myOmnigent.enable = true;

          # Read-only SSH inspection for trusted agent sessions (#1583).
          # `status` still works for every unit; logs and history are withheld
          # for units whose logs carry credentials, client addresses or user
          # content: SSH/proxy/auth, databases/messaging, observability,
          # agent/LLM/native apps and app containers.
          myAgentObserve = {
            enable = true;
            withheldUnits = [
              "alertmanager.service"
              "authentik-ldap.service"
              "authentik-worker.service"
              "authentik.service"
              "basalt.service"
              "bazarr.service"
              "bookorbit-follower.service"
              "caddy.service"
              "flaresolverr.service"
              "gatus.service"
              "grafana.service"
              "home-assistant.service"
              "homepage-dashboard.service"
              "jellyfin.service"
              "komga.service"
              "lidarr.service"
              "llama-cpp.service"
              "lubelogger.service"
              "matterjs-server.service"
              "miniflux.service"
              "mosquitto.service"
              "mysql.service"
              "omnigent.service"
              "paperless-consumer.service"
              "paperless-scheduler.service"
              "paperless-task-queue.service"
              "paperless-web.service"
              "pinchflat.service"
              "podman-actualbudget.service"
              "podman-apprise.service"
              "podman-bindery.service"
              "podman-bookorbit.service"
              "podman-decluttarr.service"
              "podman-hortusfox.service"
              "podman-manyfold.service"
              "podman-mylar3.service"
              "podman-omada.service"
              "podman-profilarr.service"
              "podman-seerr.service"
              "podman-shelfmark.service"
              "podman-valheim.service"
              "postgresql.service"
              "prowlarr.service"
              "radarr.service"
              "sabnzbd.service"
              "sonarr.service"
              "sparkyfitness.service"
              "sshd.service"
              "tandoor-recipes.service"
              "valheim-joincode-notify.service"
              "valheim-joincode-watchdog.service"
              "valheim-player-notify.service"
              "vector.service"
              "victorialogs.service"
              "victoriametrics.service"
              "vmalert-logs.service"
              "vmalert-main.service"
              "wealthfolio.service"
            ];
          };

          system.stateVersion = "25.11";
        }
      )
    ];
  };
}
