# llm-metrics - per-model llama-server usage into the textfile collector
#
# Answers "which model aliases actually earn their keep" (#553): per-model
# load state, prompt/generation tokens, throughput and observed context
# high-water, for every llama-server this host can reach. Shared by both
# llama-server routes the way modules/apps/llm-caddy-auth.nix is —
# modules/apps/llm.nix contributes this host's own router,
# modules/apps/llm-terra.nix contributes terra's, and amos1 carries both.
#
# ## Why this is a textfile collector and not a scrape target
#
# The obvious shape — point VictoriaMetrics at llama-server's `/metrics`
# — is actively harmful under router mode, for three separate reasons
# found in the b9190 source (`tools/server/`):
#
# 1. **The router has no metrics of its own.** `routes.get_metrics` is
#    wired to `models_routes->proxy_get`, so `GET /metrics` is routed by
#    the `?model=` query param exactly like a completion request. With no
#    param it is a flat `400 model name is missing from the request`.
#
# 2. **A scrape would load models.** `models_autoload` defaults to true,
#    so `/metrics?model=X` against an *unloaded* model spawns a child and
#    pulls the GGUF into VRAM. Every request below therefore carries
#    `autoload=false`, which downgrades that to a 400.
#
# 3. **A scrape would defeat idle eviction.** `get_metrics` builds its
#    response with `create_response()` (no `bypass_sleep`, unlike
#    `/health`), which calls `queue_tasks.wait_until_no_sleep()` — i.e.
#    scraping a *sleeping* child wakes it and reloads its weights. A 30 s
#    scrape interval against a 300 s `sleepIdleSeconds` would pin a model
#    resident forever, which on amos1 means permanently holding VRAM that
#    Jellyfin's NVENC transcoding needs (see modules/hosts/amos1.nix).
#
# 4. **A scrape keeps an awake model awake, too.** `/metrics` is a
#    queued `SERVER_TASK_TYPE_METRICS` task, and `server_queue::start_loop`
#    sets `time_last_task` after every task it processes; sleep needs
#    `now - time_last_task >= sleepIdleSeconds`. So reading only `loaded`
#    models (the answer to 3) is not enough: a once-a-minute read of an
#    awake child still resets its idle clock every minute, and from
#    2026-09-05 until #1010 no model on either router ever slept.
#
# So the child's `/metrics` can only be read when the router says that
# model is `loaded` (awake), and only while it is doing something:
# nothing but a real client request may wake a model or keep it awake.
# That is a decision, not a scrape, hence the exporter below. It reads
# the router's `/v1/models` for state and reaches for `/metrics`
# only on models that are already awake. Once two consecutive reads of
# the same child show no counter movement, it stops reading that child
# and republishes the last values (`llama_model_scrape_paused 1`) until
# the router reports it asleep, replaced (a new child port in
# `status.args`), or gone. A model therefore sleeps at most about two
# timer ticks later than `sleepIdleSeconds` after its last request. One
# exception: a backed-off child still `loaded` more than twice its own
# `--sleep-idle-seconds` + 90 s after the pause can only be awake
# because clients keep using it, so it is read again then — otherwise a
# steadily busy model's counters would freeze until it finally slept.
# (Twice, so that terra's two collectors can't keep each other's
# re-reads going; see WAKE_MARGIN in the collector.) The
# per-model memory this needs lives in the unit's StateDirectory; it is
# disposable (losing it costs one or two extra reads), so it is neither
# preserved nor backed up.
#
# The same shape also solves terra: it is a desktop that gets powered
# off, and a real scrape target for it would trip `InstanceDown` every
# time it sleeps. Polled from here, terra being off is just
# `llama_server_up{llama_server="terra"} 0`.
#
# Publishing through node_exporter's textfile collector follows
# modules/apps/{valheim,mylar3,sabnzbd}.nix; the liveness check on the
# checker is `LlamaMetricsStale` in modules/system/victoriametrics.nix
# (which is why this unit is deliberately *not* in that file's systemd
# unit-include regex — a stale `.prom` covers more failure modes than a
# failed unit does).
#
# ## What the numbers mean
#
# The counters live in the *child* process, so they reset when a model is
# evicted (`--models-max 1`, i.e. whenever a different model is asked
# for) but survive a sleep/wake cycle: `server_metrics` is a member of
# `server_context_impl`, `metrics.init()` runs only on the first load,
# and the sleep path's `destroy()` frees the model and context without
# touching it (checked against b9190). `increase()` over a window is
# therefore the honest way to read them; an absolute total is not.
#
# Sampling is also lossy by construction, in two ways. Tokens a model
# serves between the last read and its eviction are never observed. And
# while a model is backed off (hazard 4), a request that arrives before
# it sleeps shows up late — on its next wake, or at the overdue re-read
# above; if a swap evicts it first, those tokens are lost outright. Both
# are small tails,
# and the question this feeds ("is this alias worth its disk") is
# comparative, not exact.
#
# A llama.cpp router can publish a phantom row with an empty `alias`: the
# cache scan naming a configured `:UD-…` file a second time (see the cache
# section in modules/system/_llama-cpp/README.md). Nothing routes to it, so
# it sits permanently `unloaded`. That is the correct reading of a name
# nobody should use, not a gap in coverage.
#
# terra runs Basalt instead (#1232, `engine = "basalt"`), whose counters
# live in its router process and persist across unloads in its totals
# file, so for it the numbers are cumulative and complete.
{ inputs, ... }:
{
  # `key` dedupes this when both llm.nix and llm-terra.nix import it on
  # the same host (amos1 does). Without it the module system treats each
  # import as distinct and the option declaration below collides with
  # itself. Same reasoning as llm-caddy-auth.nix.
  flake.modules.nixos.llm-metrics = {
    key = "llm-metrics";
    imports = [
      (
        {
          config,
          lib,
          pkgs,
          ...
        }:
        let
          cfg = config.myLlmMetrics;

          # Shared node_exporter textfile-collector drop dir; see
          # modules/system/observability-options.nix.
          textfileDir = config.myObservability.nodeExporterTextfileDirectory;

          endpointsFile = pkgs.writeText "llama-endpoints.json" (
            builtins.toJSON (
              lib.mapAttrs (_: e: {
                url = "http://${e.host}:${toString e.port}";
                inherit (e) engine;
              }) cfg.endpoints
            )
          );

          # doCheck = false: skip writePython3's built-in flake8 pass. ruff
          # (ruff check + ruff format --check in modules/flake/git-hooks.nix)
          # is the single Python authority for tracked sources like this one.
          # flake8 here also actively conflicts — its --ignore clobbers flake8's
          # defaults, re-enabling W503, which ruff-format deliberately produces.
          exporter = pkgs.writers.writePython3 "llama-metrics" {
            doCheck = false;
          } (builtins.readFile ./_llm-metrics/collector.py);
        in
        {
          options.myLlmMetrics.endpoints = lib.mkOption {
            type = lib.types.attrsOf (
              lib.types.submodule {
                options = {
                  host = lib.mkOption {
                    type = lib.types.str;
                    description = "Host the llama-server router listens on, as this host reaches it.";
                  };
                  port = lib.mkOption {
                    type = lib.types.port;
                    description = "Port the llama-server router listens on.";
                  };
                  engine = lib.mkOption {
                    type = lib.types.enum [
                      "llama-cpp"
                      "basalt"
                    ];
                    default = "llama-cpp";
                    description = ''
                      Which server answers there. Basalt (terra, #1232)
                      serves every model's counters from its router
                      process, whatever the model's state, and reading
                      them neither loads a model nor resets its idle
                      clock, so none of the llama.cpp hazards below apply
                      and there is no back-off. Its `basalt_*` series are
                      renamed onto the same `llama_*` names.
                    '';
                  };
                };
              }
            );
            default = { };
            description = ''
              llama-server routers this host should publish metrics for,
              keyed by the name that lands in the `llama_server` label.
              Contributed by the route modules that already know an
              endpoint exists — `llm.nix` for this host's own router,
              the route module for a remote router.

              Reachability is the only requirement: nothing here has to
              run locally, and an endpoint that is down publishes
              `llama_server_up 0` rather than failing the run.
            '';
          };

          config = lib.mkIf (cfg.endpoints != { }) {
            myObservability.metricRuleGroups.llm.groups = [
              {
                name = "llm";
                rules = [
                  {
                    # A sleeping model and a powered-off terra are normal;
                    # this checks the textfile publisher itself instead.
                    alert = "LlamaMetricsStale";
                    expr = ''time() - node_textfile_mtime_seconds{file="${textfileDir}/llama.prom"} > 900'';
                    for = "10m";
                    labels.severity = "warning";
                    annotations = {
                      summary = "llama-server metrics are stale on {{ $labels.instance }}";
                      description = "llama.prom has not been rewritten for {{ $value | humanizeDuration }} on {{ $labels.instance }}, so the LLM dashboard is showing frozen per-model usage. Check llama-metrics.service and its timer.";
                    };
                  }
                ];
              }
            ];

            # Same key the routers enforce, from llm.yaml — see
            # modules/system/llama-cpp.nix for why one key covers the
            # fleet. Read directly by the oneshot (which runs as root)
            # rather than through a template: there is no env file to
            # render and no unit to restart on rotation, since the next
            # timer firing picks up the new value on its own.
            sops.secrets."llama-cpp/api_key" = {
              sopsFile = "${inputs.nix-secrets}/sops/llm.yaml";
            };

            # The collector's per-model memory (see the header). Not
            # preserved; see myAppStateAudit in modules/system/app-state.nix.
            myAppStateAudit.exemptions.llama-metrics = {
              unit = "llama-metrics.service";
              directories = [ "/var/lib/llama-metrics" ];
              disposition = "pending";
              reason = "Unreviewed since the #1024 StateDirectory audit found it; preserve it with `myAppState` or re-declare it `disposable` with the reason.";
            };

            systemd.services.llama-metrics = {
              description = "publish llama-server per-model usage to node_exporter textfile collector";
              serviceConfig = {
                Type = "oneshot";
                User = "root";
                ExecStart = exporter;
                StateDirectory = "llama-metrics";
                Environment = [
                  "TEXTFILE_OUT=${textfileDir}/llama.prom"
                  "ENDPOINTS_FILE=${endpointsFile}"
                  "API_KEY_FILE=${config.sops.secrets."llama-cpp/api_key".path}"
                ];
              };
            };

            systemd.timers.llama-metrics = {
              description = "Periodic llama-server per-model usage refresh";
              wantedBy = [ "timers.target" ];
              timerConfig = {
                OnBootSec = "2m";
                # Fast enough to catch a load/unload transition and to
                # sample a model's counters before an eviction takes them,
                # slow enough that a powered-off terra costs nothing.
                OnUnitActiveSec = "1m";
                AccuracySec = "10s";
                Unit = "llama-metrics.service";
              };
            };
          };
        }
      )
    ];
  };
}
