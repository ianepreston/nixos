# Exercise the shared OpenCode module through real HM merging with synthetic
# data: disabled, package-only (no managed file, so a user's opencode.jsonc is
# left alone), private providers only, providers merged with settings from
# separate modules, the npmRegistry CLI wrapper, plus the guard against
# `provider`/`$schema` in settings.
{ inputs, ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    let
      # A stand-in CLI so the scenarios never build or fetch OpenCode itself.
      # It prints NPM_CONFIG_REGISTRY so the registry wrapper can be checked.
      stub = pkgs.writeShellScriptBin "opencode" ''
        printf '%s' "''${NPM_CONFIG_REGISTRY-}"
      '';
      evaluate =
        modules:
        inputs.home-manager.lib.homeManagerConfiguration {
          inherit pkgs;
          modules = [
            inputs.self.modules.homeManager.opencode
            {
              home = {
                username = "opencode-test";
                homeDirectory =
                  if pkgs.stdenv.hostPlatform.isDarwin then "/Users/opencode-test" else "/home/opencode-test";
                stateVersion = "23.05";
              };
              myOpenCode.package = stub;
            }
          ]
          ++ modules;
        };
      enabled = {
        myOpenCode.enable = true;
      };
      # The shape a private host module contributes: a provider whose key is
      # a runtime reference, never a value.
      private = {
        myOpenCode.providers.private = {
          npm = "@ai-sdk/openai-compatible";
          name = "Private gateway";
          options = {
            baseURL = "https://example.invalid/v1";
            apiKey = "{env:PRIVATE_GATEWAY_TOKEN}";
          };
          models.private-model.name = "Private model";
        };
      };
      local = {
        myOpenCode.providers.local = {
          npm = "@ai-sdk/openai-compatible";
          name = "Local";
          options = {
            baseURL = "http://127.0.0.1:8080/v1";
            apiKey = "{file:/path with spaces/api-key}";
          };
          models.code.limit.context = 32768;
        };
        myOpenCode.settings.model = "local/code";
      };
      search = {
        myOpenCode.settings.websearch.provider = "exa";
      };
      registry = {
        myOpenCode.npmRegistry = "https://npm.example.invalid/";
      };

      opencodeFiles =
        config: lib.filterAttrs (_: f: lib.hasPrefix ".config/opencode/" f.target) config.home.file;
      hasStub = config: lib.elem stub config.home.packages;
      managed =
        config: (opencodeFiles config).${"${config.xdg.configHome}/opencode/opencode.json"}.source;
      rejected =
        settings:
        !(builtins.tryEval
          (evaluate [
            enabled
            { myOpenCode.settings = settings; }
          ]).activationPackage.drvPath
        ).success;

      disabled = (evaluate [ ]).config;
      packageOnly = (evaluate [ enabled ]).config;
      privateOnly =
        (evaluate [
          enabled
          private
        ]).config;
      merged =
        (evaluate [
          enabled
          private
          local
          search
        ]).config;
      registryOnly =
        (evaluate [
          enabled
          registry
        ]).config;
      registryPackage = registryOnly.myOpenCode.package;
      # The declared default, by name only, so no scenario evaluates it.
      defaultPackage = (evaluate [ ]).options.myOpenCode.package.default;

      valid =
        assert !disabled.myOpenCode.enable;
        assert !(hasStub disabled);
        assert opencodeFiles disabled == { };
        assert hasStub packageOnly;
        assert opencodeFiles packageOnly == { };
        assert hasStub privateOnly;
        assert
          lib.attrNames (opencodeFiles privateOnly) == [
            "${privateOnly.xdg.configHome}/opencode/opencode.json"
          ];
        assert
          lib.attrNames merged.myOpenCode.providers == [
            "local"
            "private"
          ];
        assert registryPackage != stub;
        assert !(hasStub registryOnly);
        assert lib.elem registryPackage registryOnly.home.packages;
        assert opencodeFiles registryOnly == { };
        assert lib.getName defaultPackage == "opencode";
        assert rejected { provider.extra = { }; };
        assert rejected { "$schema" = "https://example.invalid/schema.json"; };
        {
          private = managed privateOnly;
          merged = managed merged;
          registry = registryPackage;
        };
    in
    {
      checks.opencode-config =
        pkgs.runCommand "opencode-config-composition" { nativeBuildInputs = [ pkgs.jq ]; }
          ''
            jq -e '
              (keys) == ["$schema", "provider"] and
              ."$schema" == "https://opencode.ai/config.json" and
              (.provider | keys) == ["private"] and
              .provider.private.options.apiKey == "{env:PRIVATE_GATEWAY_TOKEN}"
            ' ${valid.private} > /dev/null
            jq -e '
              (keys) == ["$schema", "model", "provider", "websearch"] and
              .model == "local/code" and
              .websearch.provider == "exa" and
              (.provider | keys) == ["local", "private"] and
              .provider.local.options.apiKey == "{file:/path with spaces/api-key}" and
              .provider.local.models.code.limit.context == 32768
            ' ${valid.merged} > /dev/null
            [ "$(${valid.registry}/bin/opencode)" = "https://npm.example.invalid/" ]
            touch "$out"
          '';
    };
}
