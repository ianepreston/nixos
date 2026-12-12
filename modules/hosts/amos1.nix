# amos1 - Prod server
{
  inputs,
  hostSpecs,
  config,
  ...
}:
{
  # networking.hostName is single-sourced from hostSpec by mkNixosHost.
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
      # Fronts terra's Basalt server with TLS + authentik; no inference of
      # its own (see modules/apps/llm-terra.nix).
      llm-terra
      # amos1's *own* llama-server: the daemon plus its route.
      llama-cpp
      llm
      # Substitute CI-built paths from hpp-1's store (#936).
      nix-cache-client
    ])
    ++ [
      (
        { config, ... }:
        {
          home-manager.sharedModules = with inputs.self.modules.homeManager; [
            ssh-homelan
          ];
          boot = {
            loader = {
              systemd-boot.enable = true;
              efi.canTouchEfiVariables = true;
            };

            # Fan RPM and motherboard temperatures (#637). Until this,
            # the only hwmon devices here were `nvme`, `k10temp` and the
            # sensor-less `asus` node registered by asus_wmi, so there
            # was no fan data at all — which is what stops #636's heat
            # rules from telling a slowing fan apart from a busy
            # Jellyfin.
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
            # fork that does carry IT8665E. It lands on the same
            # modules-tree path as the in-tree driver and so replaces
            # it.
            #
            # No `acpi_enforce_resources=lax`, despite that being the
            # stock ASUS advice: the DSDT declares the hwmon window
            # (0x290-0x29f) only in the PNP0C02 motherboard-resources
            # _CRS, never as an OperationRegion, so
            # acpi_check_resource_conflict() has nothing to refuse and
            # the driver's `ignore_resource_conflict=1` escape hatch
            # stays unset. That also means no kernel command line
            # change and no reboot to pick this up.
            #
            # Loaded explicitly because the driver's DMI autoload table
            # lists PRIME B350-PLUS, not this board; detection itself is
            # by chip ID, so the missing alias is the only gap.
            extraModulePackages = [ config.boot.kernelPackages.it87 ];
            kernelModules = [ "it87" ];
          };

          networking = {
            networkmanager.enable = true;
          };

          # NetworkManager keeps its DHCP leases and the secret_key behind
          # stable-privacy IPv6 addresses in /var/lib/NetworkManager, which is
          # not preserved; see myAppStateAudit in modules/system/app-state.nix.
          # Gated on the evaluated unit, as the audit sees it, so turning
          # NetworkManager.service off does not leave a stale exemption.
          imports = [
            (
              { config, lib, ... }:
              {
                myAppStateAudit.exemptions.networkmanager =
                  lib.mkIf (config.systemd.services.NetworkManager.enable or false)
                    {
                      unit = "NetworkManager.service";
                      directories = [ "/var/lib/NetworkManager" ];
                      disposition = "pending";
                      reason = "Unreviewed since the #1024 StateDirectory audit found it; preserve it with `myAppState` or re-declare it `disposable` with the reason.";
                    };
              }
            )
          ];

          # Always-on local inference on the RTX 3070. Complements terra's
          # larger model, which is only reachable when that desktop is on.
          #
          # One model behind two aliases (#1246): llama.cpp's router (#519),
          # which terra also ran until #1232 moved it to Basalt (an RTX 3070
          # is not a card Basalt builds for) — see
          # modules/system/_llama-cpp/README.md for the mechanism. amos1 is
          # the always-on host, so its single model choice is what
          # constrains the fleet whenever terra is powered off. Qwen3.5-9B
          # serves both `text` and `vision`, so `--models-max 1` never
          # evicts one for the other and a text request followed by an
          # image request pays no reload.
          #
          # Until #1246 this was two models, Qwen3-8B and Qwen3-VL-4B, within
          # 110 MiB of each other. Merging them cost the 4B's 6064 MiB
          # for 7186 MiB, but not a cliff between aliases.
          #
          # Vision-capable (#524). `-hf` resolves and downloads the repo's
          # mmproj (the vision projector) alongside the weights with no
          # extra option, and the router reports `input_modalities:
          # ["text","image"]` for that model only. The mtmd path takes
          # **images only**: a `data:application/pdf` URL is rejected with
          # "Invalid url format", so a caller wanting PDF understanding has
          # to rasterize the pages itself.
          #
          # Nothing loads at boot, which matters more here than on terra:
          # the GPU's other job is Jellyfin's NVENC transcoding, and staying
          # cold until a request arrives is strictly better for that budget
          # than the pre-router service's load-at-start. Idle eviction is
          # the mechanism that hands VRAM back mid-day: a child drops from
          # full residency to ~330 MiB after `sleepIdleSeconds` (verified
          # in router mode 2026-09-02, and again 2026-11-20 after #1010:
          # 6199 -> 191 MiB 404 s after one request). From 2026-09-05 the
          # llm-metrics collector's per-minute /metrics read reset the idle
          # clock and nothing ever slept; it now backs off from an idle
          # model (hazard 4 in modules/apps/llm-metrics.nix).
          #
          # VRAM budget (8.0 GB, shared with Jellyfin's NVENC transcoding),
          # measured by the tier-0 gate at 32768 ctx: 7186 MiB resident.
          #   Qwen3.5-9B Q4_K_M weights  ~5.3 GB
          #   mmproj (F16, shipped in the repo) ~0.85 GB
          #   KV cache @ 32768 ctx       ~0.5 GB  (8 full-attention layers
          #                                        x 4 KV heads x 256 dim
          #                                        x 2 x q8_0 = ~16
          #                                        KB/token; the other 24
          #                                        layers are Gated
          #                                        DeltaNet and keep a
          #                                        fixed state instead)
          #   compute buffers + state    the rest
          #
          # Contention numbers stand as measured in #517 with a model
          # resident: 1080p h264_nvenc peaks the card at 6586 MiB, 4K
          # hevc_nvenc at 7730 MiB, both succeeding. Re-checked in #524 with
          # a synthetic 4K cuda-decode -> scale_cuda -> hevc_nvenc pipeline,
          # which peaked at 7179 MiB — lower than Jellyfin's real figure
          # because it skips tone-mapping and subtitle burn-in, so treat
          # #517's 7730 as the number that binds.
          myLlamaCpp = {
            enable = true;
            cudaCapabilities = [ "8.6" ]; # RTX 3070, Ampere / sm_86

            models = {
              # Qwen3.5-9B for both `text` and `vision` (#1246, #1247).
              #
              # text: replaced Qwen3-8B. On the private text fixtures it
              # scored 183.0/218 against 173.7, generated at 63.9 against
              # 47.7 tok/s, and tied 0/10 on the coding tasks.
              #
              # vision: replaced Qwen3-VL-4B. On the `paperless-ocr`
              # fixtures it scored 20.0/23 against 19.0 with thinking off
              # and 20.0/23 with it on, so it reads handwriting at least
              # as well. Its footprint is the cost: 7186 MiB resident at
              # 32768 against the 4B's 6064, leaving about 490 MiB under
              # the 7680 MiB budget. Qwen3-VL-8B was 7374 MiB at only
              # 16384, so the ceiling the old comment here called "set by
              # Jellyfin" now sits higher; the gate reading is the number.
              #
              # One entry means one context size, so `text` is served at
              # 32768 too. That is about 380 MiB over its 16384 reading
              # (6810 MiB), paid only while a text request is resident.
              #
              # Qwen3.5 thinks by default and the old vision model did not.
              # With thinking on the 9B took 50 s per OCR page against 6 s,
              # and one trial used 3671 of the hook's 4096 max_tokens.
              # `chat_template_kwargs.enable_thinking = false` per request
              # turns it off (245 tokens, 6 s). Paperless's handwriting
              # hook sends it. The other `vision` callers (Tandoor,
              # SparkyFitness) do not, and `text` callers think, which the
              # text eval measured as it is. The module has no per-model
              # server default for it, so that stays an app-side lever.
              #
              # Paperless's handwriting hook calls the `vision` alias from
              # both servers (modules/apps/paperless-ngx.nix, #986), so a
              # change here should be checked against the `paperless-ocr`
              # fixtures.
              #
              # The 4B's known weakness (a three-field ingredient schema
              # duplicating the food name into `unit`) has no fixture here,
              # so it was not re-measured on the 9B.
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

            # The whole card, not a Jellyfin-safe share (was 6200 until
            # #986). 8192 MiB less the 352 the driver reserves leaves 7840
            # for processes; 7680 keeps a sliver for compute-buffer spikes
            # the gate's post-request reading can miss. Jellyfin gave up its
            # share because it barely uses the GPU: over 2026-11-05..20, 66
            # of 67 playback sessions copied the video stream, one used
            # NVENC, and NVDEC ran 201 minutes, all thumbnail extraction. A
            # rare transcode that lands while a model is resident may fail.
            # sleepIdleSeconds below hands the card back once a model goes
            # idle (until #1010 the llm-metrics scrape kept it awake). The
            # "set by Jellyfin" ceilings in the model comments above predate
            # this and are open for re-evaluation.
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

            # Off the 8080 default: the daemon was moved here when another
            # service on this host held 8080, and #714 deliberately left it
            # rather than churn a working endpoint for a cosmetic default.
            # Loopback-only: caddy is the sole client, so no allowedClients
            # and no firewall hole.
            port = 8091;
            # The GPU has a second job here, and handing VRAM back to
            # transcoding promptly matters more than avoiding an occasional
            # model reload.
            sleepIdleSeconds = 300;
          };

          # The players' Valheim server. A PlayFab join code resolves to
          # `<public-ip>:<port>`, so every Valheim host behind this NAT
          # needs its own game port (2026-09-11, #644, #771): amos1 keeps
          # the image's default 2456, hpp-1 is on 2466. Notifications (join
          # code + player join/leave) go to the players' channel from this
          # instance only, since it is the one players actually use.
          #
          # FiresGhettoNetworking is the #671 lever for creature desync in
          # multiplayer fights: server-side only, so vanilla and console
          # clients need nothing. Promoted on reasoning, ahead of a
          # multiplayer result on hpp-1 (which runs the same plugin) — see
          # "Packaged plugins" in ../apps/_valheim/README.md for why this
          # one and not BetterNetworking10. Rollback is dropping both
          # lines below. Enabling BepInEx changes the unit, so the switch
          # that lands this restarts the server and rotates the join code.
          myValheim = {
            enable = true;
            crossplay = true;
            gamePort = 2456;
            worldModifiers.raids = "none";
            bepinex = true;
            bepinexPlugins = [ config.myValheim.availablePlugins.firesGhettoNetworking ];
          };

          # bambuddy's Virtual Printer is dormant (blocked upstream — see
          # #298), so bambuddy is not imported (../profiles/server-apps.nix)
          # and this stays commented. Restore both together when re-enabling:
          # add `bambuddy` back to commonApps there, then set the VP here (the
          # address/MAC are amos1's vlan30 DHCP reservation). #689.
          #   myBambuddy.virtualPrinter = {
          #     enable = true;
          #     address = "192.168.30.64";
          #     mac = "3a:3c:3e:21:8f:55";   # router: -> bambuddy-guest
          #   };

          # Omnigent server (control plane for agent sessions), behind
          # authentik OIDC; promoted from hpp-1, which keeps running it as
          # dev. terra connects to this instance as a host. See
          # modules/apps/omnigent.nix.
          myOmnigent.enable = true;

          system.stateVersion = "25.11";
        }
      )
    ];
  };
}
