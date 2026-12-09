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
      llama-cpp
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
        # hpp-1 (dev) and amos1 (prod) carry it. Those routes
        # resolves `terra.ipreston.net`, which is a DHCP-registered name:
        # terra needs a DHCP reservation on the router or the address (and
        # the route with it) drifts on lease renewal.
        #
        # Four models, one at a time (#519). llama-server runs as a
        # router and swaps on demand, because no single GGUF that fits
        # this card covers all four jobs: #524 traded 14B-class text
        # quality away to get vision, and there is no vision model above
        # 8B that fits 16.3 GB without offloading experts to system RAM.
        # Router mode buys them all back at the cost of a measured 3-4 s
        # swap (cold page cache included, NVMe).
        #
        # ~49 GB of models against a 16.3 GB card, so `--models-max 1` in
        # modules/system/llama-cpp.nix is load-bearing, not a tuning knob.
        # No two of them fit at once.
        #
        # `text` and `code` are both here on purpose (#518): throughput
        # alone never settled code quality. #1199's agentic sweep did:
        # `code` writes better patches and `text` is far faster, so both
        # stay reachable by name from pi and opencode — see
        # modules/programs/vibes.nix.
        #
        # Nothing is loaded at boot. The first request for a model pays
        # its load; `task llm:models:fetch HOST=terra` pre-warms the cache
        # after a rebuild, which is the only case where that wait is a
        # multi-GB download rather than three seconds.
        myLlamaCpp = {
          enable = true;
          cudaCapabilities = [ "12.0" ]; # RTX 5080, Blackwell / sm_120

          models = {
            # Vision. `-hf` resolves and downloads the repo's mmproj (the
            # vision projector) alongside the weights with no extra
            # option, and the router reports `input_modalities:
            # ["text","image"]` for this model and `["text"]` for the
            # other — projectors do not leak between models in one preset.
            # This is what makes Tandoor's photo recipe import and
            # paperless-ngx's document AI usable against a local endpoint.
            #
            # The mtmd path takes **images only** — a `data:application/pdf`
            # URL is rejected with "Invalid url format", and there is no
            # `file` content part. A caller wanting PDF understanding has
            # to rasterize the pages itself.
            #
            # VRAM budget (16.3 GB total, minus ~1 GB the GNOME session holds):
            #   Qwen3-VL-8B Q4_K_M weights ~5.0 GB
            #   mmproj (Q8_0, auto-picked) ~0.75 GB
            #   KV cache @ 98304 ctx       ~6.8 GB  (36 layers x 8 KV heads
            #                                        x 128 dim x 2 x q8_0
            #                                        = ~72 KB/token; f16 would
            #                                        be ~144 KB/token, which
            #                                        does not fit)
            #   compute buffers            ~1.0 GB
            # Measured resident: 13734 MiB on the bench, 13574 MiB on
            # the pre-router service and 13576 MiB under the router (card
            # total 14270 of 16303) — routing costs no VRAM of its own.
            #
            # 131072 does not fit: the KV cache alone wants 9792 MiB and
            # cudaMalloc fails before the model finishes loading. The
            # model trains to 262144, so the ceiling here is the card's,
            # not the model's. See #524 for the full table, including why
            # Gemma 3 lost: it encodes every image to a fixed 256 tokens
            # (Qwen3-VL spent 1979 on the same invoice) and misreads dense
            # tables as a result.
            "Qwen/Qwen3-VL-8B-Instruct-GGUF:Q4_K_M" = {
              aliases = [ "vision" ];
              ctxSize = 98304;
              cacheTypeK = "q8_0";
              cacheTypeV = "q8_0";
            };

            # Default generalist, and the model an agent should reach
            # for unless it has a reason not to (#518). MXFP4 weights and
            # ~3.6B active parameters of 20B (4 of 32 experts) make it
            # both smaller and faster than the dense 14B below while
            # holding 3.2x the context — it beats every other candidate
            # measured on *every* axis, which is why it takes `text`.
            #
            # Sliding-window attention is what makes 131072 affordable:
            # alternating layers cap their cache at a 128-token window, so
            # KV + compute buffers together come to only ~1254 MiB at full
            # context on top of 12.1 GB of weights. The naive
            # bytes-per-token arithmetic that sizes every other model on
            # this host predicts ~3.1 GB and is simply wrong here.
            #
            # Measured resident: 13352 MiB at 131072 with q8_0 KV under
            # the router (card total 13909 of 16303 with the GNOME
            # session), better than the 14892 MiB #518 measured on the
            # bench. f16 KV at the same context OOMs, so the quantized
            # cache is a prerequisite rather than a tuning choice. Host RAM is 1.5 GB. Throughput
            # on #518's fixed 16,701-token prompt: 10817 tok/s prefill,
            # 189.5 tok/s generation.
            #
            # Text-only, like both models below it — `vision` is the
            # only entry here that takes an image, and nothing about
            # gpt-oss changes that.
            "ggml-org/gpt-oss-20b-GGUF:MXFP4" = {
              aliases = [ "text" ];
              ctxSize = 131072;
              cacheTypeK = "q8_0";
              cacheTypeV = "q8_0";
            };

            # Coding: Qwen3.8-27B, adopted over Qwen3-Coder-30B-A3B by
            # #1199's agentic sweep (pi, 10 tasks: 6 passed against 2,
            # winning two hard tasks without losing any). It also passes the
            # tool-round-trip gate Qwen3-Coder failed on the same build.
            # It writes better patches, slowly: median 9.0 min per task
            # against 1.7, and 13.3 vs 18.8 tok/s generation at ~118k
            # context. `text` remains the fast choice.
            #
            # A dense 27B with hybrid attention (48 Gated DeltaNet layers
            # plus 16 full-attention ones, so only those 16 hold a KV
            # cache). With no experts there is no `nCpuMoeLayers` lever,
            # and at 131072 the whole model does not fit: all 65 layers on
            # the GPU OOMs allocating the compute buffer. `nGpuLayers = 56`
            # keeps 9 layers (and their small share of the cache) in host
            # RAM; that offload is most of the speed cost above. IQ3_XXS
            # is the only published quant that fits at this context.
            #
            # The repo ships an mmproj, which `-hf` loads by default and
            # which costs ~0.9 GB of VRAM this config does not have, so
            # `mmproj = false`: `code` is text-only, like `text`.
            #
            # Measured under the router: 14402 MiB resident (card total
            # 15239 of 16303 with the GNOME session), 1182 tok/s prefill
            # at 118k.
            #
            # The router names this entry from the GGUF filename and drops
            # the `UD-` prefix: llama.cpp 1.1.0 lists it as
            # `unsloth/Qwen3.8-27B-GGUF:IQ3_XXS` (with this config and the
            # `code` alias) and answers the `UD-` key below with a 400.
            # Address it as `code`.
            "unsloth/Qwen3.8-27B-GGUF:UD-IQ3_XXS" = {
              aliases = [ "code" ];
              ctxSize = 131072;
              cacheTypeK = "q8_0";
              cacheTypeV = "q8_0";
              nGpuLayers = 56;
              mmproj = false;
            };

            # Fallback generalist. The model #524 displaced, kept as a
            # named peer rather than the default: 14B-class *dense* text
            # quality, no vision, and a hard 40960 ceiling that is the
            # model's (n_ctx_train), not the card's — the inverse of the
            # VL-8B situation above.
            #
            # It lost `text` to gpt-oss on measurements, not taste (3282
            # vs 10817 tok/s prefill, 62.8 vs 189.5 generation, 40k vs
            # 128k context on #518's fixed prompt), and a dense model can
            # still behave differently from a sparse one on the same
            # request. `text-qwen` is what makes that comparison a request
            # header rather than a rebuild.
            #
            # Measured resident: 12226 MiB under the router.
            "Qwen/Qwen3-14B-GGUF:Q4_K_M" = {
              aliases = [ "text-qwen" ];
              ctxSize = 40960;
              cacheTypeK = "q8_0";
              cacheTypeV = "q8_0";
            };
          };

          # Evaluation-facing contract for `task llm:radar` and
          # `task llm:gate`. The module publishes this with the active
          # context/KV/offload settings, so eval code need not read the
          # router's private model preset.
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
          # their HTTPS routes. Addresses come from the hostSpecs rather
          # than literals so the allowlist can't drift from the servers'
          # actual pinned IPs.
          listenAddress = "0.0.0.0";
          allowedClients = [
            hostSpecs.amos1.serverLanIp
            hostSpecs.hpp-1.serverLanIp
          ];
          # terra is a gaming machine first. Ten idle minutes and the GPU
          # goes back to whatever else wants it.
          sleepIdleSeconds = 600;

          # Web search in the bundled web UI (#515): preseed two keyless
          # hosted MCP servers as the UI's default `mcpServers`. The
          # browser calls them directly. Both send `Access-Control-Allow-
          # Origin: *`, so `--ui-mcp-proxy` (an SSRF forward proxy) stays
          # off, and llama-server runs nothing on their behalf. These
          # are first-visit defaults only: a browser that already has
          # saved UI settings keeps them until "Reset to Default". The
          # value is a JSON *string* because that is how the UI stores
          # the key itself. Runbook: docs/runbooks/local-llm.md, "Web
          # search".
          extraFlags = [
            "--ui-config-file"
            (builtins.toFile "llama-ui-config.json" (
              builtins.toJSON {
                mcpServers = builtins.toJSON [
                  {
                    id = "exa";
                    name = "Exa";
                    url = "https://mcp.exa.ai/mcp";
                    enabled = true;
                  }
                  {
                    id = "parallel";
                    name = "Parallel";
                    url = "https://search.parallel.ai/mcp";
                    enabled = true;
                  }
                ];
              }
            ))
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
