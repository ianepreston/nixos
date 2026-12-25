# Exercise the vault-scoped MCP renderer across pi, Claude Code and opencode,
# plus the runtime auth helper: files stay out of global configs, credentials
# become runtime references, and activation installs real vault files.
{ inputs, ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    let
      evaluate =
        modules:
        inputs.home-manager.lib.homeManagerConfiguration {
          inherit pkgs;
          modules = [
            inputs.self.modules.homeManager.agent-mcp
            {
              home = {
                username = "agent-mcp-test";
                homeDirectory = "/home/agent-mcp-test";
                stateVersion = "23.05";
              };
            }
          ]
          ++ modules;
        };
      enabled = {
        myAgentMcp = {
          vaultPath = "/home/agent-mcp-test/vault";
          servers.foo = {
            url = "https://foo.example/mcp";
            description = "Foo read-only";
            auth.bearerTokenFile = "/run/secrets/foo-token";
            pi.exposure = "direct";
            pi.toolExposure.write_thing = "hidden";
          };
          servers.bar = {
            url = "https://bar.example/mcp";
          };
        };
      };
      empty = (evaluate [ ]).config;
      merged = (evaluate [ enabled ]).config;
      rendered = merged.myAgentMcp._rendered;
      activation = merged.home.activation.agentMcpVault;

      valid =
        assert empty.myAgentMcp._rendered == { };
        assert !(empty.home.activation ? agentMcpVault);
        assert merged.home.file ? ".local/bin/agent-mcp-foo-auth";
        assert !(merged.home.file ? ".local/bin/agent-mcp-bar-auth");
        assert !(merged.home.file ? ".pi/agent/mcp.json");
        assert lib.hasInfix "install -D -m 0644" activation.data;
        assert lib.hasInfix "/home/agent-mcp-test/vault/.pi/mcp.json" activation.data;
        assert lib.hasInfix "/home/agent-mcp-test/vault/.mcp.json" activation.data;
        assert lib.hasInfix "/home/agent-mcp-test/vault/.opencode/opencode.json" activation.data;
        {
          pi = rendered.".pi/mcp.json";
          claude = rendered.".mcp.json";
          opencode = rendered.".opencode/opencode.json";
        };
    in
    {
      checks.agent-mcp =
        pkgs.runCommand "agent-mcp"
          {
            nativeBuildInputs = [
              pkgs.jq
              pkgs.bash
            ];
          }
          ''
            jq -e '
              ."$schema" == "https://pi.dev/schemas/mcp.schema.json" and
              (.mcpServers | keys) == ["bar", "foo"] and
              .mcpServers.foo == {
                url: "https://foo.example/mcp",
                description: "Foo read-only",
                headers: {Authorization: "!$HOME/.local/bin/agent-mcp-foo-auth header"},
                exposure: "direct",
                toolExposure: {write_thing: "hidden"}
              } and
              .mcpServers.bar == {url: "https://bar.example/mcp"}
            ' ${valid.pi} > /dev/null

            jq -e '
              (.mcpServers | keys) == ["bar", "foo"] and
              .mcpServers.foo == {
                type: "http",
                url: "https://foo.example/mcp",
                headersHelper: "$HOME/.local/bin/agent-mcp-foo-auth json"
              } and
              .mcpServers.bar == {
                type: "http",
                url: "https://bar.example/mcp"
              }
            ' ${valid.claude} > /dev/null

            jq -e '
              ."$schema" == "https://opencode.ai/config.json" and
              (.mcp | keys) == ["bar", "foo"] and
              .mcp.foo == {
                type: "remote",
                url: "https://foo.example/mcp",
                enabled: true,
                headers: {Authorization: "Bearer {file:/run/secrets/foo-token}"}
              } and
              .mcp.bar == {
                type: "remote",
                url: "https://bar.example/mcp",
                enabled: true
              }
            ' ${valid.opencode} > /dev/null

            tmp="$TMPDIR/auth-helper"
            mkdir -p "$tmp"
            printf 'wfp_example_token\r\n' > "$tmp/token"
            header=$(bash ${../programs/_agent-mcp/auth-helper.sh} header "$tmp/token")
            test "$header" = "Bearer wfp_example_token"
            json=$(bash ${../programs/_agent-mcp/auth-helper.sh} json "$tmp/token")
            printf '%s' "$json" | jq -e '.Authorization == "Bearer wfp_example_token"' > /dev/null

            touch "$out"
          '';
    };
}
