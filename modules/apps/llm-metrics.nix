# llm-metrics - per-model llama-server usage into the textfile collector
#
# Answers "which model aliases actually earn their keep": per-model
# load state, prompt/generation tokens, throughput and observed context
# high-water, for every inference backend this host polls.
# modules/apps/llm-gateway.nix imports it and contributes one endpoint per
# backend in `myLlmGateway.pollMetrics`; a gateway that polls nothing
# runs no collector and has no LlamaMetricsStale rule.
#
# ## Why this is a textfile collector and not a scrape target
#
# The obvious shape — point VictoriaMetrics at llama-server's `/metrics`
# — is actively harmful under router mode, for four separate reasons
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
#    awake child still resets its idle clock every minute, so no model
#    would ever sleep.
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
# exception: a backed-off child still `loaded` more than its own
# `--sleep-idle-seconds` + 90 s after the pause can only be awake
# because clients keep using it, so it is read again then — otherwise a
# steadily busy model's counters would freeze until it finally slept
# (WAKE_MARGIN in the collector). That inference holds only while this
# collector is the child's sole reader, which is why each backend has
# exactly one poller fleet-wide (`myLlmGateway.pollMetrics`). The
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
# modules/apps/{valheim,mylar3,sabnzbd}.nix; the liveness check is
# `LlamaMetricsStale` below, which is why this unit is deliberately *not*
# in myObservability.monitoredSystemdUnits — a stale `.prom` covers more
# failure modes than a failed unit does.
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
# are small tails, and the question this feeds ("is this alias worth its
# disk") is comparative, not exact.
#
# A llama.cpp router can publish a phantom row with an empty `alias`: the
# cache scan naming a configured `:UD-…` file a second time (see the cache
# section in modules/system/_llama-cpp/README.md). Nothing routes to it, so
# it sits permanently `unloaded`. That is the correct reading of a name
# nobody should use, not a gap in coverage.
#
# terra runs Basalt instead (`engine = "basalt"`), whose counters
# live in its router process and persist across unloads in its totals
# file, so for it the numbers are cumulative and complete.
_: {
  flake.modules.nixos.llm-metrics =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.myLlmMetrics;
      # The key every gateway route accepts, which the routers enforce on
      # the metrics paths too. llm-gateway.nix imports this module.
      credential = config.myLlmGateway.credential;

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
                  Which server answers there. Basalt serves every
                  model's counters from its router process, whatever
                  the model's state. Reading them neither loads a model
                  nor resets its idle clock, so the collector reads
                  them without back-off. Its `basalt_*` series are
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
          Contributed by modules/apps/llm-gateway.nix, one per
          `myLlmGateway.pollMetrics` host.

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

        # Read directly by the oneshot (which runs as root) rather than
        # through a template: there is no env file to render and no unit
        # to restart on rotation, since the next timer firing picks up the
        # new value on its own.
        sops.secrets.${credential.key}.sopsFile = credential.sopsFile;

        # The collector's per-model memory (see the header) is disposable:
        # losing it costs one or two extra reads. See myAppStateAudit in
        # modules/system/app-state.nix.
        myAppStateAudit.exemptions.llama-metrics = {
          unit = "llama-metrics.service";
          directories = [ "/var/lib/llama-metrics" ];
          disposition = "disposable";
          reason = "Holds only the collector's per-model backoff and sampling memory; losing it costs one or two extra reads.";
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
              "API_KEY_FILE=${config.sops.secrets.${credential.key}.path}"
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
    };
}
