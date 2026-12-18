# Contract checks for `myInference.published` (modules/system/_inference):
# every host that publishes it carries exactly the declared keys and an
# evaluation export of the contract's shape, every engine the contract names
# is published by some host (so both adapters are evaluated), enabling both
# adapters fails the one-adapter assertion, and malformed exports fail the
# shape check and its assertion. Evaluation only; the report is empty when
# all hold.
{ inputs, lib, ... }:
let
  inference = import ../system/_inference/common.nix { inherit lib; };
  declaredKeys = type: lib.remove "_module" (lib.attrNames (type.getSubOptions [ ]));
  contractOptions = inference.publishedType.getSubOptions [ ];
  topKeys = declaredKeys inference.publishedType;
  operatorKeys = declaredKeys contractOptions.operator.type;
  engines = contractOptions.engine.type.functor.payload.values;

  published = lib.mapAttrs (_: host: host.config.myInference.published) (
    lib.filterAttrs (
      _: host: (host.config.myInference.published or null) != null
    ) inputs.self.nixosConfigurations
  );
  show = lib.concatStringsSep ", ";

  keyProblems = lib.concatLists (
    lib.mapAttrsToList (
      host: p:
      let
        problems =
          lib.optional (
            lib.attrNames p != topKeys
          ) "${host}: myInference.published has keys ${show (lib.attrNames p)}; declared ${show topKeys}"
          ++
            lib.optional (lib.attrNames p.operator != operatorKeys)
              "${host}: myInference.published.operator has keys ${show (lib.attrNames p.operator)}; declared ${show operatorKeys}";
      in
      # Forcing every value fails on a field an adapter leaves undefined.
      builtins.seq (builtins.toJSON p) problems
    ) published
  );
  shapeProblems = lib.concatLists (
    lib.mapAttrsToList (
      host: p: map (m: "${host}: ${m}") (inference.evalTargetsProblems p.engine p.evalTargets)
    ) published
  );
  coverageProblems = map (engine: "no host publishes engine ${engine}") (
    lib.filter (engine: !lib.any (p: p.engine == engine) (lib.attrValues published)) engines
  );

  # Both real adapter modules, both enabled. Only `assertions` is read, so
  # the NixOS options their service configuration sets stay undeclared.
  bothEnabled = lib.evalModules {
    modules = [
      inputs.self.modules.nixos.llama-cpp
      inputs.self.modules.nixos.basalt
      {
        options.assertions = lib.mkOption {
          type = lib.types.listOf lib.types.unspecified;
          default = [ ];
        };
        config = {
          _module.check = false;
          _module.args.pkgs = throw "checks-inference: the adapter evaluation reads no package";
          myLlamaCpp.enable = true;
          myBasalt.enable = true;
        };
      }
    ];
  };
  # `assertion` first: some messages only evaluate when failing.
  oneAdapterFailures = lib.filter (lib.hasPrefix "myInference: ") (
    map (a: a.message) (lib.filter (a: !a.assertion) bothEnabled.config.assertions)
  );
  assertionProblems =
    lib.optional (lib.length oneAdapterFailures != 1)
      "enabling both adapters produced ${toString (lib.length oneAdapterFailures)} one-adapter assertion failures, not 1";

  # Malformed exports and the shape check's complete verdict on each.
  target = {
    role = "generalist";
    modalities = [ "text" ];
    incumbent = "owner/model:Q4_K_M";
    contextTokens = 32768;
    cacheTypeK = "q8_0";
    cacheTypeV = "q8_0";
    nGpuLayers = 99;
    nCpuMoeLayers = 0;
  };
  export = {
    residentBudgetMiB = 7680;
    targets.text = target;
  };
  shapeCases = {
    llama-cpp-export = {
      engine = "llama-cpp";
      evalTargets = export;
      want = [ ];
    };
    basalt-export = {
      engine = "basalt";
      evalTargets = export // {
        engine = "basalt";
      };
      want = [ ];
    };
    empty-export = {
      engine = "llama-cpp";
      evalTargets = { };
      want = [
        "evalTargets: missing `residentBudgetMiB`"
        "evalTargets: missing `targets`"
      ];
    };
    target-missing-sizing-field = {
      engine = "llama-cpp";
      evalTargets = export // {
        targets.text = removeAttrs target [ "nCpuMoeLayers" ];
      };
      want = [ "evalTargets.targets.text: missing `nCpuMoeLayers`" ];
    };
    target-malformed-and-extra = {
      engine = "llama-cpp";
      evalTargets = export // {
        targets.text = target // {
          contextTokens = "32768";
          extra = true;
        };
      };
      want = [
        "evalTargets.targets.text: unexpected `extra`"
        "evalTargets.targets.text.contextTokens: malformed value"
      ];
    };
    basalt-missing-discriminator = {
      engine = "basalt";
      evalTargets = export;
      want = [ "evalTargets: missing `engine`" ];
    };
    discriminator-names-another-engine = {
      engine = "basalt";
      evalTargets = export // {
        engine = "llama-cpp";
      };
      want = [ "evalTargets.engine: malformed value" ];
    };
    llama-cpp-with-discriminator = {
      engine = "llama-cpp";
      evalTargets = export // {
        engine = "llama-cpp";
      };
      want = [ "evalTargets: unexpected `engine`" ];
    };
  };
  shapeCaseProblems = lib.concatLists (
    lib.mapAttrsToList (
      name: c:
      let
        got = inference.evalTargetsProblems c.engine c.evalTargets;
      in
      lib.optional (got != c.want) "shape case ${name}: want [${show c.want}], got [${show got}]"
    ) shapeCases
  );

  # The same check as the assertion a host's build fails on: an adapter
  # publishing `evalTargets = { }` through published.nix.
  emptyExport = lib.evalModules {
    modules = [
      ../system/_inference/published.nix
      {
        options.assertions = lib.mkOption {
          type = lib.types.listOf lib.types.unspecified;
          default = [ ];
        };
        config.myInference.adapters = lib.singleton {
          engine = "llama-cpp";
          acceptsMultipleKeys = true;
          cudaCapabilities = [ ];
          evalTargets = { };
          operator = {
            platform = "linux";
            cacheDirectory = "/fixture/cache";
            apiKeyFile = "/fixture/key";
            apiKeyFormat = "raw";
            port = 8080;
            baseUrl = "http://127.0.0.1:8080/v1";
            models = [ ];
            thinkingLevelMaps = { };
          };
        };
      }
    ];
  };
  emptyExportFailures = lib.filter (lib.hasPrefix "myInference.published: the evaluation export") (
    map (a: a.message) (lib.filter (a: !a.assertion) emptyExport.config.assertions)
  );
  emptyExportProblems =
    lib.optional (lib.length emptyExportFailures != 1)
      "an adapter publishing evalTargets = { } produced ${toString (lib.length emptyExportFailures)} export assertion failures, not 1";

  problems =
    keyProblems
    ++ shapeProblems
    ++ coverageProblems
    ++ assertionProblems
    ++ shapeCaseProblems
    ++ emptyExportProblems;
  report = lib.concatMapStrings (p: "${p}\n") problems;
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.inference-contract =
        pkgs.runCommand "inference-contract"
          {
            passAsFile = [ "report" ];
            inherit report;
          }
          ''
            ${
              if problems == [ ] then
                ''echo "myInference.published: ${toString (lib.length (lib.attrNames published))} hosts, engines ${show engines}"''
              else
                ''cat "$reportPath"; exit 1''
            }
            touch "$out"
          '';
    };
}
