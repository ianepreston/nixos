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
  };

  # An unset optional key is dropped rather than rendered as `null`, so the
  # rule YAML carries only the keys a contributor wrote.
  withoutNulls = lib.filterAttrs (_: value: value != null);
  renderGroup = group: withoutNulls (group // { rules = map withoutNulls group.rules; });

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
    `{ alert; expr; for ? null; labels; annotations; }`. `interval` and
    `for` are Prometheus durations (`5m`, `1h30m`), and a null one is left
    out of the rendered rule YAML. `labels.severity` is `warning` or
    `critical`; `annotations` needs `summary` and `description`. Both maps
    accept further string keys, rendered as written. Any other key, a
    missing required one or a wrong type fails evaluation, naming the
    contributor's option path (and its file, for a value it defined).
  '';
in
{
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
  };
}
