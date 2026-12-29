# One OpenCode installation and global opencode.json writer on Linux and
# Darwin. Hosts contribute providers through myOpenCode.providers, other
# global settings through myOpenCode.settings, and a runtime npm registry
# through myOpenCode.npmRegistry; with none, only the CLI is installed and
# ~/.config/opencode stays user-owned.
#
# OpenCode installs provider and plugin npm packages at runtime through its
# embedded npm client, which inherits the process environment. npmRegistry
# wraps the CLI to set NPM_CONFIG_REGISTRY for those installs without changing
# the user's npm configuration; OpenCode's config schema has no registry key.
#
# OpenCode keeps providers and every other global setting in one file, so once
# anything contributes, opencode.json is a read-only store symlink. Declare
# global settings here instead. OpenCode loads the global opencode.json and
# then opencode.jsonc, and writes a global config change to the last of the
# two that exists (a new opencode.jsonc when neither does). With only the
# managed opencode.json present, such a write fails on the symlink; a
# user-owned opencode.jsonc beside it stays writable and is read after it.
# Project config layers on top.
#
# Runtime credentials, as found in the pinned 2.5.0's config loader and
# schema: a config value can reference `{env:VAR}` or `{file:path}`, both
# substituted when the config is loaded; there is no per-request command form
# like pi's `!cmd`. A renewable token therefore has to be refreshed outside
# OpenCode into that file or variable, and a running OpenCode sees it no
# sooner than its next config load. `opencode auth login` keeps credentials
# in OpenCode's own writable state under the data directory, including
# refreshable OAuth tokens and one-shot login commands, but only for
# integrations that define those methods; whether a custom provider can use
# them, and whether a running session re-reads a changed `{file:}` target,
# is unverified until a real work provider exists.
{ inputs, ... }:
{
  flake.modules.homeManager.opencode =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.myOpenCode;
      json = pkgs.formats.json { };
      pkgsUnstable = import inputs.nixpkgs-unstable {
        inherit (pkgs.stdenv.hostPlatform) system;
        inherit (pkgs) config;
      };
    in
    {
      options.myOpenCode = {
        enable = lib.mkEnableOption "the OpenCode coding agent";
        package = lib.mkOption {
          type = lib.types.package;
          default = pkgsUnstable.opencode;
          apply =
            package:
            if cfg.npmRegistry == null then
              package
            else
              pkgs.symlinkJoin {
                name = "${package.name}-npm-registry";
                paths = [ package ];
                nativeBuildInputs = [ pkgs.makeWrapper ];
                meta = package.meta or { };
                postBuild = ''
                  wrapProgram "$out/bin/opencode" --set NPM_CONFIG_REGISTRY ${lib.escapeShellArg cfg.npmRegistry}
                '';
              };
          description = "OpenCode package, shared by Linux and Darwin configurations. With `myOpenCode.npmRegistry` set, the CLI is wrapped to export that registry.";
        };
        npmRegistry = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "https://npm-proxy.example.com/";
          description = "npm registry URL for OpenCode's runtime package installs (plugins, providers and other npm dependencies), exported to the wrapped CLI as NPM_CONFIG_REGISTRY. Null uses OpenCode's default registry.";
        };
        providers = lib.mkOption {
          type = lib.types.attrsOf json.type;
          default = { };
          description = "Additive provider declarations rendered under `provider` in opencode.json, in OpenCode's own schema. Credentials are runtime references (`{file:...}` or `{env:...}`), never values. Work-only providers belong in the private work module.";
        };
        settings = lib.mkOption {
          inherit (json) type;
          default = { };
          example = {
            websearch.provider = "exa";
          };
          description = "Other global opencode.json settings, merged across modules. Providers go in `myOpenCode.providers`.";
        };
      };

      config = lib.mkIf cfg.enable {
        home.packages = [ cfg.package ];
        xdg.configFile."opencode/opencode.json" = lib.mkIf (cfg.providers != { } || cfg.settings != { }) {
          source = json.generate "opencode.json" (
            cfg.settings
            // {
              "$schema" = "https://opencode.ai/config.json";
              provider = cfg.providers;
            }
          );
        };
        assertions = [
          {
            assertion = !(cfg.settings ? provider || cfg.settings ? "$schema");
            message = "myOpenCode.settings must not set `provider` or `$schema`: declare providers in myOpenCode.providers; the module writes the schema.";
          }
        ];
      };
    };
}
