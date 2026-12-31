# The status-line command Claude Code runs, shared by vibes.nix and its check
# so both build the exact wrapper (set -euo pipefail, PATH) that runs.
{ pkgs }:
pkgs.writeShellApplication {
  name = "claude-statusline";
  runtimeInputs = with pkgs; [
    jq
    git
    coreutils
    util-linux
  ];
  text = builtins.readFile ./claude-statusline.sh;
}
