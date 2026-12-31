# Parser, authorization, audit, key and system-reader tests for the agent SSH
# observation broker (modules/system/agent-observe.nix, #1583).
# Host-independent: no sshd, systemd, journal or query endpoint is needed, so
# they run on every evaluation platform.
_: {
  perSystem =
    { pkgs, ... }:
    {
      checks.agent-observe-broker =
        pkgs.runCommand "agent-observe-broker"
          {
            nativeBuildInputs = [ pkgs.openssh ];
          }
          ''
            ssh-keygen -lf ${../system/_agent-observe/client.pub}
            ${pkgs.python3}/bin/python ${../system/_agent-observe/broker-test.py} \
              ${../system/_agent-observe/broker.py}
            touch "$out"
          '';
    };
}
