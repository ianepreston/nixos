# Parser, authorization and audit tests for the sandbox SSH observation
# broker (modules/system/sandbox-observe.nix, #782). Host-independent: no sshd,
# systemd or journal is needed, so they run on every evaluation platform.
_: {
  perSystem =
    { pkgs, ... }:
    {
      checks.sandbox-observe-broker = pkgs.runCommand "sandbox-observe-broker" { } ''
        ${pkgs.python3}/bin/python ${../system/_sandbox-observe/broker-test.py} \
          ${../system/_sandbox-observe/broker.py}
        touch "$out"
      '';
    };
}
