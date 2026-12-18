# Typed site inventory: the router, NAS, switches and access points of a
# site, declared once (`_site-home.nix`) and selected per host by
# `hostSpecs.<host>.site`. Hosts read the selected site as
# `hostSpec.siteInventory`, whose derived views (`router`, `nas`,
# `snmpTargets`) are what consumers use; no consumer embeds a device
# literal of its own.
#
# A device keeps its identities apart, because consumers already depend on
# each spelling and conflating them would silently change a rendered value:
#   - `address`: what a client dials (SNMP target and `instance` label, NFS
#     server);
#   - `ipv4`: the literal source address an address-matching rule needs
#     (Vector's syslog firewall rule);
#   - `logHost`: the hostname the device writes into its own syslog lines;
#   - `smbHost`: the server name in `//<smbHost>/<share>` CIFS sources;
#   - `webUrl`: the device's admin UI URL, independent of its dial address;
#   - `photosUrl`: the NAS photo app's URL, which can use its own vhost.
# SNMP credentials stay in sops: `snmp.authProfile` names an auth entry of
# the rendered snmp.yml (modules/system/snmp-exporter.nix), never a secret.
#
# A malformed site fails evaluation when a host reads any derived view,
# listing every entry of `problems`; `checks.site-inventory` holds the
# fixtures.
{ lib, ... }:
let
  inherit (lib) types mkOption;

  roles = [
    "router"
    "nas"
    "switch"
    "ap"
  ];

  # Fields a consumer of that role reads, checked when the site is read.
  requiredByRole = {
    router = [
      "ipv4"
      "logHost"
    ];
    nas = [ "smbHost" ];
    switch = [ ];
    ap = [ ];
  };
  # Roles every site must have exactly one of: their consumers read "the"
  # router or NAS.
  singletonRoles = [
    "router"
    "nas"
  ];

  nullableStr =
    description:
    mkOption {
      type = types.nullOr types.nonEmptyStr;
      default = null;
      inherit description;
    };

  nullableUrl =
    description:
    mkOption {
      type = types.nullOr (types.strMatching "https?://[^[:space:]]+");
      default = null;
      inherit description;
    };

  deviceType = types.submodule {
    options = {
      role = mkOption {
        type = types.enum roles;
        description = "What the device is to this flake's consumers. A site has exactly one `router` and one `nas`; `switch` and `ap` may repeat.";
      };
      address = mkOption {
        type = types.nonEmptyStr;
        description = "Name or IP address clients connect to: the SNMP target (and so its `instance` label) and, for the NAS, the NFS server.";
      };
      ipv4 = mkOption {
        type = types.nullOr (types.strMatching "([0-9]{1,3}\\.){3}[0-9]{1,3}");
        default = null;
        description = "Literal IPv4 address the device sends from, for address-matching rules such as Vector's syslog firewall source. Required for the router.";
      };
      logHost = nullableStr "Hostname the device writes into its own syslog messages, which log selectors match as `host`. Required for the router.";
      smbHost = nullableStr "Server name SMB clients use in `//<smbHost>/<share>`. Required for the NAS.";
      webUrl = nullableUrl "HTTP(S) URL of the device's admin UI, including any non-default port. Independent of the address clients dial; null when no web UI is published.";
      photosUrl = nullableUrl "HTTP(S) URL of the NAS photo app, which may use a separate vhost from the NAS admin UI; null when no photo app is published.";
      snmp = mkOption {
        default = { };
        description = "Scheduled SNMP collection. Enabled devices are scraped by the VictoriaMetrics job for their role, so every enabled device of one role shares `modules` and `authProfile`.";
        type = types.submodule {
          options = {
            enable = lib.mkEnableOption "scheduled SNMP walks of this device";
            modules = mkOption {
              type = types.listOf types.nonEmptyStr;
              default = [ ];
              description = "snmp_exporter generator modules to walk, in request order.";
            };
            authProfile = nullableStr "Auth name in the rendered snmp.yml (modules/system/snmp-exporter.nix) whose credentials sops substitutes; a reference, never a credential.";
          };
        };
      };
    };
  };

  siteType = types.submodule (
    { name, config, ... }:
    let
      inherit (config) devices;
      devicesWithRole = role: lib.filterAttrs (_: d: d.role == role) devices;
      snmpDevices = role: lib.filterAttrs (_: d: d.snmp.enable) (devicesWithRole role);

      singletonProblems = lib.concatMap (
        role:
        let
          found = lib.attrNames (devicesWithRole role);
        in
        lib.optional (lib.length found != 1)
          "sites.${name}: exactly one device needs role = \"${role}\"; found ${toString (lib.length found)}${
            lib.optionalString (found != [ ]) " (${lib.concatStringsSep ", " found})"
          }."
      ) singletonRoles;

      fieldProblems = lib.concatLists (
        lib.mapAttrsToList (
          deviceName: d:
          map (field: "sites.${name}.devices.${deviceName}.${field}: required for role = \"${d.role}\".") (
            lib.filter (field: d.${field} == null) requiredByRole.${d.role}
          )
          ++ lib.optional (
            d.snmp.enable && d.snmp.modules == [ ]
          ) "sites.${name}.devices.${deviceName}.snmp.modules: required when snmp.enable is true."
          ++ lib.optional (
            d.snmp.enable && d.snmp.authProfile == null
          ) "sites.${name}.devices.${deviceName}.snmp.authProfile: required when snmp.enable is true."
        ) devices
      );

      snmpProblems = lib.concatMap (
        role:
        let
          enabled = snmpDevices role;
          settings = lib.unique (
            lib.mapAttrsToList (_: d: { inherit (d.snmp) modules authProfile; }) enabled
          );
        in
        lib.optional (lib.length settings > 1)
          "sites.${name}: SNMP-enabled devices with role = \"${role}\" (${lib.concatStringsSep ", " (lib.attrNames enabled)}) share one scrape job, so they need identical snmp.modules and snmp.authProfile."
      ) roles;

      problems = singletonProblems ++ fieldProblems ++ snmpProblems;
      checked =
        value:
        if problems == [ ] then
          value
        else
          throw "Invalid site inventory: ${lib.concatStringsSep " " problems}";
      the = role: lib.head (lib.attrValues (devicesWithRole role));
    in
    {
      options = {
        devices = mkOption {
          type = types.attrsOf deviceType;
          description = "The site's network devices, keyed by a stable device name. Devices of one role are listed to consumers in name order.";
        };
        problems = mkOption {
          type = types.listOf types.str;
          readOnly = true;
          default = problems;
          description = "Every validation failure of this site; reading `router`, `nas` or `snmpTargets` fails listing them.";
        };
        router = mkOption {
          type = types.raw;
          readOnly = true;
          default = checked (the "router");
          description = "The site's one router device.";
        };
        nas = mkOption {
          type = types.raw;
          readOnly = true;
          default = checked (the "nas");
          description = "The site's one NAS device.";
        };
        snmpTargets = mkOption {
          type = types.raw;
          readOnly = true;
          default = checked (
            lib.genAttrs roles (
              role:
              let
                enabled = snmpDevices role;
                first = lib.head (lib.attrValues enabled);
              in
              if enabled == { } then
                null
              else
                {
                  inherit (first.snmp) modules authProfile;
                  targets = lib.mapAttrsToList (_: d: d.address) enabled;
                }
            )
          );
          description = "Per role, the SNMP-enabled devices' shared `modules` and `authProfile` and their `targets` (addresses, in device-name order); null for a role with no SNMP-enabled device.";
        };
      };
    }
  );
in
{
  options.sites = mkOption {
    type = types.attrsOf siteType;
    description = "Typed inventory of each site's network devices. A host selects one with `hostSpecs.<host>.site`.";
  };
}
