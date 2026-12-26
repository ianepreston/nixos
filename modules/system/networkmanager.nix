# NetworkManager state ownership. Kept in one place beside the server hosts'
# NetworkManager enable switches so they don't each copy the path and its
# policy. The leases and secret_key behind stable-privacy IPv6 addresses must
# survive reboots, but are re-acquired on host loss, so preserve-only.
_: {
  flake.modules.nixos.networkmanager =
    { config, ... }:
    {
      # Gated on the evaluated unit, as the audit sees it, so disabling
      # NetworkManager.service removes the declaration and leaves no
      # preservation entry behind. The state directory stays root-owned at
      # 0755 (user/group null omit preservation overrides; the mode matches
      # the unit's StateDirectoryMode).
      myAppState.networkmanager = {
        enable = config.systemd.services.NetworkManager.enable or false;
        stateDir = "/var/lib/NetworkManager";
        user = null;
        group = null;
        mode = "0755";
        backup = false;
      };
    };
}
