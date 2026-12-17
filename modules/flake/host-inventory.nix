# Typed contributions to `flake.lib.hostInventory` (lib/hostInventory.nix,
# exported by modules/flake/lib.nix) for SSH targets that are no flake host:
# a module that already describes the machine (its ssh client block, its
# known host keys) declares it here. Flake hosts join through their own
# hostSpecs fields instead.
{ lib, ... }:
{
  options.myHostInventory.externalSshTargets = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          sshAuditOrder = lib.mkOption {
            type = lib.types.ints.positive;
            description = "Position among `task ssh:verify-keys`'s default HOSTS, ordered together with the hostSpecs `sshAuditOrder` fields; no two targets may share one.";
          };
          description = lib.mkOption {
            type = lib.types.nonEmptyStr;
            description = "What the machine is, for a reader of the target list.";
          };
        };
      }
    );
    default = { };
    description = "SSH targets outside the flake (NAS, router, git hosts), keyed by the ssh alias operators use. A hostSpecs host here fails evaluation.";
  };
}
