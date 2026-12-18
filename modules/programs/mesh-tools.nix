# CLI tooling for preparing 3D-print meshes. Currently ships one command:
#
#   fix-mesh <file.stl> [more files ...]
#
# which makes STL/OBJ/PLY models 2-manifold / watertight for slicing by
# driving a headless Blender repair pass (see fix-mesh.py for the pipeline).
# For each INPUT it writes INPUT_fixed.stl next to the original, leaves the
# original untouched, verifies the result by counting non-manifold edges
# before/after, and exits non-zero if any file could not be fully repaired.
#
# Blender is baked in as a runtime input, so this pulls a large closure — it
# is scoped to hosts that actually do 3D printing (see terra.nix), not the
# shared workstation profile.
_: {
  flake.modules.homeManager.mesh-tools =
    { pkgs, ... }:
    let
      fix-mesh = pkgs.writeShellApplication {
        name = "fix-mesh";
        runtimeInputs = [ pkgs.blender ];
        text = builtins.replaceStrings [ "@fixMeshPy@" ] [ "${./fix-mesh.py}" ] (
          builtins.readFile ./_mesh-tools/fix-mesh.sh
        );
      };
    in
    {
      home.packages = [ fix-mesh ];
    };
}
