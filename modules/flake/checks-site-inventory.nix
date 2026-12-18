# Site inventory fixtures (hostSpecs/_site-inventory-tests.nix) evaluate
# without a host, secret or network device.
_: {
  perSystem =
    { pkgs, lib, ... }:
    let
      fixtures = import ../../hostSpecs/_site-inventory-tests.nix { inherit lib; };
    in
    {
      checks.site-inventory =
        pkgs.runCommand "site-inventory-tests"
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
