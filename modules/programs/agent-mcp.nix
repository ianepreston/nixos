# Vault-scoped MCP servers for coding agents. Declare a server once here and
# each client's project config is rendered into the vault at home-manager
# activation as a real file (never a store symlink: Obsidian Sync never
# carries symlinks). Global agent configs stay owned by pi.nix/opencode.nix/
# vibes.nix; these entries are only read by sessions whose cwd is the vault.
# Threat model, file layout and operator setup: docs/runbooks/vault-scoped-mcp.md.
_: {

  flake.modules.homeManager.agent-mcp =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.myAgentMcp;
      json = pkgs.formats.json { };

      serverType = lib.types.submodule {
        options = {
          url = lib.mkOption {
            type = lib.types.strMatching "https?://[^[:space:]]+";
            description = "Streamable HTTP MCP endpoint URL.";
          };
          description = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = ''
              One-line server description for pi's mcpServers entry. Omitted
              from clients whose schema has no description field.
            '';
          };
          auth = lib.mkOption {
            type = lib.types.submodule {
              options.bearerTokenFile = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = ''
                  Absolute path to a runtime file holding a bearer token, for
                  example a sops-nix decrypted secret. Never a token value:
                  each client receives a runtime reference to this file.
                '';
              };
            };
            default = { };
            description = "Optional request authentication.";
          };
          pi = lib.mkOption {
            type = lib.types.submodule {
              options = {
                exposure = lib.mkOption {
                  type = lib.types.nullOr (
                    lib.types.enum [
                      "codemode"
                      "deferred"
                      "direct"
                      "hidden"
                    ]
                  );
                  default = null;
                  description = "pi exposure for this server; null leaves pi's default codemode.";
                };
                toolExposure = lib.mkOption {
                  type = lib.types.attrsOf (
                    lib.types.enum [
                      "codemode"
                      "deferred"
                      "direct"
                      "hidden"
                    ]
                  );
                  default = { };
                  description = "pi per-tool exposure overrides, keyed by tool name or glob.";
                };
              };
            };
            default = { };
            description = "pi-only rendering controls.";
          };
        };
      };

      serverNames = lib.attrNames cfg.servers;
      badNames = lib.filter (n: builtins.match "[A-Za-z0-9_-]+" n == null) serverNames;
      badTokenFiles = lib.filter (
        n:
        let
          f = cfg.servers.${n}.auth.bearerTokenFile;
        in
        f != null && (!(lib.hasPrefix "/" f) || lib.hasInfix "\n" f)
      ) serverNames;

      # One auth helper per server, kept outside the vault so its token path
      # never appears in a synced vault file. Clients invoke it by a stable
      # ~/.local/bin name; it reads the decrypted secret on each connection.
      authHelper = pkgs.writeShellApplication {
        name = "agent-mcp-auth";
        runtimeInputs = [ pkgs.jq ];
        text = builtins.readFile ./_agent-mcp/auth-helper.sh;
      };

      serverAuthHelper =
        name: server:
        pkgs.writeShellScript "agent-mcp-${name}-auth" ''
          exec ${lib.getExe authHelper} ''${1:?mode required} ${lib.escapeShellArg server.auth.bearerTokenFile}
        '';

      authHelpers = lib.concatMapAttrs (
        name: server:
        lib.optionalAttrs (server.auth.bearerTokenFile != null) {
          ".local/bin/agent-mcp-${name}-auth" = {
            source = serverAuthHelper name server;
            executable = true;
          };
        }
      ) cfg.servers;

      authCommand = name: mode: "$HOME/.local/bin/agent-mcp-${name}-auth ${mode}";

      piEntry =
        name: server:
        lib.filterAttrs (_: value: value != null && value != { }) (
          {
            inherit (server) url description;
          }
          // lib.optionalAttrs (server.auth.bearerTokenFile != null) {
            headers.Authorization = "!${authCommand name "header"}";
          }
          // {
            inherit (server.pi) exposure;
            toolExposure = server.pi.toolExposure;
          }
        );

      claudeEntry =
        name: server:
        {
          type = "http";
          inherit (server) url;
        }
        // lib.optionalAttrs (server.auth.bearerTokenFile != null) {
          headersHelper = authCommand name "json";
        };

      # opencode reads project config from .opencode/opencode.json; that root
      # dot-folder is excluded from Obsidian Sync, unlike a root opencode.json.
      opencodeEntry =
        _: server:
        {
          type = "remote";
          inherit (server) url;
          enabled = true;
        }
        // lib.optionalAttrs (server.auth.bearerTokenFile != null) {
          headers.Authorization = "Bearer {file:${server.auth.bearerTokenFile}}";
        };

      piFile = json.generate "agent-mcp-pi.json" {
        "$schema" = "https://pi.dev/schemas/mcp.schema.json";
        mcpServers = lib.mapAttrs piEntry cfg.servers;
      };
      claudeFile = json.generate "agent-mcp-claude.json" {
        mcpServers = lib.mapAttrs claudeEntry cfg.servers;
      };
      opencodeFile = json.generate "agent-mcp-opencode.json" {
        "$schema" = "https://opencode.ai/config.json";
        mcp = lib.mapAttrs opencodeEntry cfg.servers;
      };

      vaultFiles = {
        ".pi/mcp.json" = piFile;
        ".mcp.json" = claudeFile;
        ".opencode/opencode.json" = opencodeFile;
      };
    in
    {
      options.myAgentMcp = {
        vaultPath = lib.mkOption {
          type = lib.types.str;
          default = "${config.home.homeDirectory}/src/second-brain";
          defaultText = lib.literalExpression ''"''${config.home.homeDirectory}/src/second-brain"'';
          description = ''
            Absolute path to the Obsidian vault whose project directories
            receive client MCP configs. Written files are real files, not
            store symlinks.
          '';
        };
        servers = lib.mkOption {
          type = lib.types.attrsOf serverType;
          default = { };
          description = ''
            MCP servers scoped to agent sessions started in the vault. Entries
            render into pi (<vault>/.pi/mcp.json), Claude Code
            (<vault>/.mcp.json) and opencode (<vault>/.opencode/opencode.json),
            never into the global configs. Credentials are runtime references.
          '';
        };
        _rendered = lib.mkOption {
          type = lib.types.attrsOf lib.types.package;
          readOnly = true;
          internal = true;
          description = "Generated vault files, keyed by vault-relative path (internal; for checks).";
        };
      };

      config = {
        myAgentMcp._rendered = if cfg.servers == { } then { } else vaultFiles;

        assertions = [
          {
            assertion = badNames == [ ];
            message = "myAgentMcp.servers: server names must match [A-Za-z0-9_-]+; invalid: ${lib.concatStringsSep ", " badNames}.";
          }
          {
            assertion = badTokenFiles == [ ];
            message = "myAgentMcp.servers.<name>.auth.bearerTokenFile must be an absolute path without newlines; invalid: ${lib.concatStringsSep ", " badTokenFiles}.";
          }
          {
            assertion =
              cfg.vaultPath != "" && lib.hasPrefix "/" cfg.vaultPath && !(lib.hasInfix "\n" cfg.vaultPath);
            message = "myAgentMcp.vaultPath must be an absolute path without newlines.";
          }
        ];

        home.file = lib.mkIf (cfg.servers != { }) authHelpers;

        home.activation.agentMcpVault = lib.mkIf (cfg.servers != { }) (
          lib.hm.dag.entryAfter [ "writeBoundary" ] (
            lib.concatStrings (
              lib.mapAttrsToList (
                relative: source:
                "run install -D -m 0644 ${source} ${lib.escapeShellArg "${cfg.vaultPath}/${relative}"}\n"
              ) vaultFiles
            )
          )
        );
      };
    };
}
