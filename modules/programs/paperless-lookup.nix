# Paperless lookup - HM Simple Aspect
# Read-only Paperless-ngx document lookup for agent sessions (#1045):
#
#   paperless-lookup search TEXT [--tag NAME] [--type NAME] [--limit N]
#   paperless-lookup get ID [--start N] [--max-chars N]
#
# A plain command on PATH, so every harness the Omnigent host runs reaches it
# through its shell tool. The CLI contract (JSON shape, exit codes) is the
# header of _paperless-lookup/paperless-lookup.py. Why a CLI rather than an
# MCP server, the reader account, the token and the dev-to-prod move:
# docs/runbooks/paperless-lookup.md.
{ hostSpecs, ... }:
{
  flake.modules.homeManager.paperless-lookup =
    { config, pkgs, ... }:
    let
      instance = hostSpecs.hpp-1;
      # paperless-ngx.nix's vhost name. There is no cross-host endpoint
      # contract (`myServiceEndpoints` is host-local), so it is restated.
      url = "https://paperless-ngx.${instance.serverDomain}";
      tokenPath = "${config.xdg.configHome}/sops-nix/secrets/paperless-lookup-api-token";

      # doCheck = false: ruff (git-hooks.nix) is the single Python authority,
      # as with wealthsimple-convert.
      lookup = pkgs.writers.writePython3Bin "paperless-lookup" {
        doCheck = false;
      } (builtins.readFile ./_paperless-lookup/paperless-lookup.py);

      wrapper = pkgs.writeShellApplication {
        name = "paperless-lookup";
        text = ''
          export PAPERLESS_LOOKUP_URL="''${PAPERLESS_LOOKUP_URL:-${url}}"
          export PAPERLESS_LOOKUP_TOKEN_FILE="''${PAPERLESS_LOOKUP_TOKEN_FILE:-${tokenPath}}"
          exec ${lookup}/bin/paperless-lookup "$@"
        '';
      };
    in
    {
      sops.secrets."paperless-lookup/api_token".path = tokenPath;

      home.packages = [ wrapper ];
    };
}
