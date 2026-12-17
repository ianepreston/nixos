# The VictoriaMetrics `redis` job renders exactly the contributed
# `myObservability.redisScrapeTargets` (modules/system/observability-options.nix).
#
# Each case extends tests-server, which carries every Redis-owning app, and
# compares the complete rendered job and every redisScrapeTargets assertion
# message with the expected ones:
#   - enabled: the three app servers render with their stable labels and the
#     exporter relabeling;
#   - disabled / socket-only: a server that is off or has no TCP port
#     contributes no target;
#   - collisions: a shared label or URL fails with every claimant named.
# Every case is its own check, `redis-scrape-targets-<case>`, so a failure
# names its case and the evaluations run independently.
{ inputs, ... }:
{
  perSystem =
    {
      pkgs,
      lib,
      system,
      ...
    }:
    let
      base = inputs.self.nixosConfigurations.tests-server;
      extend = module: (base.extendModules { modules = [ module ]; }).config;

      redisJob =
        cfg:
        lib.findSingle (
          job: job.job_name == "redis"
        ) null null cfg.services.victoriametrics.prometheusConfig.scrape_configs;
      # `assertion` first: the messages only evaluate when failing.
      failures =
        cfg:
        lib.sort lib.lessThan (
          lib.filter (lib.hasPrefix "myObservability.redisScrapeTargets") (
            map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions)
          )
        );

      target = port: label: {
        targets = [ "redis://127.0.0.1:${toString port}" ];
        labels.redis_instance = label;
      };
      authentik = target 6379 "default";
      manyfold = target 6380 "manyfold";
      paperless = target 6382 "paperless";
      job = static_configs: {
        job_name = "redis";
        metrics_path = "/scrape";
        inherit static_configs;
        relabel_configs = [
          {
            source_labels = [ "__address__" ];
            target_label = "__param_target";
          }
          {
            source_labels = [ "__param_target" ];
            target_label = "instance";
          }
          {
            target_label = "__address__";
            replacement = "127.0.0.1:${toString base.config.services.prometheus.exporters.redis.port}";
          }
        ];
      };
      claimants = lib.concatMapStringsSep ", " (n: "myObservability.redisScrapeTargets.${n}");

      cases = {
        enabled = {
          module = { };
          job = job [
            authentik
            manyfold
            paperless
          ];
        };

        disabled = {
          module.services.redis.servers.manyfold.enable = lib.mkForce false;
          job = job [
            authentik
            paperless
          ];
        };

        socket-only = {
          module.services.redis.servers.paperless.port = lib.mkForce 0;
          job = job [
            authentik
            manyfold
          ];
        };

        collisions = {
          module.myObservability.redisScrapeTargets = {
            fixture-label = {
              url = "redis://127.0.0.1:6399";
              instanceLabel = "manyfold";
            };
            fixture-url = {
              url = "redis://127.0.0.1:6382";
              instanceLabel = "fixture";
            };
          };
          job = job [
            authentik
            (target 6399 "manyfold")
            (target 6382 "fixture")
            manyfold
            paperless
          ];
          fail = [
            "myObservability.redisScrapeTargets: instanceLabel `manyfold` is claimed by ${
              claimants [
                "fixture-label"
                "manyfold"
              ]
            }; give each Redis target its own stable label."
            "myObservability.redisScrapeTargets: url `redis://127.0.0.1:6382` is claimed by ${
              claimants [
                "fixture-url"
                "paperless-ngx"
              ]
            }; only the module that declares that Redis server contributes its target."
          ];
        };
      };

      caseCheck =
        name: c:
        let
          cfg = extend c.module;
          got = {
            job = redisJob cfg;
            fail = failures cfg;
          };
          want = {
            inherit (c) job;
            fail = lib.sort lib.lessThan (c.fail or [ ]);
          };
          report = lib.optionalString (got != want) ''
            ${name}: rendered redis job or redisScrapeTargets assertions differ
              want: ${builtins.toJSON want}
              got:  ${builtins.toJSON got}'';
        in
        pkgs.runCommand "redis-scrape-targets-${name}"
          {
            passAsFile = [ "report" ];
            inherit report;
          }
          ''
            ${
              if report == "" then
                ''echo "redis-scrape-targets ${name} passed"''
              else
                ''cat "$reportPath"; exit 1''
            }
            touch "$out"
          '';
    in
    {
      checks = lib.optionalAttrs (system == "x86_64-linux") (
        lib.mapAttrs' (name: c: lib.nameValuePair "redis-scrape-targets-${name}" (caseCheck name c)) cases
      );
    };
}
