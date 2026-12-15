# The guard runs in pre-commit; these fixtures also cover drift and missing lists.
_: {
  perSystem =
    { pkgs, ... }:
    {
      checks.ci-eval-hosts =
        pkgs.runCommand "ci-eval-hosts-tests"
          {
            nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.pyyaml ])) ];
          }
          ''
            cp ${../../scripts/ci-eval-hosts.py} ci-eval-hosts.py
            cp ${../../scripts/ci-eval-hosts-test.py} ci-eval-hosts-test.py
            python3 ci-eval-hosts-test.py ${../../.github/workflows/check.yml}
            touch "$out"
          '';
    };
}
