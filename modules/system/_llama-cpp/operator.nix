# llama.cpp's `myInference.published`: what operator tasks and the radar
# read instead of the router's own options, and read-only
# `myLlamaCpp.operator` / `myLlamaCpp.evalTargets` aliases of it.
{ config, lib, ... }:
let
  cfg = config.myLlamaCpp;
  inference = import ../_inference/common.nix { inherit lib; };

  # The radar consumes this compact contract instead of `models`, which
  # is an implementation surface for llama-server. The mechanical fields
  # are derived from the incumbent's entry so a cache, context or offload
  # change cannot drift from the evaluation assumptions.
  evaluationExport = inference.mkEvaluationExport {
    inherit (cfg) evaluation models;
    sizing = model: {
      contextTokens = model.ctxSize;
      inherit (model)
        cacheTypeK
        cacheTypeV
        nGpuLayers
        nCpuMoeLayers
        ;
    };
  };

  alias =
    attr:
    inference.publishedAlias {
      prefix = "myLlamaCpp";
      enabled = cfg.enable;
      inherit (config.myInference) published;
      inherit attr;
    };
in
{
  imports = [ ../_inference/published.nix ];

  options.myLlamaCpp = {
    evalTargets = alias "evalTargets";
    operator = alias "operator";
  };

  config = lib.mkIf cfg.enable {
    myInference.adapters = lib.singleton {
      engine = "llama-cpp";
      # The env file's LLAMA_API_KEY lists both keys (nixos.nix).
      acceptsMultipleKeys = true;
      inherit (cfg) cudaCapabilities;
      evalTargets = evaluationExport;
      operator = {
        platform = "linux";
        cacheDirectory = "/var/lib/llama-cpp/models";
        apiKeyFile = config.sops.templates."llama-cpp.env".path;
        apiKeyFormat = "env";
        apiKeyEnvVar = "LLAMA_API_KEY";
        inherit (cfg) port;
        baseUrl = "http://127.0.0.1:${toString cfg.port}/v1";
        models = lib.attrNames cfg.models;
        thinkingLevelMaps = lib.foldl' (acc: x: acc // x) { } (
          lib.mapAttrsToList (
            name: model: lib.genAttrs ([ name ] ++ model.aliases) (_: model.thinkingLevelMap)
          ) (lib.filterAttrs (_: model: model.thinkingLevelMap != { }) cfg.models)
        );
      };
    };
  };
}
