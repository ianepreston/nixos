# Rule-group contributions evaluated against the `myObservability` rule
# options alone. `valid` sets every field the schema has and leaves each
# optional one unset somewhere, with no null in it, so its rendering must
# equal its definition exactly. Every other case is malformed in one way and
# must fail evaluation. checks-observability-rule-groups.nix runs them all.
{
  lib,
  options,
  case ? "valid",
}:
let
  rule = {
    alert = "FixtureDown";
    expr = "fixture_up == 0";
    for = "5m";
    labels.severity = "warning";
    annotations = {
      summary = "Fixture is down";
      description = "fixture_up has been 0 for 5m.";
    };
  };
  metric = groups: { myObservability.metricRuleGroups.fixture.groups = groups; };
  metricRule =
    rule:
    metric [
      {
        name = "fixture";
        rules = [ rule ];
      }
    ];
  logGroup = {
    name = "fixture-logs";
    type = "vlogs";
    interval = "5m";
    rules = [ (removeAttrs rule [ "for" ]) ];
  };

  cases = {
    valid.myObservability = {
      metricRuleGroups.fixture.groups = [
        {
          name = "fixture";
          rules = [
            rule
            # Unset `for`, and extra labels and annotations.
            {
              alert = "FixtureCritical";
              expr = "fixture_up == 0";
              labels = {
                severity = "critical";
                team = "fixture";
              };
              annotations = {
                summary = "Fixture is down";
                description = "fixture_up is 0.";
                runbook = "modules/apps/fixture.nix";
              };
            }
          ];
        }
        {
          name = "fixture-slow";
          interval = "1h30m";
          rules = [ (rule // { for = "0m"; }) ];
        }
      ];
      logRuleGroups.fixture.groups = [ logGroup ];
    };

    missing-alert = metricRule (removeAttrs rule [ "alert" ]);
    missing-expr = metricRule (removeAttrs rule [ "expr" ]);
    missing-severity = metricRule (rule // { labels.team = "fixture"; });
    missing-description = metricRule (rule // { annotations.summary = "Fixture is down"; });
    wrong-type = metricRule (rule // { for = 5; });
    wrong-label-type = metricRule (
      rule
      // {
        labels = rule.labels // {
          team = 5;
        };
      }
    );
    invalid-severity = metricRule (rule // { labels.severity = "info"; });
    invalid-duration = metricRule (rule // { for = "5 minutes"; });
    misspelled-rule-field = metricRule (rule // { expresion = rule.expr; });
    misspelled-group-field = metric [
      {
        name = "fixture";
        intervall = "5m";
        rules = [ rule ];
      }
    ];
    metric-group-type = metric [
      {
        name = "fixture";
        type = "vlogs";
        rules = [ rule ];
      }
    ];
    log-group-missing-type = {
      myObservability.logRuleGroups.fixture.groups = [ (removeAttrs logGroup [ "type" ]) ];
    };
  };

  evaluated = lib.evalModules {
    modules = [
      options
      {
        _file = "modules/apps/fixture.nix";
        config = cases.${case};
      }
    ];
  };
in
{
  rendered = {
    inherit (evaluated.config.myObservability) metricRuleGroups logRuleGroups;
  };
  defined = cases.valid.myObservability;
  malformed = lib.attrNames (removeAttrs cases [ "valid" ]);
}
