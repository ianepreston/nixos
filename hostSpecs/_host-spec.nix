{
  inputs,
  lib,
  config,
  ...
}:
let
  inherit (config) sites;
  environments = [
    "dev"
    "prod"
  ];
  environmentType = lib.types.enum environments;
  environmentShareType = lib.types.submodule {
    options = {
      content = lib.mkOption {
        type = lib.types.strMatching "[^/]+";
        description = "NAS content share name, relative to the NFS volume or SMB server.";
      };
      backups = lib.mkOption {
        type = lib.types.strMatching "[^/]+";
        description = "NAS backup share name, relative to the NFS volume.";
      };
      smbMountPoint = lib.mkOption {
        type = lib.types.strMatching "/.+";
        description = "Absolute local mount path for this environment's SMB content share.";
      };
      smbCredentialsSecret = lib.mkOption {
        type = lib.types.nonEmptyStr;
        description = "Existing sops.secrets key whose path supplies this environment's SMB credentials; never a secret value.";
      };
    };
  };
in
{
  options.hostSpecs = lib.mkOption {
    description = "AttrSet of Host Configuration Options";
    type = lib.types.attrsOf (
      lib.types.submodule (
        { config, ... }:
        {
          options = {
            hostName = lib.mkOption {
              type = lib.types.str;
              description = "The hostname of the host";
            };
            hostNameFile = lib.mkOption {
              type = lib.types.str;
              description = "The filename for host specific configs";
              default = config.hostName;
            };
            username = lib.mkOption {
              type = lib.types.str;
              description = "The username of the host";
              default = "ipreston";
            };
            email = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              description = "The email of the user";
            };
            userFullName = lib.mkOption {
              type = lib.types.str;
              description = "The full name of the user";
              default = "Ian Preston";
            };
            gh_user = lib.mkOption {
              type = lib.types.str;
              description = "GitHub Username";
              default = "ianepreston";
            };
            isMinimal = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Used to indicate a minimal host";
            };
            serverEnvironment = lib.mkOption {
              type = lib.types.nullOr environmentType;
              default = null;
              description = "Server environment: \"dev\" => server-dev (1029), \"prod\" => server-prod (1030). null on non-server hosts.";
            };
            environmentShares = lib.mkOption {
              type = lib.types.submodule {
                options = lib.genAttrs environments (_: lib.mkOption { type = environmentShareType; });
              };
              readOnly = true;
              default = {
                dev = {
                  content = "dev-content";
                  backups = "server-dev-backups";
                  smbMountPoint = "/mnt/dev_content";
                  smbCredentialsSecret = "smb-secrets-dev";
                };
                prod = {
                  content = "content";
                  backups = "server-prod-backups";
                  smbMountPoint = "/mnt/content";
                  smbCredentialsSecret = "smb-secrets-prod";
                };
              };
              description = "Authoritative per-environment NAS share metadata, shared by all hosts. NFS and SMB mount consumers read this contract rather than maintaining private environment tables. The NAS server names they mount from come from `siteInventory.nas`, separately from share selection.";
            };
            site = lib.mkOption {
              type = lib.types.enum (lib.attrNames sites);
              default = "home";
              description = "Which entry of the typed site inventory (`sites`, hostSpecs/_site-inventory.nix) this host lives at.";
            };
            siteInventory = lib.mkOption {
              type = lib.types.raw;
              readOnly = true;
              default = sites.${config.site};
              defaultText = lib.literalExpression "sites.\${config.site}";
              description = "The selected site's inventory. Consumers read its validated views (`router`, `nas`, `snmpTargets`) for device addresses, log identity, SMB spelling and SNMP selections instead of copying a literal.";
            };
            otherServerEnvironment = lib.mkOption {
              type = lib.types.nullOr environmentType;
              readOnly = true;
              default =
                if config.serverEnvironment == null then
                  null
                else if config.serverEnvironment == "dev" then
                  "prod"
                else
                  "dev";
              defaultText = lib.literalExpression "the opposite dev/prod environment (null on non-server hosts)";
              description = "The other of the two server environments, whose NFS content and backup shares are exposed alongside this server's own shares. null when serverEnvironment is unset.";
            };
            validationTarget = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Whether `task validate:<host>` (scripts/validate-host.py) may preflight, check and switch this host. Only a dev server that is a real ssh target sets this; the driver also requires serverEnvironment = \"dev\" and refuses every other host before connecting.";
            };
            buildAllOrder = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              default = null;
              example = 10;
              description = "Position of this host's nixosConfiguration in `task build-all` (`flake.lib.hostInventory.buildAll`), lowest first; two hosts may not share one. null leaves the host out, so a test, installer or retired configuration is never built by default.";
            };
            sshAuditOrder = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              default = null;
              example = 10;
              description = "Position of this host among `task ssh:verify-keys`'s default HOSTS (`flake.lib.hostInventory.sshAudit`), lowest first, ordered together with `myHostInventory.externalSshTargets`; no two targets may share one. null leaves the host out. Set it only on a host operators reach by ssh under its flake name.";
            };
            # Read-only identities aligned with the NAS. server-users.nix
            # creates them; consumers read this contract instead of services/users.
            serverUser = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              readOnly = true;
              default = if config.serverEnvironment != null then "server-${config.serverEnvironment}" else null;
              defaultText = lib.literalExpression ''if config.serverEnvironment != null then "server-''${config.serverEnvironment}" else null'';
              description = "NFS-pinned shared server username (\"server-dev\"/\"server-prod\"). null on non-server hosts.";
            };
            serverUid = lib.mkOption {
              type = lib.types.nullOr lib.types.int;
              readOnly = true;
              default =
                if config.serverEnvironment != null then
                  {
                    dev = 1029;
                    prod = 1030;
                  }
                  .${config.serverEnvironment}
                else
                  null;
              defaultText = lib.literalExpression "{ dev = 1029; prod = 1030; }.\${config.serverEnvironment} (null on non-server hosts)";
              description = "UID for serverUser, aligned to the Synology NAS (dev=1029, prod=1030). null on non-server hosts.";
            };
            serverGroup = lib.mkOption {
              type = lib.types.str;
              readOnly = true;
              default = "servers";
              description = "Group name for the shared server user (matches the NAS group).";
            };
            serverGid = lib.mkOption {
              type = lib.types.int;
              readOnly = true;
              default = 65536;
              description = "GID for serverGroup, aligned to the Synology NAS.";
            };
            serverDomain = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Base domain under which this host exposes apps (e.g. \"dnix.ipreston.net\"). Apps compose \"<app>.\${serverDomain}\". null on non-server hosts.";
            };
            serverLanIp = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Static LAN IPv4 address for this server. Used by local consumers that need the server's L3 address, such as Caddy access-log exclusions pinning a probe's source. null on non-server hosts.";
            };
            lanAddress = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = config.serverLanIp;
              defaultText = lib.literalExpression "config.serverLanIp";
              example = "workstation.example.net";
              description = "Name or IP address other LAN hosts reach this host at, read by fleet-level contracts such as `flake.lib.inferenceFleet`. Set it on a host without a static server address, such as a workstation the router registers by name from its DHCP reservation. null when other hosts have no address for it.";
            };
            sandboxObserveHostKey = lib.mkOption {
              type = lib.types.nullOr (lib.types.strMatching "ssh-ed25519 [A-Za-z0-9+/]+={0,2}");
              default = null;
              example = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA...";
              description = "This host's own Ed25519 SSH host public key (no comment), pinned for coding-sandbox SSH observation grants. Setting it publishes the `<hostName>-observe` target: the host gains the `sandbox-observe` account and broker (modules/system/sandbox-observe.nix), and NixOS workstations' `sandbox` launcher offers the target by name. null publishes nothing. Read it from the host itself (`/etc/ssh/ssh_host_ed25519_key.pub`), never from a scan.";
            };
            iotTrunkInterface = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Name of the physical NIC that carries the tagged IoT VLAN (vlan30) for Home Assistant's macvlan child. Host-specific because predictable interface names depend on PCI topology. null on hosts that don't run HA, or that run HA without IoT VLAN access (e.g. test VMs).";
            };
            isWork = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Used to indicate a host that uses work resources";
            };
            # Sometimes we can't use pkgs.stdenv.isLinux due to infinite recursion
            isDarwin = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Used to indicate a host that is darwin";
            };
            home = lib.mkOption {
              type = lib.types.str;
              description = "The home directory of the user";
              default = if config.isDarwin then "/Users/${config.username}" else "/home/${config.username}";
            };
            sopsFile = lib.mkOption {
              type = lib.types.path;
              description = "Path to the per-host sops YAML file in the nix-secrets repo.";
              default = "${inputs.nix-secrets}/sops/${config.hostName}.yaml";
              defaultText = lib.literalExpression "\"\${inputs.nix-secrets}/sops/\${config.hostName}.yaml\"";
            };
          };
        }
      )
    );
  };
}
