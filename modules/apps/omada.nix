# Omada Controller - TP-Link SDN controller (switches + APs).
#
# In `prodOnlyApps`: amos1 runs the sole instance. A second controller on the
# same broadcast domain would also answer device discovery, so a
# factory-default switch or AP could be adopted into the wrong one. A test
# instance must sit somewhere that can't see the LAN's discovery broadcasts.
#
# ## Container, not a nixpkgs module
#
# nixpkgs has no `omada` package or module, so this is a container per
# docs/agents/app-packaging.md. `mbentley/omada-controller` bundles the
# controller JAR and its embedded MongoDB. v6 needs MongoDB 8, which needs AVX
# on amd64 (upstream ships `mongodb8_cpu_support_check.sh`). The `-openj9` tag
# runs on OpenJ9, which upstream measures at 30-50% less memory than HotSpot.
#
# ## `--network=host`
#
# Devices find the controller by broadcasting to 255.255.255.255:29810; a
# podman bridge never sees broadcasts, so without host networking every device
# would need its inform URL set by hand. The cost is that every port binds
# 0.0.0.0, so the host firewall is the gate (see the firewall block). vlan30
# can't reach any of it: iot-network.nix's deny chain is the first rule in
# nixos-fw for `-i iot`, ahead of every accept here.
#
# ## Web ports are declared here, not in the controller
#
# `WEB_CONFIG_OVERRIDE=true` must stay set **permanently**. The `*_PORT` env
# vars only reach `omada.properties` (rewritten by the entrypoint each start);
# the controller binds from its own mongo copy, `systemsetting.web_port_setting`,
# unless `web.config.override` makes properties win. The controller never
# writes the resolved value back, so removing the override reverts to whatever
# mongo holds. Consequence: a web listener port changed in the Omada UI is
# reverted on the next container start — change the listener ports here.
#
# The override only moves the listeners. Controller 6.4 serves firmware
# images on the upgrade HTTPS listener (8044) and answers 404 for them on the
# management port (8043). The download link it hands devices is built from
# the stored `web_port_setting.upgrade_https`, which the override does not
# rewrite; point it at 8044 by hand before upgrading a device — see
# `_omada/README.md`.
#
# ## Auth
#
# Forward-auth (Infrastructure group) gates the browser path; Omada's own
# local admin login still sits behind it. Real SSO is possible over SAML
# (https://integrations.goauthentik.io/networking/omada-controller/) but needs
# a SAML shape in `myAuthentik` and IDs the controller generates at first run
# (Entity ID, omadacId), so a rebuilt controller needs re-bootstrapping.
# Tracked in #520.
#
# No `bypassAuthPaths`: the API is session-cookie based, so no route carries
# its own auth. Adoption traffic never goes through Caddy.
#
# ## Don't trust the audit log for unattended events
#
# The controller's audit log records nothing its own scheduler does: every
# `auto_site_upgrade` / `plan_site_upgrade` run instead logs
#
#   WARN c.t.s.o.m.c.a.a(): Audit Log send failed Error.OmadacId ...,
#   auditLogKey DEVICE_ROLLING_UPGRADE, operator System, ip
#
# and drops the record (upstream defect, #585). So a failed scheduled upgrade
# leaves no trace in the UI; `OmadaFirmwareUpgradeFailed` below detects it from
# the application log instead. That WARN also fires on successful upgrades, so
# it is not itself a failure signal. Re-check on controller bumps: the alert's
# failure line shape is confirmed on 6.4.0.53-openj9, and upgrades complete on
# 6.4.0.53 once `upgrade_https` is set to 8044 (see `_omada/README.md`). The
# audit-log WARN shape was last confirmed on 6.3.0.44-openj9, not re-checked on
# 6.4.0.53.
_: {
  flake.modules.nixos.omada =
    { config, lib, ... }:
    let
      # Management HTTPS: the UI Caddy proxies to, and the admin UI.
      # Deliberately NOT in the flat allowlist; source-scoped in the
      # networking.firewall block.
      manageHttpsPort = 8043;
      # Firmware upgrade HTTPS listener (controller 6.4+). Also kept out of
      # the flat allowlist and source-scoped in the networking.firewall block.
      upgradeHttpsPort = 8044;
      # Guest portal HTTPS. Not firewalled open: no guest portal is in use.
      portalHttpsPort = 8843;
      # Device-facing TCP range. 29811-29813 serve v4 firmware, 29814
      # v5, 29815/29816 v5.9+, 29817 v6.0+.
      deviceTcpPorts = lib.range 29811 29817;
      sourceRules = import ../system/_firewall/source-rules.nix { inherit lib; };
    in
    {
      myObservability.monitoredSystemdUnits = [ "podman-omada" ];

      myRecovery.apps.omada = {
        kind = "volume";
        order = 170;
        units = [ "podman-omada.service" ];
        stateRefs = [
          {
            kind = "container";
            name = "omada";
          }
        ];
        health = {
          url = "http://127.0.0.1:8088/";
          expect = "302";
          retries = 60;
        };
      };

      myObservability.logRuleGroups.omada.groups = [
        {
          name = "omada-firmware";
          type = "vlogs";
          interval = "5m";
          rules = [
            {
              # The terminal controller WARN carries both the failed device
              # and the stage; the audit log does not record unattended
              # upgrades, so this is deliberately log-derived.
              alert = "OmadaFirmwareUpgradeFailed";
              expr = ''
                unit:="podman-omada.service" "status sent to frontend is DEVICE_FILE_DOWNLOAD_FAIL"
                  | extract "mac:<omada_mac> source status is"
                  | extract "finished upgrade process in <omada_stage>,"
                  | stats by (host, omada_mac, omada_stage) count() as failures
              '';
              labels.severity = "warning";
              annotations = {
                summary = "Omada firmware upgrade failed for {{ $labels.omada_mac }} ({{ $labels.omada_stage }})";
                description = "The Omada controller on {{ $labels.host }} gave up upgrading {{ $labels.omada_mac }} {{ $value }} time(s) in 5 minutes, in stage {{ $labels.omada_stage }}. Adopted devices fetch the image from the controller's upgrade listener on 8044 (the management port 8043 returns 404 for it on controller 6.4), so check that the device can reach 8044 and that mongo systemsetting.web_port_setting.upgrade_https is 8044 — see the firewall block in modules/apps/omada.nix and modules/apps/_omada/README.md. Do not expect the controller's audit log to corroborate: it records nothing for scheduled upgrades.";
              };
            }
          ];
        }
      ];

      myContainerApp.omada = {
        # `--network=host`: nothing to publish; Caddy reaches the UI on
        # loopback at manageHttpsPort.
        port = null;
        stateDirs = [
          "/var/lib/containers/omada"
          "/var/lib/containers/omada/data"
          "/var/lib/containers/omada/logs"
        ];
        # The image's entrypoint starts as root, reconciles PUSERNAME/
        # PGROUP to PUID/PGID, chowns its data dirs, then `gosu`es down —
        # the linuxserver.io shape, so PUID/PGID env rather than a
        # `--user` override.
        linuxServer = true;
      };

      # The intentionally small local contract for controller consumers.
      # Keep container details private so they can change without requiring
      # consumers to inspect virtualisation.oci-containers directly.
      myServiceEndpoints.omada = {
        url = "https://127.0.0.1:${toString manageHttpsPort}";
        unit = "podman-omada.service";
      };

      virtualisation.oci-containers.containers.omada = {
        # renovate: datasource=docker depName=mbentley/omada-controller
        image = "docker.io/mbentley/omada-controller:6.4.0.53-openj9";
        volumes = [
          "/var/lib/containers/omada/data:/opt/tplink/EAPController/data"
          "/var/lib/containers/omada/logs:/opt/tplink/EAPController/logs"
          # Rendered by the preStart below. Must be writable: the
          # entrypoint chowns the whole properties dir on every start.
          "/run/omada/log4j2.properties:/opt/tplink/EAPController/properties/log4j2.properties"
        ];
        environment = {
          MANAGE_HTTPS_PORT = toString manageHttpsPort;
          UPGRADE_HTTPS_PORT = toString upgradeHttpsPort;
          PORTAL_HTTPS_PORT = toString portalHttpsPort;
          # Permanent, not a migration flag: without it the controller binds
          # the web ports from its mongo copy and ignores the ports above.
          WEB_CONFIG_OVERRIDE = "true";
          # Cap the JVM: with no container memory limit it sizes its heap
          # from host RAM, far more than one site needs. Upstream's tuning
          # doc uses 128m/512m for a 2 GB pod; max doubled here.
          JAVA_MIN_HEAP_SIZE = "128m";
          JAVA_MAX_HEAP_SIZE = "1024m";
        };
        extraOptions = [
          "--network=host"
          # Upstream is explicit that the embedded MongoDB needs a long
          # shutdown grace or the database can be left corrupt (`docker
          # stop -t 60`). podman's default is 10s. The generated unit's
          # TimeoutStopSec is already 120, so this fits under it.
          "--stop-timeout=60"
        ];
      };

      # Quiet the idle firmware-upgrade poller (#588).
      #
      # `LocalFirmwareUpgradeMonitor` logs four lines every 5 s whether or
      # not an upgrade is running (~85k lines/day, one at WARN, so a level
      # filter alone isn't enough). Pinning the logger package
      # `com.tplink.smb.device.firmware.upgrade.local` to `error` removes it.
      # Nothing the firmware alert or audit-log warning relies on logs from
      # that package (they are `...upgrade.core.*` and `com.tplink.smb.omada.*`);
      # re-check against the jars if a bump moves classes.
      #
      # Cutting at the logger removes the lines from journald and
      # VictoriaLogs at once; a vector transform would only reach the latter.
      #
      # Constraints on how the file is supplied:
      #   * Not an env var: `LOG4J_CONFIGURATION_FILE` and Spring's
      #     `logging.level.*` are both ignored by this image (Spring Boot
      #     re-initialises logging from the classpath copy). Overwriting the
      #     classpath file is what takes effect.
      #   * Not a store path: the entrypoint `chown -R`s the properties dir
      #     under `set -e`, so a read-only mount stops the container starting.
      #   * Re-extracted from the image each start so bumps carry upstream's
      #     log4j2 changes. If a bump moves that file, ExecStartPre fails and
      #     the container stays down (caught by SystemdUnitFailed). Don't make
      #     this fail-soft: podman would create the missing bind source as an
      #     empty directory over the live config.
      systemd.services.podman-omada = {
        preStart =
          lib.replaceStrings
            [
              "@image@"
            ]
            [
              config.virtualisation.oci-containers.containers.omada.image
            ]
            (builtins.readFile ./_omada/materialize-config.sh);
      };

      # Device-facing ports. 8043 and 8044 are source-scoped in the
      # networking.firewall block rather than in the flat allowlist. 8088 and
      # the portal (8843) stay closed; Caddy reaches the UI over loopback. The
      # phone app's controller discovery ports (19810/27001 UDP) are also
      # closed because nothing uses the app; open them if it is ever wanted.
      networking.firewall = {
        # 29810 is how a factory-default device finds the controller;
        # it arrives as a broadcast, which the allowlist accept matches
        # before nixos-fw-log-refuse drops non-unicast traffic.
        allowedUDPPorts = [ 29810 ];
        allowedTCPPorts = deviceTcpPorts;
      }
      // sourceRules.render [
        # 8043 (management HTTPS) and 8044 (firmware upgrade HTTPS). Adopted
        # devices live on the infra VLAN (switch management VLAN 15,
        # 192.168.15.0/24) and the trusted LAN (APs manage untagged,
        # 192.168.10.0/24); allow both ports from both networks (#673). Don't
        # narrow to per-device /32s: the next device adopted onto the LAN
        # would silently fail upgrades again.
        #
        # Controller 6.4 serves firmware images on the upgrade listener 8044
        # and answers 404 on 8043 for `/upgrade/files/...`; the download link
        # it hands devices is built from mongo
        # `systemsetting.web_port_setting.upgrade_https`, which the env
        # override does not rewrite — set it to 8044 by hand before upgrading
        # (see `_omada/README.md`). With the firmware port closed, every
        # download stalls silently (logRefusedConnections is off) and times
        # out after ten minutes with DEVICE_FILE_DOWNLOAD_FAIL, while
        # adoption and config on 29811-29817 keep working (#584).
        #
        # Security cost, knowingly accepted: 8043 is also the admin UI, so LAN
        # clients reach Omada's login page without the authentik forward-auth
        # layer (Omada's own admin login still applies), and what else 8044
        # exposes is unverified (`/` answers 302), so keep both source-scoped
        # rather than opening them to all sources.
        #
        # Source CIDRs rather than an interface, because the LAN NIC name
        # differs per host. IPv4-only. vlan30 stays out regardless (see the
        # header).
        {
          protocol = "tcp";
          source = "192.168.15.0/24";
          destinationPorts = [ manageHttpsPort ];
        }
        {
          protocol = "tcp";
          source = "192.168.15.0/24";
          destinationPorts = [ upgradeHttpsPort ];
        }
        {
          protocol = "tcp";
          source = "192.168.10.0/24";
          destinationPorts = [ manageHttpsPort ];
        }
        {
          protocol = "tcp";
          source = "192.168.10.0/24";
          destinationPorts = [ upgradeHttpsPort ];
        }
      ];

      myAuthentik.forwardAuthApps.omada = {
        displayName = "Omada";
        # The management port is HTTPS-only with a self-signed cert the
        # controller generates on first boot, hence `tls` +
        # `tls_insecure_skip_verify`. `versions 1.1` because the UI uses
        # websockets, which HTTP/2 upstream (Caddy's ALPN default) breaks.
        upstream = {
          port = manageHttpsPort;
          transport = {
            tls = true;
            insecureSkipVerify = true;
            versions = [ "1.1" ];
          };
        };
        homepage = {
          group = "Infrastructure";
          icon = "omada";
          description = "TP-Link network controller";
        };
      };

    };
}
