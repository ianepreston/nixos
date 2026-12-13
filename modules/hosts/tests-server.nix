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

        # NetworkManager keeps its DHCP leases and the secret_key behind
        # stable-privacy IPv6 addresses in /var/lib/NetworkManager, which is
        # not preserved; see myAppStateAudit in modules/system/app-state.nix.
        # Gated on the evaluated unit, as the audit sees it, so turning
        # NetworkManager.service off does not leave a stale exemption.
        imports = [
          (
            { config, lib, ... }:
            {
              myAppStateAudit.exemptions.networkmanager =
                lib.mkIf (config.systemd.services.NetworkManager.enable or false)
                  {
                    unit = "NetworkManager.service";
                    directories = [ "/var/lib/NetworkManager" ];
                    disposition = "pending";
                    reason = "Unreviewed since the #1024 StateDirectory audit found it; preserve it with `myAppState` or re-declare it `disposable` with the reason.";
                  };
            }
          )
        ];

        # Off the tailnet: the drill VM has no reason to join, and
        # tailnet.yaml deliberately does not list it (#506).
        services.tailscale.enable = false;

        system.stateVersion = "25.11";
      }
    ];
  };
}
