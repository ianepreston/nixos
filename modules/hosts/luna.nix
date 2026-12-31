# Luna - MSI GS43VR laptop
# https://www.msi.com/Laptop/GS43VR-6RE-Phantom-Pro/Specification
{
  inputs,
  hostSpecs,
  config,
  ...
}:
{
  flake.nixosConfigurations.luna = config.flake.lib.mkNixosHost {
    inherit inputs;
    hostSpec = hostSpecs.luna;
    extraModules = [
      ./_luna-hardware.nix
      inputs.hardware.nixosModules.common-cpu-intel
      inputs.hardware.nixosModules.common-gpu-intel
      inputs.hardware.nixosModules.common-gpu-nvidia
      inputs.disko.nixosModules.disko
      ./_luna-disks.nix
    ]
    ++ (with inputs.self.modules.nixos; [
      workstation
      gnome
      docker
      flatpak
      gaming
      keyd
      nix-cache-client
      nvidia-gtx1060
      printing
      smbclient
      tailscale-client
      xreal-headset
      zsa-keeb
    ])
    ++ [
      (
        { pkgs, ... }:
        {
          home-manager.sharedModules = with inputs.self.modules.homeManager; [
            vibes
            # Authoring workstation: `sops` CLI operator identity (#504).
            sops-operator
            coding-sandbox
            # Read-only server inspection aliases and their dedicated key (#1583).
            agent-observe-client
            moonlight
            browser
            obsidian
            ssh-homelan
            wealthsimple-convert
            # Effectively a plugged-in workstation (the battery barely
            # holds a charge), so never suspend on idle — long-running
            # sessions die otherwise. Suspend stays manual (menu,
            # `systemctl suspend`, lid close).
            {
              dconf.settings."org/gnome/settings-daemon/plugins/power" = {
                sleep-inactive-ac-type = "nothing";
                sleep-inactive-ac-timeout = 0;
                sleep-inactive-battery-type = "nothing";
                sleep-inactive-battery-timeout = 0;
              };
            }
          ];

          boot = {
            loader = {
              systemd-boot.enable = true;
              efi.canTouchEfiVariables = true;
            };
            # NVIDIA 580 fails against kernel 7.x: os-interface.c uses strncpy
            # without linux/string.h (implicit declaration, #512, #767).
            # Keep the nixpkgs default kernel until the 580 branch builds on 7.x;
            # a newer mainline driver building is insufficient for this Pascal GPU.
            kernelPackages = pkgs.linuxPackages;
          };

          networking = {
            networkmanager.enable = true;
          };

          system.stateVersion = "25.05";
        }
      )
    ];
  };
}
