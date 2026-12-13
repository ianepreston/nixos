# Shared desktop/laptop profile.
{ inputs, ... }:
{
  flake.modules.nixos.workstation = _: {
    imports = with inputs.self.modules.nixos; [
      auto-rebuild
      base
      sops
      ssh
      audio
      nix-maintenance
      themes
      yubikey
    ];

    # Reboot for kernel/driver changes to keep loaded modules and userspace
    # matched. The window covers the 04:40 timer plus its randomized delay;
    # catch-up runs outside it stage the generation without rebooting a session.
    system.autoUpgrade = {
      allowReboot = true;
      rebootWindow = {
        lower = "04:00";
        upper = "06:30";
      };
    };

    home-manager.sharedModules = with inputs.self.modules.homeManager; [
      core
      browser
      comms
      ghostty
      media
      neovim
    ];
  };
}
