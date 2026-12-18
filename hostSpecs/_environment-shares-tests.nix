# Evaluation fixtures for checks.<system>.environment-shares.
# No host configuration, package build, secret or live NAS is needed.
{ lib }:
let
  inputs.nix-secrets = "/fixture-secrets";
  host =
    overrides:
    (lib.evalModules {
      specialArgs = { inherit inputs; };
      modules = [
        ./_host-spec.nix
        ./_site-inventory.nix
        ./_site-home.nix
        {
          hostSpecs.fixture = {
            hostName = "fixture";
            email = { };
          }
          // overrides;
        }
      ];
    }).config.hostSpecs.fixture;
  dev = host { serverEnvironment = "dev"; };
  prod = host { serverEnvironment = "prod"; };
  workstation = host { };
  nfs =
    hostSpec:
    ((import ../modules/system/nfsclient.nix { inherit lib; }).flake.modules.nixos.nfsclient {
      inherit hostSpec;
    });
  smb =
    hostSpec:
    let
      rendered =
        (import ../modules/system/smbclient.nix {
          inherit inputs lib;
        }).flake.modules.nixos.smbclient
          {
            inherit hostSpec;
            config = rendered;
            pkgs.cifs-utils = "fixture-cifs-utils";
          };
    in
    rendered;

  nfsMount = share: {
    device = "laconia.ipreston.net:/volume1/${share}";
    fsType = "nfs";
    options = [
      "x-systemd.automount"
      "noauto"
      "x-systemd.idle-timeout=600"
      "x-systemd.device-timeout=10s"
      "x-systemd.mount-timeout=10s"
    ];
  };
  smbMount = share: credentials: {
    device = "//laconia/${share}";
    fsType = "cifs";
    options = [
      "x-systemd.automount,noauto,x-systemd.idle-timeout=60,x-systemd.device-timeout=5s,x-systemd.mount-timeout=5s,user,users,uid=1000,gid=100,credentials=/etc/nixos/${credentials}"
    ];
  };
  expectedSmb = {
    "/mnt/content" = smbMount "content" "smb-secrets-prod";
    "/mnt/dev_content" = smbMount "dev-content" "smb-secrets-dev";
    "/mnt/laconiahome" = smbMount "home" "smb-secrets";
  };
  identity = spec: {
    inherit (spec)
      serverUser
      serverUid
      serverGroup
      serverGid
      ;
  };
  fails = value: !(builtins.tryEval (builtins.deepSeq value true)).success;

  tests = {
    testDevNfs = {
      expr = (nfs dev).fileSystems;
      expected = {
        "/mnt/content" = nfsMount "dev-content";
        "/mnt/backups" = nfsMount "server-dev-backups";
        "/mnt/prod-content" = nfsMount "content";
        "/mnt/prod-backups" = nfsMount "server-prod-backups";
      };
    };
    testProdNfs = {
      expr = (nfs prod).fileSystems;
      expected = {
        "/mnt/content" = nfsMount "content";
        "/mnt/backups" = nfsMount "server-prod-backups";
        "/mnt/dev-content" = nfsMount "dev-content";
        "/mnt/dev-backups" = nfsMount "server-dev-backups";
      };
    };
    testDevIdentity = {
      expr = identity dev;
      expected = {
        serverUser = "server-dev";
        serverUid = 1029;
        serverGroup = "servers";
        serverGid = 65536;
      };
    };
    testProdIdentity = {
      expr = identity prod;
      expected = {
        serverUser = "server-prod";
        serverUid = 1030;
        serverGroup = "servers";
        serverGid = 65536;
      };
    };
    testSmbOnWorkstation = {
      expr = (smb workstation).fileSystems;
      expected = expectedSmb;
    };
    testSmbOnDev = {
      expr = (smb dev).fileSystems;
      expected = expectedSmb;
    };
    testSmbOnProd = {
      expr = (smb prod).fileSystems;
      expected = expectedSmb;
    };
    testOppositeEnvironments = {
      expr = map (spec: spec.otherServerEnvironment) [
        dev
        prod
        workstation
      ];
      expected = [
        "prod"
        "dev"
        null
      ];
    };
    testMissingEnvironmentIsNotAServer = {
      expr = workstation.serverEnvironment;
      expected = null;
    };
    testMissingEnvironmentRejectsNfs = {
      expr = fails (nfs workstation).fileSystems;
      expected = true;
    };
    testUnknownEnvironmentRejected = {
      expr = fails (host { serverEnvironment = "staging"; }).serverEnvironment;
      expected = true;
    };
  };
  failures = lib.runTests tests;
in
if failures == [ ] then
  { passed = builtins.attrNames tests; }
else
  throw "Environment share fixtures failed: ${builtins.toJSON failures}"
