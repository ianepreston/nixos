# Brokerage CSV conversion for Wealthfolio and acb. Export/import instructions:
# _wealthsimple-convert/README.md; strict mappings: wealthsimple-convert.py.
_: {
  flake.modules.homeManager.wealthsimple-convert =
    { pkgs, ... }:
    let
      # Python lint is owned by modules/flake/git-hooks.nix.
      wealthsimple-convert = pkgs.writers.writePython3Bin "wealthsimple-convert" {
        doCheck = false;
      } (builtins.readFile ./wealthsimple-convert.py);
    in
    {
      home.packages = [ wealthsimple-convert ];
    };
}
