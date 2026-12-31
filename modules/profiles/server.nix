# Server infrastructure; user-facing apps belong in server-apps.nix.
# Server consumers require serverEnvironment and serverDomain to be non-null;
# assertions here enforce the hostSpec contract before those consumers run.
{ inputs, ... }:
{
  flake.modules.nixos.server =
    { hostSpec, pkgs, ... }:
    {
      imports = with inputs.self.modules.nixos; [
        agent-observe
        app-state
        apprise
        auto-rebuild
        authentik
        base
        caddy
        gatus
        homepage
        iot-network
        mariadb
        mosquitto
        networkmanager
        nfsclient
        nix-maintenance
        nut-client
        observability
        oci-containers
        postgresql
        preservation-server
        recovery
        runtime-credentials
        sandbox-observe
        service-endpoints
        server-backups
        server-users
        sops
        ssh
        tailscale
      ];

      # Unattended kernel/initrd upgrades need a reboot to take effect.
      system.autoUpgrade.allowReboot = true;

      # Read-only inspection of live app databases during incident debugging.
      environment.systemPackages = [ pkgs.sqlite ];

      # Valkey retains the BSD licence; redis dispatches via package.serverBin.
      # Do not reuse Redis 8.x RDB v13 state with Valkey 8.x (max RDB v11).
      services.redis.package = pkgs.valkey;

      assertions = [
        {
          assertion = hostSpec.serverEnvironment != null;
          message = ''
            The `server` profile requires `hostSpec.serverEnvironment` to be
            set ("dev" or "prod"). Host "${hostSpec.hostName}" leaves it
            null — populate it in hostSpecs/${hostSpec.hostName}.nix or
            drop the `server` profile from this host's modules.
          '';
        }
        {
          assertion = hostSpec.serverDomain != null;
          message = ''
            The `server` profile requires `hostSpec.serverDomain` to be set
            (e.g. "dnix.ipreston.net"). Host "${hostSpec.hostName}" leaves
            it null — caddy and authentik consumers would emit literal
            "<app>.null" hostnames. Populate it in
            hostSpecs/${hostSpec.hostName}.nix or drop the `server`
            profile from this host's modules.
          '';
        }
      ];

      home-manager.sharedModules = with inputs.self.modules.homeManager; [
        core
      ];
    };
}
