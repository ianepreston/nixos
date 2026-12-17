# Contract checks for `flake.lib.hostInventory` (lib/hostInventory.nix).
# Evaluation only; nothing is built for a host and no host is contacted. The
# report is empty when all hold:
#   - the flake's own inventory evaluates with every field forced, and each
#     default list names only what it may: buildAll only nixosConfigurations,
#     sshAudit only flake hosts with a configuration or declared external
#     targets;
#   - on a synthetic fleet whose configuration values throw (so reading
#     anything but their names fails), the lists follow the order fields, a
#     host without them (a test, installer or retired configuration) joins no
#     list but still has its `hosts` entry, and every invalid declaration
#     throws.
{
  config,
  inputs,
  lib,
  ...
}:
let
  inventory = inputs.self.lib.hostInventory;
  build = import ../../lib/hostInventory.nix { inherit lib; };
  show = lib.concatStringsSep ", ";

  realProblems =
    map (host: "buildAll names ${host}, which is not a NixOS host") (
      lib.filter (host: (inventory.hosts.${host}.configurationKind or null) != "nixos") inventory.buildAll
    )
    ++ map (host: "sshAudit names ${host}, which is neither a flake host nor an external target") (
      lib.filter (
        host:
        (inventory.hosts.${host}.configurationKind or null) == null
        && !(config.myHostInventory.externalSshTargets ? ${host})
      ) inventory.sshAudit
    );

  unforced = throw "host-inventory: the inventory forced a configuration value";
  spec = buildAllOrder: sshAuditOrder: {
    inherit buildAllOrder sshAuditOrder;
    username = "fixture";
  };
  fixture = {
    hostSpecs = {
      a = spec 20 null;
      b = spec 10 50;
      test = spec null null;
      mac = spec null 40;
      orphan = spec null null;
    };
    # Configuration values throw: the inventory may read only their names.
    configurations = {
      nixos = {
        a = unforced;
        b = unforced;
        test = unforced;
      };
      darwin.mac = unforced;
      home = { };
    };
    externalSshTargets."git.example" = {
      sshAuditOrder = 30;
      description = "fixture";
    };
  };
  good = build fixture;
  expectEq =
    what: actual: expected:
    lib.optional (
      actual != expected
    ) "${what} is ${builtins.toJSON actual}, expected ${builtins.toJSON expected}";
  fixtureProblems =
    expectEq "fixture buildAll" good.buildAll [
      "b"
      "a"
    ]
    ++ expectEq "fixture sshAudit" good.sshAudit [
      "git.example"
      "mac"
      "b"
    ]
    ++ expectEq "fixture hosts.test" good.hosts.test {
      configurationKind = "nixos";
      username = "fixture";
      buildAll = false;
      sshAudit = false;
    }
    ++ expectEq "fixture hosts.orphan.configurationKind" good.hosts.orphan.configurationKind null;

  # Each must make the inventory throw.
  invalid = {
    shared-build-order = lib.recursiveUpdate fixture { hostSpecs.a.buildAllOrder = 10; };
    shared-ssh-order-with-external = lib.recursiveUpdate fixture { hostSpecs.b.sshAuditOrder = 30; };
    build-all-darwin = lib.recursiveUpdate fixture { hostSpecs.mac.buildAllOrder = 99; };
    ssh-audit-without-configuration = lib.recursiveUpdate fixture {
      hostSpecs.orphan.sshAuditOrder = 99;
    };
    external-is-a-host = lib.recursiveUpdate fixture {
      externalSshTargets.a = {
        sshAuditOrder = 99;
        description = "fixture";
      };
    };
    external-bad-name = lib.recursiveUpdate fixture {
      externalSshTargets."bad name" = {
        sshAuditOrder = 99;
        description = "fixture";
      };
    };
    two-configuration-kinds = lib.recursiveUpdate fixture { configurations.home.a = unforced; };
  };
  accepted = lib.attrNames (
    lib.filterAttrs (_: input: (builtins.tryEval (builtins.toJSON (build input))).success) invalid
  );
  invalidProblems = map (name: "the inventory accepts the invalid fixture ${name}") accepted;

  # Forcing the whole of both inventories first: a configuration value read
  # on the synthetic fleet fails evaluation here.
  problems = builtins.seq (builtins.toJSON inventory + builtins.toJSON good) (
    realProblems ++ fixtureProblems ++ invalidProblems
  );
  report = lib.concatMapStrings (p: "${p}\n") problems;
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.host-inventory =
        pkgs.runCommand "host-inventory"
          {
            passAsFile = [ "report" ];
            inherit report;
          }
          ''
            ${
              if problems == [ ] then
                ''echo "hostInventory: buildAll ${show inventory.buildAll}; sshAudit ${show inventory.sshAudit}; rejected ${show (lib.attrNames invalid)}"''
              else
                ''cat "$reportPath"; exit 1''
            }
            touch "$out"
          '';
    };
}
