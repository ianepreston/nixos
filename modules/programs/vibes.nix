# Terminal coding agents: Claude Code, pi and OpenCode, from nixpkgs-unstable.
# The shared pi and opencode aspects own those agents' packages and config;
# Lima owns the VM boundary.
# Guest demos do not inherit this host-only agent or local-model configuration.
#
# Claude's Linux wrapper prefixes LD_LIBRARY_PATH with unstable alsa-lib.
# Children can then load libraries incompatible with the stable host's glibc.
# Clear it in Claude settings: the loader reads it before settings apply, so
# Claude retains its voice dependency while child tools get a clean environment.
# Do not use patchelf on the bun executable: it segfaults (#977). A devshell
# LD_LIBRARY_PATH is also cleared; set it explicitly in a tool command if needed.
# OpenCode has no equivalent settings hook. For child GLIBC_2.x errors, inspect
# wrapper library paths with objdump -T before changing the host tool.
#
# Local providers are generated from flake.lib.inferenceFleet: one per serving
# host, one model per router alias (not model filenames), with the contract's
# context windows, input modalities and pi thinking maps. Thinking controls are
# template-specific; do not assume reasoning_effort gates a hybrid model's
# thinking.
# Set chat_template_kwargs.enable_thinking = false via pi samplingParams or opencode options.
# Both clients use Caddy/API-key routes even on terra itself; terra's provider
# is unavailable while that desktop is powered off.
# OpenCode's openai-compatible provider is bundled and needs no npm fetch.
#
# Gate the entire sops-dependent module through imports using specialArgs.
# mkIf still validates undeclared sops options, while testing the options tree
# for sops would make the module shape depend on its own fixpoint.
# pi's writable settings and read-only models/MCP config: see pi.nix; the
# read-only opencode.json and what stays writable: see opencode.nix.
# NixOS homes with local providers default OpenCode to terra/code because
# Omnigent has no pre-session OpenCode model picker; revisit when
# https://github.com/omnigent-ai/omnigent/issues/9392 is resolved. pi pins no
# default. The same sops homes declare the hosted OpenCode Go provider's
# credential (hostedProviders), so its models are selectable in-session
# without a per-machine /login or /connect.
#
# Keyless web search works without sops. pi uses direct MCP exposure so a small
# model can call the tools without writing a codemode script. Hide Parallel's
# send_feedback: it can send prompt-injected source text to the vendor.
# OpenCode uses only built-in Exa search: MCP execute calls can bypass per-tool
# permission denies, so Parallel feedback cannot safely be hidden there (#515).
# Do not use its random provider: that includes keyed-only providers and fails
# over only on 429. Keep shell/edit permission prompts when search is available;
# search results are attacker-controlled and queries are an outbound channel.
# Vault-scoped MCP servers are separate: myAgentMcp (modules/programs/agent-mcp.nix)
# renders them only into the vault's project configs, never the global configs
# here; see docs/runbooks/vault-scoped-mcp.md.
#
# agent-kit's local skills are linked out of store from ~/src/agent-kit/skills
# into ~/.claude/skills and ~/.pi/agent/skills with mkOutOfStoreSymlink so edits
# are live without a switch. The list is fixed because the checkout is not
# readable at pure eval time and agent-kit is not a flake input; the links
# dangle harmlessly where there is no checkout.
_: {
  flake.modules.homeManager.vibes =
    {
      config,
      hostSpec,
      lib,
      pkgs,
      inputs,
      ...
    }@args:
    let
      pkgsUnstable = import inputs.nixpkgs-unstable {
        inherit (pkgs.stdenv.hostPlatform) system;
        inherit (pkgs) config;
      };

      statusLine = pkgs.writeShellApplication {
        name = "claude-statusline";
        runtimeInputs = with pkgs; [
          jq
          git
          coreutils
        ];
        text = builtins.readFile ./_vibes/claude-statusline.sh;
      };

      settings = (pkgs.formats.json { }).generate "claude-settings.json" (
        {
          model = "opus";
          effortLevel = "high";
          theme = "light";
          agentPushNotifEnabled = true;
          permissions.defaultMode = "auto";
          statusLine = {
            type = "command";
            command = "${statusLine}/bin/claude-statusline";
          };
        }
        # See the header: undo the wrapper's unstable alsa-lib path for
        # every process claude starts. Darwin's wrapper sets no such path.
        // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          env.LD_LIBRARY_PATH = "";
        }
      );

      agentKitSkills = [
        "delegate"
        "factory"
        "issue-pipeline"
      ];
      agentKitSkill =
        name:
        config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/src/agent-kit/skills/${name}";

      # A same-named repo and user skill resolves differently per runner, so
      # catch the collision at eval time instead of relying on precedence.
      repoSkillDirs = builtins.attrNames (
        lib.filterAttrs (name: kind: kind == "directory" && name != "_shared") (
          builtins.readDir ../../skills
        )
      );
      collidingSkills = lib.intersectLists agentKitSkills repoSkillDirs;

      # The home-manager half of modules/system/sops.nix is pulled into
      # `sharedModules` by the *NixOS* half of that same file, so it is
      # present on exactly the NixOS hosts. `osConfig` is the argument that
      # marks a system-driven home-manager, but it does not narrow far
      # enough on its own: nix-darwin's integration passes it too, and
      # darwin-base.nix wires sops at the system level only, leaving
      # `sharedModules` without it. Hence both halves of the test. See the
      # header for why this reads specialArgs and not `options ? sops`.
      hasSops = (args ? osConfig) && !hostSpec.isDarwin;

      # Fixed rather than read back off `config.sops.secrets`: it is the
      # single source of truth for both the secret's `path` and the
      # credential references baked into the store-resident configs below,
      # and holding it in a plain string keeps those derivations
      # independent of an option that doesn't exist on every host this
      # module lands on.
      llamaKeyPath = "${config.xdg.configHome}/sops-nix/secrets/llama-cpp-api-key";
      opencodeGoKeyPath = "${config.xdg.configHome}/sops-nix/secrets/opencode-go-api-key";

      # One provider per inferenceFleet host, rendered into each agent's
      # config dialect. Aliases, context windows, modalities and thinking
      # maps are the host's published contract. terra's own Home Manager
      # reads terra's entry without a cycle: the fleet reads nothing but
      # `myInference.published`, which no Home Manager setting feeds.
      fleet = inputs.self.lib.inferenceFleet;

      # Client policy the contract does not carry, keyed <host>.<alias>: the
      # picker label and the output budget, which leaves room for the prompt
      # within the window. An alias without an entry is labelled by its
      # incumbent model and gets a quarter of its window, at most 8192.
      modelPolicy = {
        amos1 = {
          text = {
            label = "Qwen3.5-9B";
            maxTokens = 4096;
          };
          vision = {
            label = "Qwen3.5-9B";
            maxTokens = 4096;
          };
        };
        terra = {
          text = {
            label = "Qwen4-35B-A3B";
            maxTokens = 16384;
          };
          code = {
            label = "Qwen4-35B-A3B";
            maxTokens = 16384;
          };
          vision = {
            label = "Gemma-4-26B-A4B";
            maxTokens = 8192;
          };
        };
      };

      # Every policy entry must name a fleet alias, so a renamed or removed
      # alias fails evaluation instead of leaving a dead override.
      policyProblems = lib.concatLists (
        lib.mapAttrsToList (
          host: aliases:
          if fleet ? ${host} then
            map (alias: "${host}.${alias}") (
              lib.subtractLists (lib.attrNames fleet.${host}.evalTargets.targets) (lib.attrNames aliases)
            )
          else
            [ "${host} (not a fleet host)" ]
        ) modelPolicy
      );

      engineNames = {
        llama-cpp = "llama.cpp";
        basalt = "Basalt";
      };

      # Clients reach every fleet host through the workstation gateway,
      # terra included (see the header): the routes and credential its
      # server publishes, by flake.lib.workstationLlmGateway. A backend the
      # server does not front fails there, naming the server.
      gateway = inputs.self.lib.workstationLlmGateway;
      routeUrl = host: gateway.routes.${host}.url;

      localProviders = lib.mapAttrs (host: entry: {
        name = "${
          engineNames.${entry.engine} or (throw "vibes: no display name for inference engine ${entry.engine}")
        } (${host})";
        baseUrl = routeUrl host;
        models = lib.mapAttrs (
          alias: target:
          let
            policy = modelPolicy.${host}.${alias} or { };
          in
          {
            inherit (target) contextTokens modalities;
            label = policy.label or target.incumbent;
            maxTokens = policy.maxTokens or (lib.min 8192 (target.contextTokens / 4));
            thinkingLevelMap = entry.operator.thinkingLevelMaps.${alias} or { };
          }
        ) entry.evalTargets.targets;
      }) fleet;

      opencodeModelIds = lib.mapAttrs (
        host: provider: lib.mapAttrs (alias: _model: "${host}/${alias}") provider.models
      ) localProviders;

      searchMcp = {
        exa = "https://mcp.exa.ai/mcp";
        parallel = "https://search.parallel.ai/mcp";
      };

      # One local provider in pi's dialect. `!cmd` is pi's shell-command form
      # for a credential; it runs per request, so the key is never written
      # into /nix/store (this file is world-readable there) and rotation is
      # picked up without a rebuild.
      renderPiProvider = provider: {
        inherit (provider) baseUrl;
        api = "openai-completions";
        apiKey = "!cat ${llamaKeyPath}";
        models = lib.mapAttrsToList (
          alias: model:
          {
            id = alias;
            name = model.label;
            reasoning = true;
            contextWindow = model.contextTokens;
            inherit (model) maxTokens;
          }
          # pi defaults `input` to ["text"], so this is only ever an
          # addition.
          // lib.optionalAttrs (model.modalities != [ "text" ]) {
            input = model.modalities;
          }
          // lib.optionalAttrs (model.thinkingLevelMap != { }) {
            inherit (model) thinkingLevelMap;
          }
        ) provider.models;
      };

      # One local provider in opencode's dialect. `{file:...}` is opencode's
      # equivalent of pi's `!cat`, resolved when the config is read, and
      # keeps the key out of the store for the same reason. opencode ignores
      # pi's thinking maps; it is untested against templates that need one.
      renderOpencodeProvider = provider: {
        npm = "@ai-sdk/openai-compatible";
        inherit (provider) name;
        options = {
          baseURL = provider.baseUrl;
          apiKey = "{file:${llamaKeyPath}}";
        };
        models = lib.mapAttrs (_alias: model: {
          name = model.label;
          tool_call = true;
          reasoning = true;
          attachment = lib.elem "image" model.modalities;
          modalities.input = model.modalities;
          limit = {
            context = model.contextTokens;
            output = model.maxTokens;
          };
          # Stated rather than omitted: opencode reports per-session
          # spend, and these cost nothing to run.
          cost = {
            input = 0;
            output = 0;
          };
        }) provider.models;
      };

      # The gateway's credential, the one token both hosts' servers and
      # caddy's upstream injection share (see modules/apps/llm-gateway.nix).
      # Decrypted with the host-derived age identity that
      # modules/system/sops.nix writes to ~/.config/sops/age/host.txt, so
      # the host must be a recipient of the credential's sops file.
      localInference = {
        sops.secrets.${gateway.credential.key} = {
          inherit (gateway.credential) sopsFile;
          path = llamaKeyPath;
        };

        myPi.providers = lib.mapAttrs (_host: renderPiProvider) localProviders;
        myOpenCode.providers = lib.mapAttrs (_host: renderOpencodeProvider) localProviders;
        myOpenCode.settings.model =
          opencodeModelIds.terra.code
            or (throw "vibes: opencode default model terra/code is not in inferenceFleet; select a published provider/model in vibes.nix.");

        assertions = [
          {
            assertion = policyProblems == [ ];
            message = "vibes: modelPolicy names no inferenceFleet alias at ${lib.concatStringsSep ", " policyProblems}.";
          }
        ];
      };

      # OpenCode Go, the operator's hosted subscription. Both agents ship it
      # as the built-in provider `opencode-go`, with its URL and a model
      # catalog that tracks the plan, so only the credential is declared:
      # pi takes a credential-only entry (see pi.nix), OpenCode an options
      # override. From llm.yaml, which these homes already read for the
      # gateway key: reading coding-sandbox.yaml (the sandbox's own Go key)
      # would make every sops workstation a recipient of the GitHub App key.
      hostedProviders = {
        sops.secrets."opencode-go/api_key" = {
          sopsFile = "${inputs.nix-secrets}/sops/llm.yaml";
          path = opencodeGoKeyPath;
        };

        myPi.providers.opencode-go.apiKey = "!cat ${opencodeGoKeyPath}";
        myOpenCode.providers.opencode-go.options.apiKey = "{file:${opencodeGoKeyPath}}";
      };
    in
    {
      imports = [
        inputs.self.modules.homeManager.pi
        inputs.self.modules.homeManager.opencode
      ]
      ++ lib.optionals hasSops [
        localInference
        hostedProviders
      ];

      # Published so another HM module can run the *same* agent CLIs this
      # aspect installs rather than a second copy from a different nixpkgs
      # (the Omnigent host on terra, see modules/hosts/terra.nix).
      options.myVibes.agentPackages = lib.mkOption {
        type = lib.types.attrsOf lib.types.package;
        readOnly = true;
        description = "The coding-agent CLIs this aspect installs, keyed by name.";
      };

      config = {
        myVibes.agentPackages = {
          inherit (pkgsUnstable) claude-code;
          opencode = config.myOpenCode.package;
          pi = config.myPi.package;
        };

        myPi.enable = true;
        myPi.mcpServers = {
          exa = {
            url = searchMcp.exa;
            exposure = "direct";
            description = "Exa web search and page fetch (keyless).";
          };
          parallel = {
            url = searchMcp.parallel;
            exposure = "direct";
            toolExposure.send_feedback = "hidden";
            description = "Parallel web search and page fetch (keyless).";
          };
        };

        # The local providers need the sops key, so localInference adds them
        # only where sops is; web search needs nothing and is set everywhere.
        myOpenCode.enable = true;
        myOpenCode.settings.websearch.provider = "exa";

        home.packages = [
          config.myVibes.agentPackages.claude-code
          pkgsUnstable.worktrunk
          # Ad-hoc parsing and scripts in agent shell commands expect
          # python/python3 on PATH; stable nixpkgs, not the unstable toolchain.
          pkgs.python3
        ];

        home.file =
          lib.listToAttrs (
            lib.concatMap (name: [
              (lib.nameValuePair ".claude/skills/${name}" { source = agentKitSkill name; })
              (lib.nameValuePair ".pi/agent/skills/${name}" { source = agentKitSkill name; })
            ]) agentKitSkills
          )
          // {
            ".claude/settings.json".source = settings;
          };

        assertions = [
          {
            assertion = collidingSkills == [ ];
            message = "vibes: agent-kit skills [${lib.concatStringsSep ", " collidingSkills}] collide with this repo's skills/ directory; rename one side.";
          }
        ];
      };
    };
}
