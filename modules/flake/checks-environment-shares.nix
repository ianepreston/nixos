# Mount and environment-selection fixtures evaluate without a host or NAS.
_: {
  perSystem =
    { pkgs, lib, ... }:
    let
      fixtures = import ../../hostSpecs/_environment-shares-tests.nix { inherit lib; };
    in
    {
      checks.environment-shares =
        pkgs.runCommand "environment-shares-tests"
          {
            passAsFile = [ "report" ];
            report = builtins.toJSON fixtures;
          }
          ''
            cat "$reportPath"
            touch "$out"
          '';
    };
}
