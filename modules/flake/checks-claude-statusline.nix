# Replay the Claude status line through the wrapper vibes installs: both
# windows, one window, no rate limits, concurrent-session merge and write
# failures.
_: {
  perSystem =
    { pkgs, ... }:
    let
      statusLine = import ../programs/_vibes/statusline.nix { inherit pkgs; };
    in
    {
      checks.claude-statusline =
        pkgs.runCommand "claude-statusline-tests"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            cp ${../programs/_vibes/claude-statusline-test.py} claude-statusline-test.py
            SCRIPT_BIN=${statusLine}/bin/claude-statusline python3 claude-statusline-test.py
            touch "$out"
          '';
    };
}
