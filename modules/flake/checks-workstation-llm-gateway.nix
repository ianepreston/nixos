# Contract checks for `flake.lib.workstationLlmGateway`
# (modules/system/_inference/workstation-gateway.nix). Evaluation only; the
# report is empty when all hold:
#   - the export evaluates with every field forced, its routes are exactly
#     the inferenceFleet hosts and each is the selected server's published
#     route, and its credential is that server's;
#   - with synthetic configurations, selecting another server follows it,
#     a backend it does not front fails only when read, and an unknown
#     server, one without the gateway module and one fronting nothing fail;
#   - selecting a real server that fronts only part of the fleet (hpp-1)
#     yields its routes and fails on the backend it does not front;
#   - every workstation consumer (`consumers`) evaluates its local providers
#     from the export, terra its own backend included, with each provider's
#     base URL the export's route and its sops secret the export's
#     credential: no evaluation cycle through the gateway and the fleet;
#   - in the flake rebuilt with the export replaced by a fixture, those
#     consumers follow the fixture;
#   - guard: in the flake rebuilt with the export replaced by a throw, every
#     inference publisher and the selected server's gateway publish the same
#     values, so no producer reads the workstation selection.
{
  inputs,
  hostSpecs,
  lib,
  ...
}:
let
  build = import ../system/_inference/workstation-gateway.nix { inherit lib; };
  gateway = inputs.self.lib.workstationLlmGateway;
  fleet = inputs.self.lib.inferenceFleet;
  configurations = inputs.self.nixosConfigurations;
  json = builtins.toJSON;
  show = lib.concatStringsSep ", ";
  fails = value: !(builtins.tryEval (builtins.deepSeq value value)).success;

  # The NixOS workstations whose Home Manager renders the local providers.
  consumers = [
    "luna"
    "terra"
  ];
  homeOf =
    flake: host:
    flake.nixosConfigurations.${host}.config.home-manager.users.${hostSpecs.${host}.username};

  selected = configurations.${gateway.host}.config.myLlmGateway;
  exportProblems =
    lib.optional (lib.attrNames gateway.routes != lib.attrNames fleet)
      "the export's routes are for ${show (lib.attrNames gateway.routes)}; inferenceFleet hosts are ${show (lib.attrNames fleet)}"
    ++ lib.concatMap (
      backend:
      lib.optional (
        json gateway.routes.${backend} != json selected.routes.${backend}
      ) "the export's ${backend} route departs from ${gateway.host}'s myLlmGateway.routes.${backend}"
    ) (lib.attrNames (lib.intersectAttrs selected.routes gateway.routes))
    ++ lib.optional (
      json gateway.credential != json selected.credential
    ) "the export's credential departs from ${gateway.host}'s myLlmGateway.credential";

  # Synthetic servers: `wide` fronts both backends, `narrow` only `a`.
  route = name: {
    inherit name;
    host = "${name}.example.invalid";
    url = "https://${name}.example.invalid/v1";
    aliases = { };
  };
  credential = server: {
    envVar = "KEY";
    sopsFile = "/example.invalid/${server}.yaml";
    key = "${server}/key";
  };
  serverConfig = server: routes: {
    config.myLlmGateway = {
      inherit routes;
      credential = credential server;
    };
  };
  fixtureConfigurations = {
    wide = serverConfig "wide" {
      a = route "llm-a-wide";
      b = route "llm-b-wide";
    };
    narrow = serverConfig "narrow" { a = route "llm-a-narrow"; };
    empty = serverConfig "empty" { };
    plain.config = { };
  };
  select =
    host:
    build {
      inherit host;
      backends = [
        "a"
        "b"
      ];
      nixosConfigurations = fixtureConfigurations;
    };
  fixtureProblems =
    lib.optional (
      json (select "wide") != json {
        host = "wide";
        routes = {
          a = route "llm-a-wide";
          b = route "llm-b-wide";
        };
        credential = credential "wide";
      }
    ) "selecting fixture server wide does not yield its routes and credential"
    ++ lib.optional (
      json (select "narrow").routes.a != json (route "llm-a-narrow")
      || (select "narrow").host != "narrow"
      || json (select "narrow").credential != json (credential "narrow")
    ) "selecting fixture server narrow does not yield its route for a and its credential"
    ++ lib.optional (
      !fails (select "narrow").routes.b
    ) "a backend fixture server narrow does not front evaluates instead of failing"
    ++ lib.optional (
      lib.attrNames (select "narrow").routes != [
        "a"
        "b"
      ]
    ) "the routes of fixture server narrow are not keyed by every backend"
    ++ map (host: "selecting fixture server ${host} evaluates instead of failing") (
      lib.filter (host: !fails (select host).host) [
        "missing"
        "plain"
        "empty"
      ]
    );

  # A real server fronting only part of the fleet.
  partialHost = "hpp-1";
  partial = build {
    host = partialHost;
    backends = lib.attrNames fleet;
    nixosConfigurations = configurations;
  };
  partialRoutes = configurations.${partialHost}.config.myLlmGateway.routes;
  unfronted = lib.attrNames (removeAttrs fleet (lib.attrNames partialRoutes));
  partialProblems =
    lib.optional (
      unfronted == [ ]
    ) "${partialHost} fronts every fleet host, so it tests no missing route"
    ++ lib.concatMap (
      backend:
      lib.optional (
        json partial.routes.${backend} != json partialRoutes.${backend}
      ) "selecting ${partialHost} does not yield its ${backend} route"
    ) (lib.attrNames partialRoutes)
    ++ map (backend: "selecting ${partialHost} reads a route for ${backend}, which it does not front") (
      lib.filter (backend: !fails partial.routes.${backend}) unfronted
    );

  # Each consumer's local providers and sops secret against `expected`.
  # Local providers are the pi entries with a baseUrl; a credential-only
  # override of a built-in hosted provider (opencode-go) has none.
  consumerProblems =
    label: flake: expected:
    lib.concatMap (
      host:
      let
        home = homeOf flake host;
        localNames = lib.attrNames (lib.filterAttrs (_: p: p.baseUrl != null) home.myPi.providers);
      in
      lib.optional (
        localNames != lib.attrNames fleet
      ) "${label}: ${host}'s local pi providers are ${show localNames}, not the fleet"
      ++ lib.concatMap (
        backend:
        lib.optional (home.myPi.providers.${backend}.baseUrl != expected.routes.${backend}.url)
          "${label}: ${host}'s pi provider ${backend} is not the gateway route ${expected.routes.${backend}.url}"
        ++ lib.optional (
          !lib.hasInfix (json expected.routes.${backend}.url) (json home.myOpenCode.providers.${backend})
        ) "${label}: ${host}'s opencode provider ${backend} does not use the gateway route"
      ) (lib.attrNames (lib.intersectAttrs fleet home.myPi.providers))
      ++
        lib.optional
          ((home.sops.secrets.${expected.credential.key}.sopsFile or null) != expected.credential.sopsFile)
          "${label}: ${host} declares no sops secret ${expected.credential.key} from the gateway credential's file"
    ) consumers;

  # The flake evaluated again from its own modules with the export replaced,
  # as checks-inference-fleet.nix rebuilds it for the fleet. Every route a
  # module reads `flake.lib` by sees the replacement.
  rebuild =
    export:
    let
      outputs =
        inputs.flake-parts.lib.mkFlake
          {
            inputs = inputs // {
              self = rebuiltSelf;
            };
          }
          {
            imports = [
              (inputs.import-tree ../../modules)
              { flake.lib = lib.mkForce (inputs.self.lib // { workstationLlmGateway = export; }); }
            ];
          };
      rebuiltSelf = inputs.self // outputs;
    in
    outputs;

  fixture = {
    host = "fixture";
    routes = lib.mapAttrs (backend: _: route "llm-${backend}-fixture") fleet;
    credential = credential "fixture";
  };

  guarded = rebuild (
    throw "workstation-llm-gateway: a producer reads flake.lib.workstationLlmGateway; the dependency runs from gateway to workstation view only"
  );
  publishers = lib.filterAttrs (
    _: configuration: (configuration.config.myInference.published or null) != null
  ) configurations;
  guardProblems =
    lib.concatLists (
      lib.mapAttrsToList (
        host: configuration:
        lib.optional (
          json guarded.nixosConfigurations.${host}.config.myInference.published
          != json configuration.config.myInference.published
        ) "${host}: myInference.published changes when the workstation gateway export throws"
      ) publishers
    )
    ++ lib.optional (
      json {
        inherit (guarded.nixosConfigurations.${gateway.host}.config.myLlmGateway) routes credential;
      } != json { inherit (selected) routes credential; }
    ) "${gateway.host}: myLlmGateway changes when the workstation gateway export throws";

  # Forcing the whole export first: a cycle through it fails before any report.
  problems = builtins.seq (json gateway) (
    exportProblems
    ++ fixtureProblems
    ++ partialProblems
    ++ consumerProblems "flake" inputs.self gateway
    ++ consumerProblems "fixture rebuild" (rebuild fixture) fixture
    ++ guardProblems
  );
  report = lib.concatMapStrings (p: "${p}\n") problems;
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.workstation-llm-gateway =
        pkgs.runCommand "workstation-llm-gateway"
          {
            passAsFile = [ "report" ];
            inherit report;
          }
          ''
            ${
              if problems == [ ] then
                ''echo "workstationLlmGateway: ${gateway.host} fronting ${show (lib.attrNames gateway.routes)} for ${show consumers}"''
              else
                ''cat "$reportPath"; exit 1''
            }
            touch "$out"
          '';
    };
}
