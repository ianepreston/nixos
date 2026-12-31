# Agent SSH observation target (#1583).
#
# A host with `myAgentObserve.enable` publishes one named, read-only target,
# `<hostName>-agent-observe`, for trusted agent sessions on the workstations.
# It is separate from `sandbox-observe`: a dedicated Ed25519 key in
# `nix-secrets`, authorized only for the `agent-observe` account, replaces
# the sandbox CA, and the broker covers more fixed read-only reads.
#
# The account has no journal or network access of its own. Its client relays
# each request to a socket-activated broker instance that holds journal read
# access and loopback-only network access, authorizes the request against a
# fixed grammar, and writes a metadata-only audit record
# (`journalctl -t agent-observe` / the `agent-observe@*` units).
#
# Containment: set `myAgentObserve.enable = false` (or remove this import)
# and deploy. The account, sshd block, socket and broker go with it.
{ inputs, hostSpecs, ... }:
let
  allHostSpecs = hostSpecs;
in
{
  flake.modules.nixos.agent-observe =
    {
      config,
      lib,
      pkgs,
      hostSpec,
      ...
    }:
    let
      cfg = config.myAgentObserve;
      account = "agent-observe";
      target = "${hostSpec.hostName}-agent-observe";
      broker = pkgs.writers.writePython3Bin "agent-observe" {
        flakeIgnore = [
          "E501"
          "E203"
          "W503"
        ];
      } (builtins.readFile ./_agent-observe/broker.py);
      # Endpoints come from their producers' published contract; the
      # fallbacks keep a misconfigured host on its assertions instead of an
      # evaluation error while reading the missing attribute.
      vlEndpoint = config.myServiceEndpoints.victorialogs or null;
      vmEndpoint = config.myServiceEndpoints.victoriametrics or null;
      retentionSeconds =
        endpoint:
        if endpoint != null && endpoint.retentionDays != null then endpoint.retentionDays * 86400 else 0;
      brokerConfig = pkgs.writeText "agent-observe.json" (
        builtins.toJSON {
          inherit account target;
          withheld_units = lib.unique cfg.withheldUnits;
          victorialogs_url = if vlEndpoint != null then vlEndpoint.url else "";
          victoriametrics_url = if vmEndpoint != null then vmEndpoint.url else "";
          history_retention_seconds = retentionSeconds vlEndpoint;
          metrics_retention_seconds = retentionSeconds vmEndpoint;
        }
      );
      etcDir = "agent-observe";
    in
    {
      options.myAgentObserve = {
        enable = lib.mkEnableOption ''
          the read-only agent SSH observation target. Off by default; when
          enabled the host creates the `agent-observe` account and broker and
          publishes a manifest for the workstation `agent-observe-client`
          module'';
        withheldUnits = lib.mkOption {
          type = lib.types.listOf (lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9@:._-]{0,127}");
          default = [ "caddy.service" ];
          description = ''
            Exact systemd unit names whose `logs` and `history` reads the
            agent observation broker refuses. `status` remains available for
            them. Extend the default with units whose logs carry credentials,
            client addresses or user content.
          '';
          example = [
            "caddy.service"
            "authentik.service"
          ];
        };
        manifest = lib.mkOption {
          type = lib.types.nullOr lib.types.attrs;
          readOnly = true;
          default =
            if cfg.enable then
              {
                alias = target;
                host = hostSpec.hostName;
                address = hostSpec.serverLanIp;
                port = builtins.head config.services.openssh.ports;
                inherit account;
              }
            else
              null;
          defaultText = lib.literalMD "derived from `hostSpec` and the host's SSH port, or null when `myAgentObserve.enable` is false";
          description = ''
            The public, non-secret description of this host's agent SSH
            observation target, or null when disabled. The workstation
            `agent-observe-client` module reads it to render each
            `<hostName>-agent-observe` SSH alias and its key.
          '';
        };
      };

      config = lib.mkIf cfg.enable {
        assertions = [
          {
            assertion = hostSpec.serverLanIp != null;
            message = "myAgentObserve.enable on ${hostSpec.hostName} needs hostSpec.serverLanIp: the workstation SSH alias connects to that address.";
          }
          {
            assertion = vlEndpoint != null && vlEndpoint.retentionDays != null;
            message = "myAgentObserve.enable on ${hostSpec.hostName} needs myServiceEndpoints.victorialogs with retentionDays set (published by modules/system/victorialogs.nix).";
          }
          {
            assertion = vmEndpoint != null && vmEndpoint.retentionDays != null;
            message = "myAgentObserve.enable on ${hostSpec.hostName} needs myServiceEndpoints.victoriametrics with retentionDays set (published by modules/system/victoriametrics.nix).";
          }
        ];

        users = {
          users.${account} = {
            isSystemUser = true;
            group = account;
            description = "Agent read-only observation (#1583)";
            home = "/var/empty";
            createHome = false;
            # sshd runs `<shell> -c <ForceCommand>`; making the shell the
            # broker client too means no path reaches a real shell.
            shell = "${broker}/bin/agent-observe";
            hashedPassword = "!";
          };
          groups.${account} = { };
        };

        environment.etc."${etcDir}/authorized_keys" = {
          source = ./_agent-observe/client.pub;
          mode = "0444";
        };

        # Appended after the global settings; a Match block must come last.
        services.openssh.extraConfig = ''
          Match User ${account}
            AuthorizedKeysFile /etc/${etcDir}/authorized_keys
            AuthenticationMethods publickey
            PubkeyAuthentication yes
            PasswordAuthentication no
            KbdInteractiveAuthentication no
            ExposeAuthInfo yes
            ForceCommand ${broker}/bin/agent-observe
            DisableForwarding yes
            PermitTunnel no
            PermitTTY no
            PermitUserRC no
            MaxSessions 1
        '';

        systemd = {
          sockets.agent-observe = {
            description = "Agent observation broker socket";
            wantedBy = [ "sockets.target" ];
            socketConfig = {
              ListenStream = "/run/agent-observe/broker.sock";
              Accept = true;
              MaxConnections = 4;
              SocketUser = "root";
              SocketGroup = account;
              SocketMode = "0660";
              DirectoryMode = "0755";
            };
          };
          services."agent-observe@" = {
            description = "Agent observation broker request";
            path = [
              config.systemd.package
              pkgs.curl
            ];
            environment.AGENT_OBSERVE_CONFIG = brokerConfig;
            serviceConfig = {
              ExecStart = "${broker}/bin/agent-observe serve";
              StandardInput = "socket";
              StandardOutput = "socket";
              StandardError = "journal";
              SyslogIdentifier = "agent-observe";
              RuntimeMaxSec = 60;
              DynamicUser = true;
              # Journal read access lives here, never on the SSH account.
              SupplementaryGroups = [ "systemd-journal" ];
              CapabilityBoundingSet = "";
              NoNewPrivileges = true;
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
              # No PrivateNetwork: the fixed query endpoints are on loopback.
              # The address filter leaves only localhost reachable.
              IPAddressAllow = [ "localhost" ];
              IPAddressDeny = [ "any" ];
              RestrictAddressFamilies = [
                "AF_UNIX"
                "AF_INET"
                "AF_INET6"
              ];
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

  flake.modules.homeManager.agent-observe-client =
    { config, lib, ... }:
    let
      targets = lib.filter (manifest: manifest != null) (
        map (spec: inputs.self.nixosConfigurations.${spec.hostName}.config.myAgentObserve.manifest) (
          lib.filter (
            spec: spec.serverLanIp != null && builtins.hasAttr spec.hostName inputs.self.nixosConfigurations
          ) (lib.attrValues allHostSpecs)
        )
      );
      keyPath = "${config.home.homeDirectory}/.ssh/agent-observe";
    in
    {
      imports = [ inputs.self.modules.homeManager.sops ];

      sops.secrets."agent-observe/ssh_key" = {
        sopsFile = "${inputs.nix-secrets}/sops/agent-observe.yaml";
        path = keyPath;
      };

      programs.ssh.settings = lib.listToAttrs (
        map (
          manifest:
          lib.nameValuePair manifest.alias {
            HostName = manifest.address;
            HostKeyAlias = manifest.host;
            User = manifest.account;
            Port = manifest.port;
            IdentityFile = keyPath;
            IdentitiesOnly = true;
            BatchMode = true;
            PasswordAuthentication = false;
            KbdInteractiveAuthentication = false;
            PreferredAuthentications = "publickey";
            StrictHostKeyChecking = true;
            RequestTTY = false;
            ForwardAgent = false;
            ConnectTimeout = 8;
          }
        ) targets
      );
    };
}
