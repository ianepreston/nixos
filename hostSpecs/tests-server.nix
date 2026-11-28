# tests-server - quickemu VM used as the sacrificial target for the
# quarterly `task recovery:test:full` drill. Mirrors hpp-1's
# environment ("dev") and serverDomain so OIDC client IDs and other
# domain-embedded values in the restored snapshot still line up. The
# sopsFile override points at hpp-1.yaml so this host decrypts the same
# secret bundle hpp-1 uses at runtime — without that, restored
# postgres roles wouldn't match the passwords bookorbit/tandoor/etc.
# expect at boot. The VM's key (`tests-vm`) is never a committed
# recipient of hpp-1.yaml or anything else (#510): `task
# vm:sops-authorize` grants it every file this config reads for one
# drill, as an uncommitted nix-secrets edit, and `task vm:sops-revoke`
# (run by recovery:test:full on exit) takes it out again.
{ inputs, ... }:
{
  config.hostSpecs.tests-server = {
    hostName = "tests-server";
    isMinimal = false;
    serverEnvironment = "dev";
    serverDomain = "dnix.ipreston.net";
    # Placeholder — the VM lives behind quickemu user-mode NAT and
    # nothing in the drill exercises serverLanIp directly.
    serverLanIp = "127.0.0.1";
    sopsFile = "${inputs.nix-secrets}/sops/hpp-1.yaml";
    inherit (inputs.nix-secrets) email;
  };
}
