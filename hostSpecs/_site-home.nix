# The home site's network devices; schema in ./_site-inventory.nix. Adding,
# readdressing or (un)scraping a device is an edit here, not in a consumer.
let
  # One SNMPv3 auth (`omada_v3`) covers every Omada device. Switches walk
  # if_mib + system; APs add TP-Link's `eap` tree for per-AP client counts.
  omadaSwitchSnmp = {
    enable = true;
    modules = [
      "if_mib"
      "system"
    ];
    authProfile = "omada_v3";
  };
  omadaApSnmp = {
    enable = true;
    modules = [
      "eap"
      "system"
      "if_mib"
    ];
    authProfile = "omada_v3";
  };
in
_: {
  config.sites.home.devices = {
    # pfSense. `ipv4` is its "Default" (mgmt VLAN) interface address, set
    # as the syslog Source Address, so every forwarded message arrives from
    # exactly this IP. bsnmpd serves standard mibII only (no UCD-SNMP).
    behemoth = {
      role = "router";
      address = "192.168.10.1";
      ipv4 = "192.168.10.1";
      logHost = "behemoth.ipreston.net";
      webUrl = "https://behemoth.ipreston.net:10443";
      snmp = {
        enable = true;
        modules = [
          "if_mib"
          "system"
        ];
        authProfile = "public_v2";
      };
    };

    # Synology.
    laconia = {
      role = "nas";
      address = "laconia.ipreston.net";
      smbHost = "laconia";
      photosUrl = "http://photos.laconia.ipreston.net";
      snmp = {
        enable = true;
        modules = [
          "synology"
          "if_mib"
          "system"
          "ucd_la_table"
          "ucd_memory"
          "ucd_system_stats"
        ];
        authProfile = "public_v2";
      };
    };

    # Omada switches and APs. SNMP is a site-level controller setting
    # pushed to every managed device; the controller itself is no agent.
    omada-switch-1 = {
      role = "switch";
      address = "192.168.15.2";
      snmp = omadaSwitchSnmp;
    };
    omada-switch-2 = {
      role = "switch";
      address = "192.168.15.3";
      snmp = omadaSwitchSnmp;
    };
    omada-ap-basement = {
      role = "ap";
      address = "omada-ap-basement.ipreston.net";
      snmp = omadaApSnmp;
    };
    omada-ap-upstairs = {
      role = "ap";
      address = "omada-ap-upstairs.ipreston.net";
      snmp = omadaApSnmp;
    };
  };
}
