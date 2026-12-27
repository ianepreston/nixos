# matterjs-server - WebSocket Matter server for Home Assistant
# Native services.matterjs-server from nixpkgs (DynamicUser + state at
# /var/lib/private/matterjs-server). No web UI, no OIDC — it's a
# WebSocket that HA's matter integration connects to as a client.
#
# Native Home Assistant and matterjs-server share the host network namespace,
# so HA connects to the WebSocket over IPv4 loopback. The module leaves its
# firewall port closed by default.
#
# Operator setup: add the Matter integration in HA and enter
# `ws://127.0.0.1:5580/ws`.
#
# Matter commissioning on vlan30 needs IPv6 mDNS discovery. When an IoT
# trunk is configured, homeassistant.nix uses mkForce to set
# networking.interfaces.iot.useDHCP = true on the host and this module points
# the server's mDNS interface at `iot`. The firewall gate in iot-network.nix
# refuses inbound multicast mDNS (UDP 5353) on `iot`, so discovery stays
# blocked until that rule is added with #223.
_: {
  flake.modules.nixos.matter-server =
    { hostSpec, lib, ... }:
    {
      myObservability.monitoredSystemdUnits = [ "matterjs-server" ];

      myRecovery.apps.matterjs-server = {
        kind = "volume";
        order = 130;
        units = [ "matterjs-server.service" ];
        stateRefs = [
          {
            kind = "native";
            name = "matterjs-server";
          }
        ];
        health.url = "http://127.0.0.1:5580/health";
      };

      services.matterjs-server = {
        enable = true;
        # Home Assistant's Matter vendor ID, plus the mDNS interface when the
        # host has an IoT trunk.
        extraArgs = [
          "--vendorid=4939"
        ]
        ++ lib.optional (hostSpec.iotTrunkInterface != null) "--primary-interface=iot";
      };

      # DynamicUser puts state under /var/lib/private/<service>; the public
      # /var/lib/matterjs-server is a symlink. Preserve the actual storage
      # path (same pattern as authentik). dynamicUser makes the preservation
      # entry match systemd's on-disk owner rather than resetting it (#949).
      myAppState.matterjs-server = {
        stateDir = "/var/lib/private/matterjs-server";
        dynamicUser = true;
      };
    };
}
