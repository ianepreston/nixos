# llm-caddy-auth - hands caddy the llama-server bearer token
#
# Shared by both llama-server routes (modules/apps/llm.nix for the local
# instance, modules/apps/llm-terra.nix for terra's). Both set
# `upstreamBearerEnvVar = "LLAMA_API_KEY"`, so both need the same variable
# in caddy's environment — and amos1 imports both at once, which is why
# this can't just live in one of them.
#
# One key covers both instances: `myLlamaCpp` reads `llama-cpp/api_key`
# from llm.yaml wherever it runs, so terra's llama-server and amos1's
# enforce the same token and caddy injects the same value for either
# route. Worth knowing before assuming the two endpoints are isolated —
# a client holding the key can reach both. The coding sandbox has its own
# key (`llama-cpp/sandbox_api_key`, #998). amos1's llama-server accepts it
# itself, so on `llm` caddy only checks that a header is present. terra's
# Basalt takes one key, so the `llm-terra` route checks both tokens and
# forwards the primary one (#1232); that is what LLAMA_SANDBOX_API_KEY is
# for here.
#
# Stacked as a second EnvironmentFile rather than merged into caddy.nix's
# own template: this belongs to the llm modules, and `EnvironmentFile` is
# a list, so an app can contribute one without caddy.nix growing an
# option surface for it. restartUnits goes on the template only (see
# docs/agents/app-state.md) — sops-nix re-renders it whenever the secret rotates.
{ inputs, ... }:
{
  # `key` makes the module system dedupe this when both llm.nix and
  # llm-terra.nix import it on the same host. Without it each import is
  # treated as a distinct module and caddy ends up with the same
  # EnvironmentFile listed twice — harmless, but noise in the unit.
  flake.modules.nixos.llm-caddy-auth = {
    key = "llm-caddy-auth";
    imports = [
      (
        { config, ... }:
        {
          sops = {
            secrets."llama-cpp/api_key".sopsFile = "${inputs.nix-secrets}/sops/llm.yaml";
            secrets."llama-cpp/sandbox_api_key".sopsFile = "${inputs.nix-secrets}/sops/llm.yaml";

            templates."llm-caddy.env" = {
              content = ''
                LLAMA_API_KEY=${config.sops.placeholder."llama-cpp/api_key"}
                LLAMA_SANDBOX_API_KEY=${config.sops.placeholder."llama-cpp/sandbox_api_key"}
              '';
              owner = "caddy";
              restartUnits = [ "caddy.service" ];
            };
          };

          systemd.services.caddy.serviceConfig.EnvironmentFile = [
            config.sops.templates."llm-caddy.env".path
          ];
        }
      )
    ];
  };
}
