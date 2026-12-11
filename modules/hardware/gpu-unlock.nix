# gpu-unlock - Simple Aspect (#1250)
# zagitta/gpu-unlock: an out-of-tree module that lifts GeForce Ampere's
# half-rate limit on FP16/BF16/TF32 tensor-core math with FP32
# accumulation. At boot, before the stock driver binds the card, it loads
# NVIDIA-signed Falcon/GSP firmware, writes the speed selectors, then
# FLRs the card. The stock `nvidia` driver (nvidia-server.nix) is left
# alone. No patched driver, no VBIOS flash, nothing on disk; the
# selectors live in the card until its next power-off.
#
# Inert without the opt-in: `gpu_unlock_init` returns at once unless the
# kernel command line carries `gpu_unlock.targets=`. That line is the
# host's (it names a PCI address), so this aspect only ships the module
# and its firmware.
#
# Load order is the whole trick. gpu_unlock goes in the initrd, and the
# host must load `nvidia` from stage 2 (`boot.kernelModules`, as
# nvidia-server does), so the unlock finishes before nvidia binds. Every
# change here needs a reboot, not a switch.
#
# Not a `softdep nvidia pre: gpu_unlock` modprobe rule: nixpkgs' nvidia
# module already writes `softdep nvidia post: nvidia-uvm`, and kmod
# honours only the first `softdep nvidia` line, so the two would silently
# override each other (upstream README warns about exactly this).
#
# Firmware reaches the initrd through the module's MODULE_FIRMWARE list,
# which nixpkgs' modules closure follows, so no extraFirmwarePaths. The
# firmware package ships only the GA10x (GA102/103/104/106) files; a card
# of another family would need firmware.nix to install its own. A
# missing file fails safe: the module logs `firmware load failed` and
# unlocks nothing.
#
# Size: the GA10x GSP image is 68 MB even zstd-compressed, which takes
# amos1's initrd from ~30 MB to ~100 MB. Every distinct initrd sits on
# the ESP, so a host importing this should bound
# `boot.loader.systemd-boot.configurationLimit` (amos1 does).
_: {
  flake.modules.nixos.gpu-unlock =
    { config, pkgs, ... }:
    {
      boot = {
        extraModulePackages = [
          (config.boot.kernelPackages.callPackage ./_gpu-unlock/module.nix { })
        ];
        initrd.kernelModules = [ "gpu_unlock" ];
      };
      hardware.firmware = [ (pkgs.callPackage ./_gpu-unlock/firmware.nix { }) ];
    };
}
