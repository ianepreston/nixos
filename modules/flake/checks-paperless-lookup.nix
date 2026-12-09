# Offline contract tests for the paperless-lookup CLI (#1045): exit codes,
# bounded excerpts, GET-only and no-redirect, against a stub API on loopback.
_: {
  perSystem =
    { pkgs, ... }:
    {
      checks.paperless-lookup = pkgs.runCommand "paperless-lookup" { } ''
        ${pkgs.python3}/bin/python ${../programs/_paperless-lookup/paperless-lookup-test.py} \
          ${../programs/_paperless-lookup/paperless-lookup.py}
        touch "$out"
      '';
    };
}
