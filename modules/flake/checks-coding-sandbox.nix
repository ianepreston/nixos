# Static policy tests for the Lima launcher, covering both the macOS VZ and the
# Linux QEMU backends.  They run on every supported evaluation platform because
# TOML parsing and policy rendering are host-side, with no Lima VM required.
_: {
  perSystem =
    { pkgs, ... }:
    let
      systemdEnv = import ../programs/_coding-sandbox/systemd-env.nix { inherit (pkgs) lib; };
      # Spaces, quotes, backslash, percent specifier and newline all survive
      # one systemd Environment= assignment.
      trickyValue = "--max-old-space-size=4096 --enable-source-maps \"quoted\" %h back\\slash\nnext";
      trickyExpected = "\"NODE_OPTIONS=--max-old-space-size=4096 --enable-source-maps \\\"quoted\\\" %%h back\\\\slash\\nnext\"";
      escapingCheck =
        if systemdEnv "NODE_OPTIONS" trickyValue == trickyExpected then
          true
        else
          throw "coding-sandbox systemd-env escaping produced: ${systemdEnv "NODE_OPTIONS" trickyValue}";
    in
    {
      checks.coding-sandbox-policy =
        assert escapingCheck;
        pkgs.runCommand "coding-sandbox-policy"
          {
            nativeBuildInputs = [
              pkgs.git
              pkgs.bash
              pkgs.coreutils
              pkgs.gawk
              pkgs.gnused
              pkgs.jq
              pkgs.openssh
              pkgs.openssl
              pkgs.python3
            ];
          }
          ''
            ${pkgs.python3}/bin/python ${../programs/coding-sandbox-policy-test.py} \
              ${../programs/coding-sandbox-policy.py} \
              ${../programs/coding-sandbox.sh} \
              ${../programs/_coding-sandbox/omnigent-identity-check.py}
            touch "$out"
          '';
    };
}
