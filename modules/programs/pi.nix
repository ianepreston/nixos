# One pi installation and models.json/mcp.json writer on Linux and Darwin.
# Providers contribute through myPi.providers and MCP servers through
# myPi.mcpServers; pi keeps its writable settings and state.
#
# mcp.json is a read-only store symlink once anything contributes to it, so
# `pi mcp add`/`remove` and the exposure and enable toggles in `/mcp` cannot
# save to it. Declare servers here instead. A project's `.pi/mcp.json` still
# layers on top, and OAuth tokens live in the separate, writable
# `mcp-auth.json`.
{ inputs, ... }:
{
  flake.modules.homeManager.pi =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.myPi;
      json = pkgs.formats.json { };
      pkgsUnstable = import inputs.nixpkgs-unstable {
        inherit (pkgs.stdenv.hostPlatform) system;
        inherit (pkgs) config;
      };
      modelType = lib.types.submodule {
        freeformType = json.type;
        options.id = lib.mkOption {
          type = lib.types.str;
          description = "Model identifier sent to this provider.";
        };
      };
      # An entry with a baseUrl declares a custom provider. One without it
      # overrides only the credential of a pi built-in provider (such as
      # opencode-go), which keeps its own URL, dialect and model catalog. A
      # declared model replaces the built-in model of the same id instead of
      # merging with it, so built-in providers leave `models` empty; a
      # rendered default `api` would replace the built-in's dialect.
      providerType = lib.types.submodule (
        { config, ... }:
        {
          # Keep provider-specific compatibility flags and native API fields
          # extensible without copying pi's evolving schema into Nix.
          freeformType = json.type;
          options = {
            baseUrl = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "API base URL, before pi adds its API-specific path. Null for an entry that only sets a built-in provider's credential.";
            };
            api = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = if config.baseUrl != null then "openai-completions" else null;
              defaultText = lib.literalExpression ''if baseUrl != null then "openai-completions" else null'';
              description = "pi API dialect, such as openai-responses or anthropic-messages.";
            };
            apiKey = lib.mkOption {
              type = lib.types.str;
              description = "Runtime credential reference, for example !command or $ENV_VAR; never a secret value.";
            };
            models = lib.mkOption {
              type = lib.types.listOf modelType;
              default = [ ];
              description = "Models advertised by this provider, with optional pi metadata. A declared model replaces a built-in model of the same id, so built-in providers should leave this empty and keep their own catalog.";
            };
          };
        }
      );
      # Unset options and an empty model list are left out, so a
      # credential-only entry renders as just its apiKey.
      renderProvider = lib.filterAttrs (
        name: value: value != null && !(name == "models" && value == [ ])
      );
    in
    {
      options.myPi = {
        enable = lib.mkEnableOption "the pi coding agent";
        package = lib.mkOption {
          type = lib.types.package;
          default = pkgsUnstable.pi-coding-agent;
          description = "pi package, shared by Linux and Darwin configurations.";
        };
        providers = lib.mkOption {
          type = lib.types.attrsOf providerType;
          default = { };
          description = "Additive provider declarations rendered into one models.json. Work-only providers belong in the private work module.";
        };
        mcpServers = lib.mkOption {
          type = lib.types.attrsOf json.type;
          default = { };
          description = "Additive MCP server entries rendered into one mcp.json under `mcpServers`, in pi's own schema. Credentials are runtime references (`\${ENV}` or `!command`), never values.";
        };
      };

      config = lib.mkIf cfg.enable {
        home = {
          packages = [ cfg.package ];
          file.".pi/agent/models.json" = lib.mkIf (cfg.providers != { }) {
            source = json.generate "pi-models.json" {
              providers = lib.mapAttrs (_: renderProvider) cfg.providers;
            };
          };
          file.".pi/agent/mcp.json" = lib.mkIf (cfg.mcpServers != { }) {
            source = json.generate "pi-mcp.json" { inherit (cfg) mcpServers; };
          };
        };
        assertions = lib.mapAttrsToList (name: provider: {
          assertion =
            let
              ids = map (model: model.id) provider.models;
            in
            builtins.length ids == builtins.length (lib.unique ids);
          message = "myPi.providers.${name} contains duplicate model identifiers.";
        }) cfg.providers;
      };
    };
}
