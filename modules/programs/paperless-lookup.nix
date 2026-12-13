# Read-only Paperless lookup for agent shell tools. CLI/JSON contract:
# _paperless-lookup/paperless-lookup.py; operator setup: docs/runbooks/paperless-lookup.md.
{ hostSpecs, ... }:
{
  flake.modules.homeManager.paperless-lookup =
    { config, pkgs, ... }:
    let
      instance = hostSpecs.amos1;
      # paperless-ngx.nix's vhost name. There is no cross-host endpoint
      # contract (`myServiceEndpoints` is host-local), so it is restated.
      url = "https://paperless-ngx.${instance.serverDomain}";
      tokenPath = "${config.xdg.configHome}/sops-nix/secrets/paperless-lookup-api-token";

      # Python lint is owned by modules/flake/git-hooks.nix.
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
