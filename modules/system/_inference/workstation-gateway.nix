# The workstation view of one server's LLM gateway, published as
# `flake.lib.workstationLlmGateway` (modules/flake/lib.nix): the server the
# workstations' agents and operator tasks reach every inference backend
# through, with the routes and credential references its `myLlmGateway`
# publishes (modules/apps/llm-gateway.nix). See README.md, "The workstation
# gateway".
#
# `routes` has one entry per `backends` host (the inferenceFleet hosts), each
# that server's route unchanged; reading a backend the server does not front
# fails naming the server. It reads nothing of the server but `myLlmGateway`,
# and of the fleet nothing but its host names, so the dependency runs
# producer -> inferenceFleet -> gateway -> this view -> clients.
{ lib }:
{
  host,
  backends,
  nixosConfigurations,
}:
let
  fail = message: throw "workstationLlmGateway: ${message}";
  configuration =
    nixosConfigurations.${host}
      or (fail "the selected gateway server ${host} is not in nixosConfigurations");
  gateway =
    configuration.config.myLlmGateway
      or (fail "the selected gateway server ${host} does not import the llm-gateway module, so it publishes no myLlmGateway");
in
if gateway.routes == { } then
  fail "the selected gateway server ${host} fronts no backends; set its myLlmGateway.backends"
else
  {
    inherit host;
    routes = lib.genAttrs backends (
      backend:
      gateway.routes.${backend}
        or (fail "${host}'s gateway publishes no route for inference host ${backend}; add it to ${host}'s myLlmGateway.backends")
    );
    inherit (gateway) credential;
  }
