# Sandbox SSH observation target (#782).
#
# A host whose hostSpec sets `sandboxObserveHostKey` publishes one named,
# read-only target, `<hostName>-observe`, for coding sandboxes. A sandbox
# that selects it (`[ssh] grants` in .sandbox.toml) gets a one-hour SSH user
# certificate from the workstation launcher. Here, that certificate:
#
# - is trusted only for the `sandbox-observe` account (TrustedUserCAKeys sits
#   inside its Match block, so the administrator account and every other host
#   ignore the CA), and only with this target's principal;
# - reaches only the broker: ForceCommand and the login shell are both the
#   broker client, with every forwarding, TTY and user-rc channel disabled;
# - can ask for the status and bounded journal of the units app owners
#   publish through `myObservability.sandboxInspectableUnits`, and nothing
#   else.
#
# The observer account has no journal access of its own. Its client relays
# each request to a socket-activated broker instance that holds journal read
# access, authorizes the request, and writes a metadata-only audit record
# (`journalctl -t sandbox-observe` / the `sandbox-observe@*` units).
#
# Containment: drop `sandboxObserveHostKey` (or this import) and deploy.
# Every certificate already issued expires within an hour.
_: {
  flake.modules.nixos.sandbox-observe =
    {
      config,
      lib,
      pkgs,
      hostSpec,
      ...
    }:
    let
      account = "sandbox-observe";
      target = "${hostSpec.hostName}-observe";
      units = lib.unique config.myObservability.sandboxInspectableUnits;
      port = builtins.head config.services.openssh.ports;
      broker = pkgs.writers.writePython3Bin "sandbox-observe" {
        flakeIgnore = [
          "E501"
          "E203"
          "W503"
        ];
      } (builtins.readFile ./_sandbox-observe/broker.py);
      brokerConfig = pkgs.writeText "sandbox-observe.json" (
        builtins.toJSON {
          inherit account target units;
        }
      );
      etcDir = "ssh/sandbox-observe";
    in
    {
      options.mySandboxObserve.manifest = lib.mkOption {
        type = lib.types.nullOr lib.types.attrs;
        readOnly = true;
        default =
          if hostSpec.sandboxObserveHostKey == null then
            null
          else
            {
              name = target;
              host = hostSpec.hostName;
              address = hostSpec.serverLanIp;
              inherit port account units;
              host_key = hostSpec.sandboxObserveHostKey;
              principal = target;
              capability = "observe";
            };
        defaultText = lib.literalMD "derived from hostSpec and `myObservability.sandboxInspectableUnits`";
        description = ''
          The public, non-secret description of this host's sandbox SSH
          observation target, or null when it publishes none. The
          workstation `sandbox` launcher (modules/programs/coding-sandbox.nix)
          reads it to render `[ssh]` grants: endpoint, pinned host key,
          account, certificate principal and published units.
        '';
      };

      config = lib.mkIf (hostSpec.sandboxObserveHostKey != null) {
        assertions = [
          {
            assertion = hostSpec.serverLanIp != null;
            message = "sandboxObserveHostKey on ${hostSpec.hostName} needs hostSpec.serverLanIp: the sandbox's network grant is that exact address.";
          }
        ];

        users = {
          users.${account} = {
            isSystemUser = true;
            group = account;
            description = "Coding-sandbox read-only observation (#782)";
            home = "/var/empty";
            createHome = false;
            # sshd runs `<shell> -c <ForceCommand>`; making the shell the
            # broker client too means no path reaches a real shell.
            shell = "${broker}/bin/sandbox-observe";
            hashedPassword = "!";
          };
          groups.${account} = { };
        };

        environment.etc = {
          "${etcDir}/user-ca.pub" = {
            source = ./_sandbox-observe/user-ca.pub;
            mode = "0444";
          };
          "${etcDir}/principals" = {
            text = "${target}\n";
            mode = "0444";
          };
        };

        # Appended after the global settings; a Match block must come last.
        services.openssh.extraConfig = ''
          Match User ${account}
            TrustedUserCAKeys /etc/${etcDir}/user-ca.pub
            AuthorizedPrincipalsFile /etc/${etcDir}/principals
            AuthorizedKeysFile none
            AuthenticationMethods publickey
            PubkeyAuthentication yes
            PasswordAuthentication no
            KbdInteractiveAuthentication no
            ExposeAuthInfo yes
            ForceCommand ${broker}/bin/sandbox-observe
            DisableForwarding yes
            PermitTunnel no
            PermitTTY no
            PermitUserRC no
            MaxSessions 1
        '';

        systemd = {
          sockets.sandbox-observe = {
            description = "Coding-sandbox observation broker socket";
            wantedBy = [ "sockets.target" ];
            socketConfig = {
              ListenStream = "/run/sandbox-observe/broker.sock";
              Accept = true;
              MaxConnections = 4;
              SocketUser = "root";
              SocketGroup = account;
              SocketMode = "0660";
              DirectoryMode = "0755";
            };
          };
          services."sandbox-observe@" = {
            description = "Coding-sandbox observation broker request";
            path = [ config.systemd.package ];
            environment.SANDBOX_OBSERVE_CONFIG = brokerConfig;
            serviceConfig = {
              ExecStart = "${broker}/bin/sandbox-observe serve";
              StandardInput = "socket";
              StandardOutput = "socket";
              StandardError = "journal";
              SyslogIdentifier = "sandbox-observe";
              RuntimeMaxSec = 60;
              DynamicUser = true;
              # Journal read access lives here, never on the SSH account.
              SupplementaryGroups = [ "systemd-journal" ];
              CapabilityBoundingSet = "";
              NoNewPrivileges = true;
              PrivateNetwork = true;
              PrivateDevices = true;
              PrivateTmp = true;
              ProtectSystem = "strict";
              ProtectHome = true;
              ProtectKernelTunables = true;
              ProtectKernelModules = true;
              ProtectKernelLogs = true;
              ProtectControlGroups = true;
              ProtectClock = true;
              ProtectHostname = true;
              ProtectProc = "invisible";
              RestrictAddressFamilies = [ "AF_UNIX" ];
              RestrictNamespaces = true;
              RestrictRealtime = true;
              RestrictSUIDSGID = true;
              LockPersonality = true;
              SystemCallArchitectures = "native";
              SystemCallFilter = [ "@system-service" ];
              UMask = "0077";
            };
          };
        };
      };
    };
}
