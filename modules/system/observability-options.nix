{ lib, ... }:
let
  inherit (lib) mkOption types;

  # Prometheus duration syntax (`30s`, `1h30m`), the form vmalert parses
  # for `interval` and `for`. Validated only; the string is rendered as
  # written.
  duration = types.strMatching "([0-9]+(ms|[smhdwy]))+";

  # `none` stays the platform Watchdog's own; a contributed rule alerts.
  severity = types.enum [
    "warning"
    "critical"
  ];

  rule = types.submodule {
    options = {
      alert = mkOption {
        type = types.nonEmptyStr;
        description = "Alert name; becomes the `alertname` label.";
      };
      expr = mkOption {
        type = types.nonEmptyStr;
        description = "The query: MetricsQL for a metric group, LogsQL for a log group.";
      };
      for = mkOption {
        type = types.nullOr duration;
        default = null;
        description = "How long `expr` must hold before the alert fires. Null leaves the key out of the rule.";
      };
      labels = mkOption {
        type = types.submodule {
          freeformType = types.attrsOf types.str;
          options.severity = mkOption {
            type = severity;
            description = "Alert severity.";
          };
        };
        description = "Alert labels: the required `severity` plus any further string labels.";
      };
      annotations = mkOption {
        type = types.submodule {
          freeformType = types.attrsOf types.str;
          options = {
            summary = mkOption {
              type = types.str;
              description = "One-line alert summary.";
            };
            description = mkOption {
              type = types.str;
              description = "Alert detail: what fired and where to look.";
            };
          };
        };
        description = "Alert annotations: the required `summary` and `description` plus any further string annotations.";
      };
    };
  };

  groupOptions = {
    name = mkOption {
      type = types.nonEmptyStr;
      description = "vmalert group name.";
    };
    interval = mkOption {
      type = types.nullOr duration;
      default = null;
      description = "Group evaluation interval. Null leaves the key out, so vmalert's global interval applies.";
    };
    rules = mkOption {
      type = types.listOf rule;
      description = "Alerting rules, in evaluation order.";
    };
    extend = mkOption {
      type = types.nullOr (
        types.submodule {
          options.beforeRule = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "Insert these rules before this platform alert; null appends them to the group.";
          };
        }
      );
      default = null;
      description = ''
        Explicitly extend a platform group of the same name, preserving its
        position and metadata. Null creates a new group instead. An extension
        must repeat the platform group's interval and datasource type exactly;
        its optional beforeRule must name an alert in that platform group.
        Empty platform groups are omitted after composition. Duplicate group
        owners or alert identities (name, expression and labels) within a
        group fail evaluation.
      '';
    };
  };

  # An unset optional key is dropped rather than rendered as `null`, so the
  # rule YAML carries only the keys a contributor wrote.
  withoutNulls = lib.filterAttrs (_: value: value != null);
  renderGroup =
    group:
    withoutNulls (
      group
      // {
        rules = map withoutNulls group.rules;
      }
      // lib.optionalAttrs (group.extend != null) { extend = withoutNulls group.extend; }
    );

  optionalField =
    type: description:
    mkOption {
      type = types.nullOr type;
      default = null;
      inherit description;
    };
  labelName = types.strMatching "[a-zA-Z_][a-zA-Z0-9_]*";
  relabel = types.submodule {
    options = {
      sourceLabels = optionalField (types.listOf labelName) "Input metric labels, joined by separator.";
      separator = optionalField types.str "Separator between source label values.";
      regex = optionalField types.str "Regular expression matched against the joined source labels.";
      targetLabel = optionalField types.nonEmptyStr "Destination label for a relabeling action.";
      replacement = optionalField types.str "Replacement value, including any regular-expression capture references.";
      modulus = optionalField types.ints.unsigned "Modulus for the hashmod action.";
      action = optionalField (types.enum [
        "replace"
        "keep"
        "drop"
        "hashmod"
        "labelmap"
        "labeldrop"
        "labelkeep"
        "lowercase"
        "uppercase"
        "keepequal"
        "dropequal"
      ]) "Prometheus relabeling action. Null uses the scraper's default.";
    };
  };
  renderRelabel =
    r:
    lib.mapAttrs' (
      name: value:
      lib.nameValuePair (
        {
          sourceLabels = "source_labels";
          targetLabel = "target_label";
        }
        .${name} or name
      ) value
    ) (withoutNulls r);

  # Both renderers share the same collision and extension semantics. Keep
  # composition metadata out of the YAML passed to vmalert/the scraper.
  require =
    condition: message: value:
    if condition then value else throw message;
  uniqueBy =
    context: key: entries:
    let
      collisions = lib.filterAttrs (_: claimants: lib.length claimants > 1) (lib.groupBy key entries);
    in
    require (collisions == { }) "${context}: duplicate ownership: ${
      lib.concatStringsSep "; " (
        lib.mapAttrsToList (
          name: claimants: "`${name}` claimed by ${lib.concatMapStringsSep ", " (c: c.owner) claimants}"
        ) collisions
      )
    }" entries;

  composeRuleGroups =
    surface: platform: contributions:
    let
      context = "myObservability.${surface}";
      owned = lib.concatLists (
        lib.mapAttrsToList (
          app: contribution:
          map (value: {
            owner = "${context}.${app}";
            inherit value;
          }) contribution.groups
        ) contributions
      );
      extensions = lib.filter (c: c.value ? extend) owned;
      platformOwned = map (value: {
        owner = "platform ${surface}";
        inherit value;
      }) platform;
      owners = uniqueBy context (c: c.value.name) (
        platformOwned ++ lib.filter (c: !(c.value ? extend)) owned
      );
      metadata =
        group:
        removeAttrs group [
          "rules"
          "extend"
        ];
      validateExtension =
        c:
        let
          group = lib.findFirst (g: g.name == c.value.name) null platform;
          anchor = c.value.extend.beforeRule or null;
        in
        require (group != null) "${c.owner}: cannot extend missing platform group `${c.value.name}`" (
          require (metadata group == metadata c.value)
            "${c.owner}: metadata differs from platform group `${group.name}`"
            (
              require (
                anchor == null || lib.any (r: r.alert == anchor) group.rules
              ) "${c.owner}: beforeRule `${toString anchor}` is absent from platform group `${group.name}`" true
            )
        );
      render =
        c:
        let
          group = c.value;
          additions = lib.filter (e: e.value.name == group.name) extensions;
          at =
            anchor:
            lib.concatMap (
              e:
              map (value: {
                inherit (e) owner;
                inherit value;
              }) e.value.rules
            ) (lib.filter (e: (e.value.extend.beforeRule or null) == anchor) additions);
          rules =
            lib.concatMap (
              value:
              at value.alert
              ++ [
                {
                  inherit (c) owner;
                  inherit value;
                }
              ]
            ) group.rules
            ++ at null;
        in
        group
        // {
          rules = map (r: r.value) (
            uniqueBy "${context} group `${group.name}` alerts" (
              r: builtins.toJSON { inherit (r.value) alert expr labels; }
            ) rules
          );
        };
    in
    builtins.deepSeq (map validateExtension extensions) (
      lib.filter (g: g.rules != [ ] || !(lib.any (p: p.name == g.name) platform)) (map render owners)
    );

  composeScrapeJobs =
    platform: contributions:
    let
      context = "myObservability.scrapeJobs";
      owned = lib.mapAttrsToList (name: value: {
        owner = "${context}.${name}";
        inherit value;
        job_name = name;
      }) contributions;
      owners = uniqueBy context (c: c.job_name) (
        map (job: {
          owner = "platform scrape jobs";
          inherit (job) job_name;
        }) platform
        ++ owned
      );
      validate =
        c:
        require (
          c.value.before == null || lib.any (job: job.job_name == c.value.before) platform
        ) "${c.owner}: before `${toString c.value.before}` is not a platform scrape job" true;
      render =
        c:
        let
          job = c.value;
        in
        {
          inherit (c) job_name;
          static_configs = [
            ({ inherit (job) targets; } // lib.optionalAttrs (job.labels != { }) { inherit (job) labels; })
          ];
        }
        // lib.optionalAttrs (job.metricsPath != null) { metrics_path = job.metricsPath; }
        // lib.optionalAttrs (job.scheme != null) { inherit (job) scheme; }
        // lib.optionalAttrs (job.scrapeInterval != null) { scrape_interval = job.scrapeInterval; }
        // lib.optionalAttrs (job.scrapeTimeout != null) { scrape_timeout = job.scrapeTimeout; }
        // lib.optionalAttrs (job.relabelConfigs != [ ]) {
          relabel_configs = map renderRelabel job.relabelConfigs;
        }
        // lib.optionalAttrs (job.metricRelabelConfigs != [ ]) {
          metric_relabel_configs = map renderRelabel job.metricRelabelConfigs;
        };
      at = anchor: map render (lib.filter (c: c.value.before == anchor) owned);
    in
    builtins.deepSeq [ owners (map validate owned) ] (
      lib.concatMap (job: at job.job_name ++ [ job ]) platform ++ at null
    );

  contributions =
    {
      kind,
      group,
      description,
    }:
    mkOption {
      type = types.attrsOf (
        types.submodule {
          options.groups = mkOption {
            type = types.listOf (types.submodule { options = groupOptions // group; });
            default = [ ];
            apply = map renderGroup;
            description = "${kind} rule groups contributed by one application.";
          };
        }
      );
      default = { };
      inherit description;
    };

  # Shared by both rule surfaces; repeated in each option description so the
  # generated reference states it beside the option.
  schema = ''
    Each group is `{ name; interval ? null; rules; }` and each rule is
    `{ alert; expr; for ? null; labels; annotations; }`. A group may also set
    `extend = { beforeRule = "PlatformAlert"; }` to insert its rules into an
    existing platform group, or `extend = { }` to append them. This metadata
    is not rendered. Without extend, a group name has exactly one owner.
    Extensions must match the platform interval and datasource type, and
    alert identities (name, expression and labels) within the resulting
    group must be unique. `interval` and
    `for` are Prometheus durations (`5m`, `1h30m`), and a null one is left
    out of the rendered rule YAML. `labels.severity` is `warning` or
    `critical`; `annotations` needs `summary` and `description`. Both maps
    accept further string keys, rendered as written. Any other key, a
    missing required one or a wrong type fails evaluation, naming the
    contributor's option path (and its file, for a value it defined).
  '';
in
{
  config._module.args.observabilityComposition = {
    ruleGroups = composeRuleGroups;
    scrapeJobs = composeScrapeJobs;
  };

  # Declared here rather than beside each renderer: modules/profiles/base.nix
  # imports this file on every host, including workstations that contribute
  # myObservability values without the server-only renderer modules
  # (victoriametrics.nix, log-alerts.nix, sandbox-observe.nix). Declaration
  # order follows the renderers' implementation order — victoriametrics
  # consumes the textfile directory, monitored units, Redis targets, scrape
  # jobs and metric rule groups; log-alerts consumes log rule groups;
  # sandbox-observe consumes sandbox-inspectable units — so declarations and
  # implementations cannot share one file order across these modules.
  options.myObservability = {
    nodeExporterTextfileDirectory = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/node-exporter-textfile-collector";
      readOnly = true;
      description = ''
        The node_exporter textfile-collector directory. The `*.prom`
        producers, directory creation, and node_exporter's
        `--collector.textfile.directory` flag share this value. Read-only:
        this is a shared contract, not a per-host knob.
      '';
    };

    monitoredSystemdUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        systemd-unit regular-expression alternatives to include in the
        node_exporter systemd collector. App modules contribute the units
        whose failure and restart behaviour they own; this stack owns the
        collector and generic alerts that consume the resulting metrics.
        Entries omit the common `.service` suffix.
      '';
      example = [ "podman-example" ];
    };

    redisScrapeTargets = mkOption {
      type = types.attrsOf (
        types.submodule {
          options = {
            url = mkOption {
              type = types.strMatching "redis://[^/[:space:]]+:[0-9]+";
              description = ''
                The `redis://<host>:<port>` address redis_exporter connects
                to. It must be a TCP listener the exporter can reach: a
                unix-socket-only server has no target.
              '';
              example = "redis://127.0.0.1:6382";
            };
            instanceLabel = mkOption {
              type = types.nonEmptyStr;
              description = ''
                Stable `redis_instance` label for the target, which RedisDown
                and dashboards name it by. Keep it unchanged for as long as
                the server exists so its series stay continuous.
              '';
              example = "paperless";
            };
          };
        }
      );
      default = { };
      description = ''
        Redis/Valkey servers scraped through the host's one multi-target
        redis_exporter, keyed by the contributing module. The module that
        declares a `services.redis.servers` instance contributes its target
        here, gated on that server being enabled with a TCP port, so a
        disabled or socket-only server is never scraped. The monitoring stack
        renders the `redis` scrape job from these entries and never inspects
        `services.redis.servers` itself. Two entries may share neither a
        `url` nor an `instanceLabel`; a shared one fails evaluation, naming
        every claimant.
      '';
      example = lib.literalExpression ''
        {
          paperless-ngx = {
            url = "redis://127.0.0.1:6382";
            instanceLabel = "paperless";
          };
        }
      '';
    };

    scrapeJobs = mkOption {
      type = types.attrsOf (
        types.unique
          {
            message = "A scrape job has one app owner; use a distinct job name for each contribution.";
          }
          (
            types.submodule {
              options = {
                targets = mkOption {
                  type = types.nonEmptyListOf (types.strMatching "[^/[:space:]]+:[0-9]+");
                  description = "Host:port scrape targets, normally read from an owned myServiceEndpoints entry's authority.";
                };
                labels = mkOption {
                  type = types.attrsOf types.str;
                  default = { };
                  description = "Static target labels shared by this job's targets.";
                };
                metricsPath = optionalField (types.strMatching "/.*") "Metrics path; null uses the scraper's /metrics default without adding a YAML key.";
                scheme = optionalField (types.enum [
                  "http"
                  "https"
                ]) "Scrape scheme; null uses the scraper's HTTP default.";
                scrapeInterval = optionalField duration "Per-job scrape interval; null inherits the global interval.";
                scrapeTimeout = optionalField duration "Per-job scrape timeout; null inherits the global timeout.";
                relabelConfigs = mkOption {
                  type = types.listOf relabel;
                  default = [ ];
                  description = "Ordered target relabeling steps, using camelCase sourceLabels and targetLabel fields.";
                };
                metricRelabelConfigs = mkOption {
                  type = types.listOf relabel;
                  default = [ ];
                  description = "Ordered metric relabeling steps applied before storage, using the same fields as relabelConfigs.";
                };
                before = optionalField types.nonEmptyStr "Insert before this platform scrape job, preserving job order; null appends after platform jobs.";
              };
            }
          )
      );
      default = { };
      description = ''
        Additive application-owned scrape jobs, keyed by the rendered job
        name. Gate a contribution on its app's enable flag, and consume an
        owned value or a published endpoint instead of copying a port. Each
        key has one definition; collision with another app or a platform job
        fails evaluation. Unknown fields and wrong types fail at the option
        path. Optional keys and empty relabel lists are omitted from YAML;
        the platform's global scrape defaults remain in effect.
      '';
      example = lib.literalExpression ''
        {
          example = lib.mkIf config.services.example.enable {
            targets = [ config.myServiceEndpoints.example.authority ];
            metricRelabelConfigs = [ {
              sourceLabels = [ "__name__" ];
              regex = "example_debug_.*";
              action = "drop";
            } ];
          };
        }
      '';
    };

    metricRuleGroups = contributions {
      kind = "VictoriaMetrics/vmalert";
      group = { };
      description = ''
        Application-owned VictoriaMetrics rule groups, keyed by the
        contributing module. The platform combines these with its host,
        hardware, power, and security groups when configuring vmalert.

        ${schema}
      '';
    };

    logRuleGroups = contributions {
      kind = "VictoriaLogs/vmalert";
      group.type = mkOption {
        type = types.enum [ "vlogs" ];
        description = "vmalert datasource type; `vlogs` sends the group's queries to VictoriaLogs.";
      };
      description = ''
        Application-owned VictoriaLogs rule groups, keyed by the
        contributing module. The platform combines these with its generic
        security and configuration-change groups. A log group also sets
        `type = "vlogs"`.

        ${schema}
      '';
    };

    sandboxInspectableUnits = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9@:._-]*\\.(service|timer)");
      default = [ ];
      description = ''
        Exact systemd unit names (with their `.service` or `.timer`
        suffix) whose status and bounded journal a coding sandbox with
        this host's SSH observation grant may read
        (modules/system/sandbox-observe.nix, #782). The module that owns a
        unit contributes it, and doing so is a deliberate decision that the
        unit's logs are fit for an untrusted sandbox to read. A unit
        nobody lists stays withheld. This is not
        `monitoredSystemdUnits`: those are collector regular expressions,
        while these are literal command authorizations.
      '';
      example = [ "nixos-upgrade.service" ];
    };
  };
}
