# Fixture tests for scripts/option-refs.py. The tree check itself runs as the
# `option-refs` pre-commit hook, which sees the whole tracked tree.
_: {
  perSystem =
    { pkgs, ... }:
    {
      checks.option-refs =
        pkgs.runCommand "option-refs-tests" { nativeBuildInputs = [ pkgs.python3 ]; }
          ''
            python3 ${../../scripts/option-refs-test.py} ${../../scripts/option-refs.py}
            touch "$out"
          '';
    };
}
