# Fixture tests accompany the whole-tree task-shell-lint pre-commit hook.
_: {
  perSystem =
    { pkgs, ... }:
    {
      checks.task-shell-lint =
        pkgs.runCommand "task-shell-lint-tests"
          {
            nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.pyyaml ])) ];
          }
          ''
            python3 ${../../scripts/task-shell-lint-test.py} ${../../scripts/task-shell-lint.py}
            touch "$out"
          '';
    };
}
