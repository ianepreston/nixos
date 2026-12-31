# Semantic comparison of merged Authentik blueprint directories
# (modules/apps/_authentik/compare-blueprints.py).
#
# - checks.authentik-compare-blueprints: fixture tests for recursion, non-empty
#   guards, node-level comparison and value-free output. No host evaluation.
# - apps.authentik-compare-blueprints: the script with PyYAML for
#   `task authentik:compare-blueprints`.
_: {
  perSystem =
    { pkgs, lib, ... }:
    let
      python = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      compare-blueprints = pkgs.writeShellApplication {
        name = "authentik-compare-blueprints";
        runtimeInputs = [ python ];
        text = ''
          exec python3 -I ${../apps/_authentik/compare-blueprints.py} "$@"
        '';
      };
    in
    {
      checks.authentik-compare-blueprints =
        pkgs.runCommand "authentik-compare-blueprints-tests"
          {
            nativeBuildInputs = [ python ];
          }
          ''
            cp ${../apps/_authentik/compare-blueprints.py} compare-blueprints.py
            cp ${../apps/_authentik/compare-blueprints-test.py} compare-blueprints-test.py
            python3 compare-blueprints-test.py
            touch "$out"
          '';
      apps.authentik-compare-blueprints = {
        type = "app";
        program = lib.getExe compare-blueprints;
        meta.description = "Compare merged Authentik blueprint directories semantically";
      };
    };
}
