# Auto-rebuild - Simple Aspect
# Periodically fetch latest config from GitHub and rebuild
_: {
  flake.modules.nixos.auto-rebuild =
    {
      config,
      hostSpec,
      lib,
      ...
    }:
    {
      system.autoUpgrade = {
        enable = true;
        flake = "github:ianepreston/nixos#${hostSpec.hostName}";
        operation = "switch";
        dates = "04:40";
        randomizedDelaySec = "1h";
        persistent = true;
        # Policy default: every host may reboot itself. With allowReboot
        # nixos-upgrade runs `boot`, then only `switch`es when the
        # initrd/kernel/kernel-modules are unchanged from the booted
        # system; otherwise it reboots (or, outside `rebootWindow`,
        # stages the generation for the next boot without switching).
        # Servers reboot at any hour. The workstation profile adds a
        # `rebootWindow` so an interactive desktop is only rebooted in
        # the early morning.
        allowReboot = lib.mkDefault true;
      };

      # The flake depends on a private repo (nix-secrets) and fetches it
      # over SSH (see `nix-secrets` input in flake.nix). Provision the
      # per-host SSH key at the system level — root-owned, available
      # straight out of `sops-install-secrets.service` so it's ready
      # when the 04:40 timer fires regardless of whether the user has
      # logged in. The user's home-manager copy at
      # `${hostSpec.home}/.ssh/id_ed25519` is materialized by the
      # `sops-nix` *user* service on session start and is absent on
      # impermanent hosts after a reboot — pointing nixos-upgrade at
      # the system path side-steps that race entirely.
      sops.secrets."ssh/ed25519" = {
        inherit (hostSpec) sopsFile;
        owner = "root";
        group = "root";
        mode = "0400";
      };

      # Upgrade runs are build and activation diagnostics, safe for a sandbox
      # with this host's SSH observation grant to read (#782).
      myObservability.sandboxInspectableUnits = [ "nixos-upgrade.service" ];

      systemd.services.nixos-upgrade.environment = {
        GIT_SSH_COMMAND = "ssh -i ${
          config.sops.secrets."ssh/ed25519".path
        } -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes";
      };
    };
}
