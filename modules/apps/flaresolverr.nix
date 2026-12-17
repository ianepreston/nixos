# FlareSolverr - proxy that solves Cloudflare/DDoS-GUARD challenges so
# indexers can be scraped. Consumed internally by the *arr stack
# (prowlarr) and shelfmark, which need it for sources behind Cloudflare.
#
# Native services.flaresolverr from nixpkgs. Stateless — the
# upstream service keeps no on-disk state (HOME is a RuntimeDirectory),
# so like decluttarr it has no preservation entry, no backup path, and
# no recovery task.
#
# Consumers reach it through `myServiceEndpoints.flaresolverr`: host
# processes at `url`, podman containers at `containerUrl` over the
# already-trusted podman bridge — flaresolverr binds 0.0.0.0 by default.
# Both are the base URL; the request API is its `/v1` path.
#
# LAN exposure: the port is also opened to the home LAN subnet
# (192.168.10.0/24) so other devices on the network — off the server —
# can use it to solve challenges. The rule is source-restricted rather
# than opened globally: it does NOT reach the internet-facing side (the
# host sits behind NAT anyway) and deliberately excludes the isolated
# iot VLAN (192.168.30.0/24, see iot-network.nix). Restricting by source
# CIDR keeps this interface-name-agnostic — the LAN NIC is enp1s0 on
# hpp-1 but enp8s0 on amos1, and both live on 192.168.10.0/24. IPv4-only
# (iptables); the LAN is v4, so no ip6tables rule is needed.
_: {
  flake.modules.nixos.flaresolverr =
    { config, lib, ... }:
    let
      inherit (config.services.flaresolverr) port;
    in
    {
      myObservability.monitoredSystemdUnits = [ "flaresolverr" ];

      services.flaresolverr.enable = true;

      myServiceEndpoints.flaresolverr = lib.mkIf config.services.flaresolverr.enable {
        url = "http://127.0.0.1:${toString port}";
        containerUrl = "http://${config.myContainerNetwork.default.hostAlias}:${toString port}";
        unit = "flaresolverr.service";
      };

      networking.firewall.extraCommands = ''
        iptables -A nixos-fw -p tcp -s 192.168.10.0/24 --dport ${toString port} -j nixos-fw-accept
      '';
      networking.firewall.extraStopCommands = ''
        iptables -D nixos-fw -p tcp -s 192.168.10.0/24 --dport ${toString port} -j nixos-fw-accept || true
      '';
    };
}
