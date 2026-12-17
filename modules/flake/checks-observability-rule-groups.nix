# Schema checks for the contributed `myObservability.metricRuleGroups` and
# `logRuleGroups` (modules/system/observability-options.nix), on the
# fixtures in ./_observability-rule-groups/fixtures.nix:
#   - the valid fixture renders exactly as defined: no key added (no null
#     for an unset optional one), none dropped, no value changed;
#   - tests-server's real contributions render with no null anywhere;
#   - every malformed case fails evaluation with an error naming the
#     contributor's option path and, where the module system reports one,
#     its file. Those run in a child `nix-instantiate`, because evaluation
#     cannot catch an error's message.
{ inputs, lib, ... }:
let
  fixtures = ./_observability-rule-groups/fixtures.nix;
  options = ../system/observability-options.nix;
  valid = import fixtures { inherit lib options; };

  hasNull =
    v:
    v == null
    || (lib.isAttrs v && lib.any hasNull (lib.attrValues v))
    || (lib.isList v && lib.any hasNull v);
  host = inputs.self.nixosConfigurations.tests-server.config.myObservability;
  hostProblems = lib.concatLists (
    lib.mapAttrsToList (
      surface: contributions:
      lib.optional (hasNull contributions) "tests-server: myObservability.${surface} renders a null"
    ) { inherit (host) metricRuleGroups logRuleGroups; }
  );

  problems =
    lib.optional (
      valid.rendered != valid.defined
    ) "the valid fixture renders differently from its definition: ${builtins.toJSON valid.rendered}"
    ++ hostProblems
    ++
      lib.optional (lib.attrNames expected != valid.malformed)
        "malformed cases ${toString valid.malformed} each need expected error lines; have ${toString (lib.attrNames expected)}";

  rule = ''myObservability.metricRuleGroups.fixture.groups."[definition 1-entry 1]".rules."[definition 1-entry 1]"'';
  metricGroup = ''myObservability.metricRuleGroups.fixture.groups."[definition 1-entry 1]"'';
  logGroup = ''myObservability.logRuleGroups.fixture.groups."[definition 1-entry 1]"'';
  # A missing value has no definition, so no file to report.
  undefined = option: [ "The option `${option}' was accessed but has no value defined." ];
  definedIn = value: "- In `modules/apps/fixture.nix': ${value}";
  unknown = option: value: [
    "The option `${option}' does not exist."
    (definedIn value)
  ];
  wrongType = option: type: value: [
    "A definition for option `${option}' is not of type `${type}'."
    (definedIn value)
  ];
  duration = "null or string matching the pattern ([0-9]+(ms|[smhdwy]))+";

  # The lines each malformed case's error must contain.
  expected = {
    invalid-duration = wrongType "${rule}.for" duration ''"5 minutes"'';
    invalid-severity = wrongType "${rule}.labels.severity" ''one of "warning", "critical"'' ''"info"'';
    log-group-missing-type = undefined "${logGroup}.type";
    metric-group-type = unknown "${metricGroup}.type" ''"vlogs"'';
    missing-alert = undefined "${rule}.alert";
    missing-description = undefined "${rule}.annotations.description";
    missing-expr = undefined "${rule}.expr";
    missing-severity = undefined "${rule}.labels.severity";
    misspelled-group-field = unknown "${metricGroup}.intervall" ''"5m"'';
    misspelled-rule-field = unknown "${rule}.expresion" ''"fixture_up == 0"'';
    wrong-label-type = wrongType "${rule}.labels.team" "string" "5";
    wrong-type = wrongType "${rule}.for" duration "5";
  };
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.observability-rule-groups =
        pkgs.runCommand "observability-rule-groups"
          {
            nativeBuildInputs = [ pkgs.nix ];
            passAsFile = [
              "expected"
              "report"
            ];
            expected = lib.concatStrings (
              lib.concatLists (lib.mapAttrsToList (case: map (line: "${case}\t${line}\n")) expected)
            );
            report = lib.concatMapStrings (p: "${p}\n") problems;
          }
          ''
            ${lib.optionalString (problems != [ ]) ''cat "$reportPath"; exit 1''}
            bash ${./_observability-rule-groups/check-malformed.sh} \
              ${fixtures} ${pkgs.path}/lib ${options} "$expectedPath"
            touch "$out"
          '';
    };
}
