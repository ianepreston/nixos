# Contract checks for `flake.lib.inferenceFleet`
# (modules/system/_inference/fleet.nix). Evaluation only; the report is empty
# when all hold:
#   - the fleet evaluates standalone with every field forced, so an
#     evaluation cycle through it fails here;
#   - its hosts are exactly the configurations publishing
#     `myInference.published`, each entry is that contract unchanged plus a
#     non-null `lanAddress`, and no contract key is shadowed by it;
#   - guard: in the flake rebuilt with the fleet replaced by a throw on every
#     route a module reaches it by, each publishing host publishes the same
#     contract, so nothing feeding `published` reads the fleet;
#   - the guard catches a producer reading the fleet through each route
#     (`routeReaders`), and those readers leave `published` unchanged when
#     the fleet is harmless, so the throw is what fails them;
#   - in the flake rebuilt with probes that read each host's own entry
#     through every route, outside `published`, each publishing host
#     publishes the same contract and every probe reads back its entry: a
#     host consuming its own entry is no cycle.
{
  inputs,
  hostSpecs,
  lib,
  ...
}:
let
  fleet = inputs.self.lib.inferenceFleet;
  publishers = lib.filterAttrs (
    _: configuration: (configuration.config.myInference.published or null) != null
  ) inputs.self.nixosConfigurations;
  publishedJson = configuration: builtins.toJSON configuration.config.myInference.published;
  show = lib.concatStringsSep ", ";
  homeUser = host: hostSpecs.${host}.username;
  hasHome =
    host:
    let
      configuration = publishers.${host};
    in
    configuration.options ? home-manager && configuration.config.home-manager.users ? ${homeUser host};

  hostProblems =
    lib.optional (lib.attrNames fleet != lib.attrNames publishers)
      "inferenceFleet has hosts ${show (lib.attrNames fleet)}; the configurations publishing myInference.published are ${show (lib.attrNames publishers)}";

  entryProblems = lib.concatLists (
    lib.mapAttrsToList (
      host: entry:
      let
        published = publishers.${host}.config.myInference.published;
      in
      lib.optional (
        published ? lanAddress
      ) "${host}: myInference.published has a `lanAddress` key, which the fleet entry overrides"
      ++ lib.optional (
        builtins.toJSON (removeAttrs entry [ "lanAddress" ]) != publishedJson publishers.${host}
      ) "${host}: the inferenceFleet entry departs from its myInference.published"
      ++
        lib.optional (entry.lanAddress == null)
          "${host}: publishes myInference.published but hostSpecs.${host}.lanAddress is null, so no other host can address it"
    ) (lib.intersectAttrs publishers fleet)
  );

  # The flake evaluated again from its own modules plus `extraModules`, with
  # `self` its own outputs, as flake.nix evaluates it. Given `fleetOverride`,
  # `config.flake.lib` and so `self.lib` carry that fleet instead, which
  # every route to it sees: a flake-parts module's captured `inputs.self` or
  # `config.flake.lib`, and the NixOS and Home Manager `inputs` arguments,
  # which mkNixosHost and the base profile pass on from the captured
  # `inputs`.
  rebuild =
    {
      extraModules ? [ ],
      fleetOverride ? null,
    }:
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
            ]
            ++ lib.optional (fleetOverride != null) {
              # The other exports stay the original flake's.
              # workstationLlmGateway reads the fleet only through its
              # server's gateway routes, so a producer reading it would
              # cycle in the flake itself; the workstation-llm-gateway
              # check guards it with its own rebuild.
              flake.lib = lib.mkForce (inputs.self.lib // { inferenceFleet = fleetOverride.fleet; });
            }
            ++ extraModules;
          };
      rebuiltSelf = inputs.self // outputs;
    in
    outputs;
  guardFleet = throw "inference-fleet: a module feeding myInference.published reads flake.lib.inferenceFleet; the dependency runs from producer to fleet only";

  guarded = rebuild { fleetOverride.fleet = guardFleet; };
  guardProblems = lib.concatLists (
    lib.mapAttrsToList (
      host: configuration:
      lib.optional (
        publishedJson guarded.nixosConfigurations.${host} != publishedJson configuration
      ) "${host}: myInference.published changes in the guarded rebuild"
    ) publishers
  );

  # Each makes `myInference.published` depend on the fleet, read through
  # one route, without changing its value: an empty adapter list
  # contributed only once the fleet evaluates.
  dependOn =
    lib: options: read:
    lib.optionalAttrs (options ? myInference) {
      myInference.adapters = lib.mkIf (builtins.seq read true) [ ];
    };
  routeReaders = {
    captured-inputs =
      { inputs, ... }:
      {
        flake.modules.nixos.base =
          { lib, options, ... }:
          {
            config = dependOn lib options inputs.self.lib.inferenceFleet;
          };
      };
    flake-lib =
      { config, ... }:
      {
        flake.modules.nixos.base =
          { lib, options, ... }:
          {
            config = dependOn lib options config.flake.lib.inferenceFleet;
          };
      };
    nixos-inputs = {
      flake.modules.nixos.base =
        {
          inputs,
          lib,
          options,
          ...
        }:
        {
          config = dependOn lib options inputs.self.lib.inferenceFleet;
        };
    };
    home-manager-inputs = {
      flake.modules.nixos.base =
        {
          config,
          hostSpec,
          lib,
          options,
          ...
        }:
        {
          config = lib.mkMerge [
            {
              home-manager.sharedModules = [
                (
                  { inputs, lib, ... }:
                  {
                    options.inferenceFleetRead = lib.mkOption {
                      type = lib.types.raw;
                      internal = true;
                    };
                    config.inferenceFleetRead = inputs.self.lib.inferenceFleet;
                  }
                )
              ];
            }
            (dependOn lib options config.home-manager.users.${hostSpec.username}.inferenceFleetRead)
          ];
        };
    };
  };
  # A publishing host with a Home Manager user, so every route applies.
  subject = lib.head (lib.filter hasHome (lib.attrNames publishers));
  routeProblems =
    lib.concatLists (
      lib.mapAttrsToList (
        route: reader:
        lib.optional
          (builtins.tryEval (
            publishedJson
              (rebuild {
                extraModules = [ reader ];
                fleetOverride.fleet = guardFleet;
              }).nixosConfigurations.${subject}
          )).success
          "the guard misses ${subject}'s myInference.published reading the fleet through ${route}"
      ) routeReaders
    )
    ++
      lib.optional
        (
          publishedJson
            (rebuild {
              extraModules = lib.attrValues routeReaders;
              fleetOverride.fleet = { };
            }).nixosConfigurations.${subject} != publishedJson publishers.${subject}
        )
        "the route readers change ${subject}'s myInference.published with a harmless fleet, so the guard's failures on them prove nothing";

  # Each publishing host's own entry, read outside `published`.
  probeFile = route: "inference-fleet-probe/${route}";
  probeVariable = "INFERENCE_FLEET_PROBE";
  ownEntry = entries: hostSpec: builtins.toJSON entries.${hostSpec.hostName};
  probeRoutes = [
    "captured-inputs"
    "flake-lib"
    "nixos-inputs"
  ];
  probed = rebuild {
    extraModules = [
      (
        { inputs, ... }:
        {
          flake.modules.nixos.base =
            { hostSpec, ... }:
            {
              environment.etc.${probeFile "captured-inputs"}.text =
                ownEntry inputs.self.lib.inferenceFleet hostSpec;
            };
        }
      )
      (
        { config, ... }:
        {
          flake.modules.nixos.base =
            { hostSpec, ... }:
            {
              environment.etc.${probeFile "flake-lib"}.text = ownEntry config.flake.lib.inferenceFleet hostSpec;
            };
        }
      )
      {
        flake.modules.nixos.base =
          { inputs, hostSpec, ... }:
          {
            environment.etc.${probeFile "nixos-inputs"}.text = ownEntry inputs.self.lib.inferenceFleet hostSpec;
            home-manager.sharedModules = [
              (
                { inputs, ... }:
                {
                  home.sessionVariables.${probeVariable} = ownEntry inputs.self.lib.inferenceFleet hostSpec;
                }
              )
            ];
          };
      }
    ];
  };
  probeProblems = lib.concatLists (
    lib.mapAttrsToList (
      host: configuration:
      let
        inherit (probed.nixosConfigurations.${host}) config;
        expected = builtins.toJSON fleet.${host};
      in
      lib.optional (
        publishedJson probed.nixosConfigurations.${host} != publishedJson configuration
      ) "${host}: myInference.published changes when the host's own settings read its fleet entry"
      ++ map (route: "${host}: reading its own fleet entry through ${route} got a different value") (
        lib.filter (route: config.environment.etc.${probeFile route}.text != expected) probeRoutes
      )
      ++ lib.optional (
        hasHome host
        && config.home-manager.users.${homeUser host}.home.sessionVariables.${probeVariable} != expected
      ) "${host}: reading its own fleet entry through home-manager-inputs got a different value"
    ) publishers
  );

  # Forcing the whole fleet first: a cycle through it fails before any report.
  problems = builtins.seq (builtins.toJSON fleet) (
    hostProblems ++ entryProblems ++ guardProblems ++ routeProblems ++ probeProblems
  );
  report = lib.concatMapStrings (p: "${p}\n") problems;
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.inference-fleet =
        pkgs.runCommand "inference-fleet"
          {
            passAsFile = [ "report" ];
            inherit report;
          }
          ''
            ${
              if problems == [ ] then
                ''echo "inferenceFleet: hosts ${show (lib.attrNames fleet)}; guarded routes ${show (lib.attrNames routeReaders)}"''
              else
                ''cat "$reportPath"; exit 1''
            }
            touch "$out"
          '';
    };
}
