# Home-manager SSH client aliases for home-LAN hosts, and their places in
# `task ssh:verify-keys`'s default HOSTS (flake.lib.hostInventory).
_: {
  myHostInventory.externalSshTargets = {
    laconia = {
      sshAuditOrder = 70;
      description = "Synology NAS";
    };
    behemoth = {
      sshAuditOrder = 80;
      description = "pfSense router";
    };
  };

  flake.modules.homeManager.ssh-homelan = { hostSpec, ... }: {
    programs.ssh = {
      settings = {
        "behemoth" = {
          HostName = hostSpec.siteInventory.router.address;
          User = "admin";
          Port = 2222;
        };
        "laconia" = {
          HostName = hostSpec.siteInventory.nas.address;
          User = "ipreston";
          Port = 2222;
          RequestTTY = "yes";
          RemoteCommand = "TERM=xterm-256color bash -l";
          IgnoreUnknown = "WarnWeakCrypto";
          WarnWeakCrypto = "no-pq-kex";
        };
      };
    };
  };
}
