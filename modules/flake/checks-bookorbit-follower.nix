# Offline unit tests for the BookOrbit follower with stubbed API clients.
_: {
  perSystem =
    { pkgs, ... }:
    {
      checks.bookorbit-follower =
        pkgs.runCommand "bookorbit-follower-tests"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            cp ${../apps/_bookorbit/follower.py} follower.py
            cp ${../apps/_bookorbit/follower-test.py} follower-test.py
            python3 follower-test.py
            touch "$out"
          '';
    };
}
