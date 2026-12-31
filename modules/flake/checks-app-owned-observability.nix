# Composition fixtures cover ownership, stable insertion order and typed
# scrape fields. Host fixtures compare the entire monitoring configuration
# with either or both app contributions disabled; fixed rule snapshots keep
# alert values independent of the implementation under test.
{
  inputs,
  lib,
  hostSpecs,
  ...
}:
let
  options = ../system/observability-options.nix;
  evaluate = modules: lib.evalModules { modules = [ options ] ++ modules; };
  composition = (evaluate [ ])._module.args.observabilityComposition;
  rejects = value: !(builtins.tryEval (builtins.deepSeq value true)).success;
  fixtureRule = alert: {
    inherit alert;
    expr = "fixture_up == 0";
    labels.severity = "warning";
    annotations = {
      summary = "Fixture down";
      description = "Fixture is unavailable.";
    };
  };
  fixtureJob = {
    targets = [ "127.0.0.1:9999" ];
  };
  scrapeOptions =
    job: (evaluate [ { myObservability.scrapeJobs.fixture = job; } ]).config.myObservability.scrapeJobs;
  scrape = job: composition.scrapeJobs [ ] (scrapeOptions job);
  platformJobs = [
    {
      job_name = "first";
      static_configs = [ { targets = [ "127.0.0.1:9998" ]; } ];
    }
    {
      job_name = "last";
      static_configs = [ { targets = [ "127.0.0.1:9997" ]; } ];
    }
  ];
  platformGroups = [
    {
      name = "shared";
      rules = [
        (fixtureRule "First")
        (fixtureRule "Last")
      ];
    }
    {
      name = "empty";
      rules = [ ];
    }
  ];
  ruleOptions =
    groups:
    (evaluate [ { myObservability.metricRuleGroups = groups; } ])
    .config.myObservability.metricRuleGroups;
  groups =
    contributions: composition.ruleGroups "metricRuleGroups" platformGroups (ruleOptions contributions);
  extension = {
    name = "shared";
    extend.beforeRule = "Last";
    rules = [ (fixtureRule "Inserted") ];
  };
  composed = groups {
    fixture.groups = [ extension ];
    other.groups = [
      {
        name = "app";
        rules = [ (fixtureRule "App") ];
      }
    ];
  };
  fullJob = fixtureJob // {
    before = "last";
    labels.app = "fixture";
    metricsPath = "/stats";
    scheme = "https";
    scrapeInterval = "1m30s";
    scrapeTimeout = "20s";
    relabelConfigs = [
      {
        sourceLabels = [ "__address__" ];
        separator = ";";
        regex = "(.*)";
        targetLabel = "instance";
        replacement = "$1";
        action = "replace";
      }
    ];
    metricRelabelConfigs = [
      {
        sourceLabels = [ "instance" ];
        targetLabel = "shard";
        modulus = 7;
        action = "hashmod";
      }
      {
        sourceLabels = [ "__name__" ];
        regex = "fixture_debug_.*";
        action = "drop";
      }
    ];
  };
  renderedFullJob = {
    job_name = "fixture";
    static_configs = [
      {
        inherit (fixtureJob) targets;
        labels.app = "fixture";
      }
    ];
    metrics_path = "/stats";
    scheme = "https";
    scrape_interval = "1m30s";
    scrape_timeout = "20s";
    relabel_configs = [
      {
        source_labels = [ "__address__" ];
        separator = ";";
        regex = "(.*)";
        target_label = "instance";
        replacement = "$1";
        action = "replace";
      }
    ];
    metric_relabel_configs = [
      {
        source_labels = [ "instance" ];
        target_label = "shard";
        modulus = 7;
        action = "hashmod";
      }
      {
        source_labels = [ "__name__" ];
        regex = "fixture_debug_.*";
        action = "drop";
      }
    ];
  };
  contracts = {
    defaults-omitted =
      scrape fixtureJob == [
        {
          job_name = "fixture";
          static_configs = [ fixtureJob ];
        }
      ];
    scrape-fields-and-order =
      composition.scrapeJobs platformJobs (scrapeOptions fullJob) == [
        (builtins.head platformJobs)
        renderedFullJob
        (lib.last platformJobs)
      ];
    group-extension-and-order =
      composed == [
        {
          name = "shared";
          rules = [
            (fixtureRule "First")
            (fixtureRule "Inserted")
            (fixtureRule "Last")
          ];
        }
        {
          name = "app";
          rules = [ (fixtureRule "App") ];
        }
      ];
    empty-slot-filled =
      groups {
        fixture.groups = [
          {
            name = "empty";
            extend = { };
            rules = [ (fixtureRule "App") ];
          }
        ];
      } == [
        (builtins.head platformGroups)
        {
          name = "empty";
          rules = [ (fixtureRule "App") ];
        }
      ];
    append-extension =
      groups {
        fixture.groups = [ (extension // { extend = { }; }) ];
      } == [
        {
          name = "shared";
          rules = [
            (fixtureRule "First")
            (fixtureRule "Last")
            (fixtureRule "Inserted")
          ];
        }
      ];
    empty-app-group-preserved =
      groups {
        fixture.groups = [
          {
            name = "app-empty";
            rules = [ ];
          }
        ];
      } == [
        (builtins.head platformGroups)
        {
          name = "app-empty";
          rules = [ ];
        }
      ];
    disabled-job =
      composition.scrapeJobs platformJobs
        (evaluate [
          { myObservability.scrapeJobs.fixture = lib.mkIf false fixtureJob; }
        ]).config.myObservability.scrapeJobs == platformJobs;
    duplicate-job-owner =
      rejects
        (evaluate [
          { myObservability.scrapeJobs.fixture = fixtureJob; }
          { myObservability.scrapeJobs.fixture = fixtureJob; }
        ]).config.myObservability.scrapeJobs;
    platform-job-collision = rejects (
      composition.scrapeJobs [ { job_name = "fixture"; } ] (scrapeOptions fixtureJob)
    );
    missing-job-anchor = rejects (
      composition.scrapeJobs platformJobs (scrapeOptions (fixtureJob // { before = "absent"; }))
    );
    target-must-be-authority = rejects (
      scrape (fixtureJob // { targets = [ "http://localhost:9999" ]; })
    );
    empty-targets = rejects (scrape {
      targets = [ ];
    });
    missing-targets = rejects (scrape { });
    wrong-label-type = rejects (scrape (fixtureJob // { labels.app = true; }));
    wrong-duration-type = rejects (scrape (fixtureJob // { scrapeTimeout = 20; }));
    invalid-duration = rejects (scrape (fixtureJob // { scrapeInterval = "1 minute"; }));
    unknown-job-field = rejects (scrape (fixtureJob // { scrapeTimout = "20s"; }));
    unknown-relabel-field = rejects (
      scrape (fixtureJob // { metricRelabelConfigs = [ { source_labels = [ "type" ]; } ]; })
    );
    invalid-action = rejects (
      scrape (fixtureJob // { metricRelabelConfigs = [ { action = "discard"; } ]; })
    );
    invalid-source-label = rejects (
      scrape (fixtureJob // { metricRelabelConfigs = [ { sourceLabels = [ "bad-label" ]; } ]; })
    );
    duplicate-group-owner = rejects (groups {
      fixture.groups = [ (removeAttrs extension [ "extend" ]) ];
    });
    duplicate-app-group-owner = rejects (groups {
      first.groups = [
        {
          name = "app";
          rules = [ (fixtureRule "One") ];
        }
      ];
      second.groups = [
        {
          name = "app";
          rules = [ (fixtureRule "Two") ];
        }
      ];
    });
    missing-group = rejects (groups {
      fixture.groups = [ (extension // { name = "absent"; }) ];
    });
    mismatched-group-metadata = rejects (groups {
      fixture.groups = [ (extension // { interval = "5m"; }) ];
    });
    missing-rule-anchor = rejects (groups {
      fixture.groups = [ (extension // { extend.beforeRule = "Absent"; }) ];
    });
    wrong-extension-type = rejects (groups {
      fixture.groups = [ (extension // { extend = true; }) ];
    });
    duplicate-rule = rejects (groups {
      fixture.groups = [ (extension // { rules = [ (fixtureRule "First") ]; }) ];
    });
    same-alert-distinct-expressions =
      groups {
        fixture.groups = [
          (
            extension
            // {
              rules = [ ((fixtureRule "First") // { expr = "other_up == 0"; }) ];
            }
          )
        ];
      } == [
        {
          name = "shared";
          rules = [
            (fixtureRule "First")
            ((fixtureRule "First") // { expr = "other_up == 0"; })
            (fixtureRule "Last")
          ];
        }
      ];
  };

  authentikLoginFailures = ''
    unit:="authentik.service" ("login_failed" or "invalid_login")
      | unpack_json fields (action, client_ip)
      | filter action:in("login_failed", "invalid_identifier")'';

  expectedMetricRules = [
    {
      alert = "GatusEndpointDown";
      expr = "gatus_results_endpoint_success == 0";
      for = "3m";
      labels.severity = "warning";
      annotations = {
        summary = "Gatus probe failing: {{ $labels.name }} ({{ $labels.group }})";
        description = "Endpoint {{ $labels.name }} in group {{ $labels.group }} has been failing its gatus probe for 3m.";
      };
    }
    {
      alert = "CertificateExpiringSoon";
      expr = ''gatus_results_certificate_expiration_seconds{group="certs",type="TLS"} < 21 * 24 * 3600'';
      for = "1h";
      labels.severity = "warning";
      annotations = {
        summary = "TLS certificate for {{ $labels.name }} expiring in {{ $value | humanizeDuration }}";
        description = "The certificate gatus sees on {{ $labels.name }} expires in {{ $value | humanizeDuration }}, below the 21d warning threshold. This is our own wildcard: Caddy should have auto-renewed at ~30d remaining, so check `journalctl -u caddy | grep -i certificate` for ACME failures, and note it additionally fails its own gatus probe at 14d.";
      };
    }
    {
      alert = "CertificateMetricAbsent";
      expr = ''absent(gatus_results_certificate_expiration_seconds{group="certs",type="TLS"}) and on() sum(up{job="gatus"}) == 1'';
      for = "15m";
      labels.severity = "warning";
      annotations = {
        summary = "gatus publishes no certificate-expiry metric for our own certs";
        description = "gatus is up but no `gatus_results_certificate_expiration_seconds{group=\"certs\",type=\"TLS\"}` series has existed for 15m, so CertificateExpiringSoon is evaluating an empty vector and cannot warn about our own wildcard expiring. This is a monitoring failure, not a certificate problem. Check that the `certs` endpoint in ../apps/gatus.nix still has a `tls://` URL — an `https://` one is published as `type=\"HTTP\"` and dropped at scrape time — and that gatus still labels TLS endpoints `type=\"TLS\"`. `curl -s localhost:8084/metrics | grep certificate_expiration` on the host shows what gatus is actually publishing.";
      };
    }
  ];
  expectedLogRules = [
    {
      alert = "AuthentikRepeatedLoginFailures";
      expr = ''
        ${authentikLoginFailures}
          | stats by (client_ip) count() as failures
          | filter failures:>10
      '';
      labels.severity = "warning";
      annotations = {
        summary = "{{ $value }} failed authentik logins from {{ $labels.client_ip }}";
        description = "authentik rejected {{ $value }} login attempts from {{ $labels.client_ip }} in 5 minutes (unknown username or wrong password). Every user is still single-factor, so treat a sustained run as a credential-stuffing attempt: check Events → Logins in the authentik UI for which accounts were targeted.";
      };
    }
    {
      alert = "AuthentikDistributedLoginFailures";
      expr = ''
        ${authentikLoginFailures}
          | stats count_uniq(client_ip) as sources
          | filter sources:>5
      '';
      labels.severity = "critical";
      annotations = {
        summary = "Failed authentik logins from {{ $value }} distinct sources";
        description = "authentik rejected logins from {{ $value }} distinct client IPs in 5 minutes. Spread across sources rather than concentrated, which is the shape of credential stuffing rather than one wrong password. Check Events → Logins in the authentik UI.";
      };
    }
  ];

  snapshot = cfg: {
    scrape = cfg.services.victoriametrics.prometheusConfig;
    metric = cfg.services.vmalert.instances.main.rules;
    log = cfg.services.vmalert.instances.logs.rules;
  };
  stripRules =
    names: rules:
    rules
    // {
      groups = lib.filter (g: g.rules != [ ]) (
        map (
          g:
          g
          // {
            rules = lib.filter (r: !(lib.elem r.alert names)) g.rules;
          }
        ) rules.groups
      );
    };
  metricNames = [
    "GatusEndpointDown"
    "CertificateExpiringSoon"
    "CertificateMetricAbsent"
  ];
  logNames = [
    "AuthentikRepeatedLoginFailures"
    "AuthentikDistributedLoginFailures"
  ];
  withoutApps =
    gatus: authentik: rendered:
    rendered
    // {
      scrape = rendered.scrape // {
        scrape_configs = lib.filter (j: !(gatus && j.job_name == "gatus")) rendered.scrape.scrape_configs;
      };
      metric = stripRules (lib.optionals gatus metricNames) rendered.metric;
      log = stripRules (lib.optionals authentik logNames) rendered.log;
    };
  allRules = rendered: lib.concatMap (g: g.rules) rendered.groups;
  group = name: rendered: lib.findSingle (g: g.name == name) null null rendered.groups;
  hostContracts =
    host:
    let
      base = inputs.self.nixosConfigurations.${host};
      enabled = snapshot base.config;
      disabled =
        gatus: authentik:
        (base.extendModules {
          modules = [
            {
              services.gatus.enable = lib.mkIf gatus (lib.mkForce false);
              services.authentik.enable = lib.mkIf authentik (lib.mkForce false);
            }
          ];
        }).config;
      gatusOff = disabled true false;
      authentikOff = disabled false true;
      bothOff = disabled true true;
      job = lib.findSingle (j: j.job_name == "gatus") null null enabled.scrape.scrape_configs;
      claudeUsageJob = lib.findSingle (
        j: j.job_name == "claude-usage"
      ) null null enabled.scrape.scrape_configs;
      claudeUsageAlert = lib.findSingle (r: r.alert == "ClaudeUsageWeeklyHigh") null null (
        allRules enabled.metric
      );
      instanceDown = lib.findSingle (r: r.alert == "InstanceDown") null null (allRules enabled.metric);
      homelabAlerts = map (r: r.alert) (group "homelab" enabled.metric).rules;
    in
    {
      gatus-disabled = snapshot gatusOff == withoutApps true false enabled;
      authentik-disabled = snapshot authentikOff == withoutApps false true enabled;
      both-disabled = snapshot bothOff == withoutApps true true enabled;
      gatus-gating =
        !(gatusOff.myObservability.scrapeJobs ? gatus)
        && !(gatusOff.myObservability.metricRuleGroups ? gatus);
      authentik-gating = !(authentikOff.myObservability.logRuleGroups ? authentik);
      job-values =
        job == {
          job_name = "gatus";
          static_configs = [ { targets = [ base.config.myServiceEndpoints.gatus.authority ]; } ];
          metric_relabel_configs = [
            {
              source_labels = [
                "__name__"
                "type"
              ];
              regex = "gatus_results_certificate_expiration_seconds;HTTP";
              action = "drop";
            }
          ];
        };
      claude-usage-job-values =
        claudeUsageJob == {
          job_name = "claude-usage";
          static_configs = [
            { targets = [ "${hostSpecs.terra.lanAddress}:9100" ]; }
          ];
        };
      claude-usage-alert-values =
        claudeUsageAlert == {
          alert = "ClaudeUsageWeeklyHigh";
          expr = ''(claude_usage_percent{window="seven_day"} >= 80) and on (job, instance, window) (claude_usage_resets_at_seconds > time())'';
          labels.severity = "warning";
          annotations = {
            summary = "Claude weekly usage is {{ $value }}% used";
            description = "The Claude seven-day window reported from {{ $labels.instance }} is at {{ $value }}% of its limit. This alert only fires while that window's reset time is in the future; the OpenCode Go and Claude dashboard shows both windows and their data age.";
          };
        };
      instance-down-excludes-claude-usage =
        instanceDown.expr == ''up{job!="nut",job!="claude-usage"} == 0'';
      # This drop matches only the HTTP certificate series; TLS expiry and
      # endpoint-success metrics pass through unchanged.
      moved-metric-values =
        lib.filter (r: lib.elem r.alert metricNames) (allRules enabled.metric) == expectedMetricRules;
      moved-log-values =
        lib.filter (r: lib.elem r.alert logNames) (allRules enabled.log) == expectedLogRules;
      homelab-rule-order = lib.hasInfix "ServiceRestartLoop GatusEndpointDown PodmanImageStoreLarge" (
        lib.concatStringsSep " " homelabAlerts
      );
      security-group = (group "security" enabled.metric).rules == lib.tail expectedMetricRules;
      auth-group-order =
        map (r: r.alert) (group "security-auth" enabled.log).rules == logNames
        ++ [
          "HostAuthenticationFailure"
          "PfsenseWebConfigLoginFailures"
        ];
      auth-group-identity =
        removeAttrs (group "security-auth" enabled.log) [ "rules" ] == {
          name = "security-auth";
          type = "vlogs";
          interval = "5m";
        };
      unique-jobs =
        let
          names = map (j: j.job_name) enabled.scrape.scrape_configs;
        in
        lib.unique names == names;
      unique-groups =
        lib.all
          (
            rendered:
            let
              names = map (g: g.name) rendered.groups;
            in
            lib.unique names == names
          )
          [
            enabled.metric
            enabled.log
          ];
    };
in
{
  perSystem =
    { pkgs, system, ... }:
    let
      check =
        name: cases:
        let
          failures = lib.attrNames (lib.filterAttrs (_: passed: !passed) cases);
        in
        pkgs.runCommand name
          {
            passAsFile = [ "report" ];
            report = lib.concatStringsSep "\n" failures;
          }
          ''
            ${lib.optionalString (failures != [ ]) ''cat "$reportPath"; exit 1''}
            touch "$out"
          '';
    in
    {
      checks = {
        observability-composition = check "observability-composition" contracts;
      }
      // lib.optionalAttrs (system == "x86_64-linux") (
        lib.genAttrs [
          "app-owned-observability-hpp-1"
          "app-owned-observability-amos1"
          "app-owned-observability-tests-server"
        ] (name: check name (hostContracts (lib.removePrefix "app-owned-observability-" name)))
      );
    };
}
