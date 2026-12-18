# Host specs are discovered recursively; underscore-prefixed infrastructure
# and default.nix are excluded. Keep schema and installer defaults explicit
# in imports so discovery cannot silently drop their validation/defaults.
{ lib, ... }:
let
  isHostSpecFile =
    path:
    let
      name = baseNameOf path;
    in
    lib.hasSuffix ".nix" name && name != "default.nix" && !(lib.hasPrefix "_" name);
  autoDiscovered = builtins.filter isHostSpecFile (lib.filesystem.listFilesRecursive ./.);
in
{
  imports = [
    ./_host-spec.nix
    ./_site-inventory.nix
    ./_site-home.nix
    ./_minimal-configuration.nix
  ]
  ++ autoDiscovered;
}
