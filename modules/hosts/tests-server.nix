# Recovery drill VM with the real server and server-apps profiles.
# Impermanence exercises preservation bind mounts and root rollback together.
{
  inputs,
  hostSpecs,
  config,
  ...
}:
{
  flake.nixosConfigurations.tests-server = config.flake.lib.mkNixosHost {
    inherit inputs;
    hostSpec = hostSpecs.tests-server;
    extraModules = [
      ./_tests-server-hardware.nix
      inputs.disko.nixosModules.disko
      ./_vm-disks.nix
    ]
    ++ (with inputs.self.modules.nixos; [
      server
      server-apps
    ])
    ++ [
      {
        boot.loader = {
          systemd-boot.enable = true;
          efi.canTouchEfiVariables = true;
        };

        networking = {
          networkmanager.enable = true;
        };

        # Off the tailnet: the drill VM has no reason to join, and
        # tailnet.yaml deliberately does not list it (#506).
        services.tailscale.enable = false;

        system.stateVersion = "25.11";
      }
    ];
  };
}
