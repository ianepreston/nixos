# Home Assistant - smart-home automation hub
#
# Native services.home-assistant (migrated off the podman container — see
# git history for the container era). The container's manual first-boot
# ritual is now declarative:
#   * OIDC        — the auth_oidc custom component (formerly hand-installed
#                   via HACS) ships from nixpkgs and is configured entirely
#                   in configuration.yaml below.
#   * proxy       — NOT yaml any more. HA 2026.x migrated the http: block
#                   into .storage/http (Settings > System > Network) and
#                   ignores it from configuration.yaml; 2027.2 drops it. A
#                   fresh instance must set use_x_forwarded_for + trusted
#                   proxies 127.0.0.1/::1 (Caddy, host netns) in that UI.
#   * DHCP        — native HA gets CAP_NET_RAW, so the dhcp integration works
#                   instead of needing the default_config surgery (#201).
#   * recorder    — native postgres over the unix socket (peer auth).
#
# Version currency: HA ships ~monthly and the stable channel freezes its
# snapshot for a year (e.g. 2026.5.x on nixos-26.05). Per docs/agents/app-packaging.md
# ("prefer nixpkgs services" + "wire a per-package overlay rather than
# flipping the whole flake to unstable"), the HA package and its custom
# component are pinned to nixpkgs-unstable so integrations stay current;
# the rest of the system stays on stable.
#
# Operator first-boot steps that remain (UI/.storage-owned, not yaml):
#   * MQTT: add the MQTT integration pointing at broker 127.0.0.1:1883
#     (native HA is in the host netns now, not the podman bridge). Read the
#     password with `task secrets:view:hpp-1` (homeassistant.mqtt_password),
#     username `homeassistant`.
#   * Onboarding: create the owner account / location on first launch;
#     thereafter log in via the "authentik" button (auth_oidc).
{ inputs, ... }:
{
  flake.modules.nixos.homeassistant =
    {
      config,
      hostSpec,
      lib,
      pkgs,
      ...
    }:
    let
      homeassistantHost = "homeassistant.${hostSpec.serverDomain}";
      authentikHost = "authentik.${hostSpec.serverDomain}";
      port = 8123;
      iotEnabled = hostSpec.iotTrunkInterface != null;

      # Pin just the HA package + its custom component (which must share the
      # same python interpreter, see nixpkgs#341366) to unstable.
      pkgsUnstable = import inputs.nixpkgs-unstable {
        inherit (pkgs.stdenv.hostPlatform) system;
        inherit (pkgs) config;
      };

      # Local fix for an upstream library bug, layered on HA's own python set
      # (the module's extraComponents override keeps packageOverrides).
      # AirGradient firmware 3.7.0 writes "temperatureUnit" twice in /config,
      # the second time as null. airgradient 0.10.0's legacy parser requires
      # a valid unit, so get_config() raises AirGradientParseError and the
      # config flow cannot add the device. The patch makes the field optional,
      # as the library's v1 parser and public Config already are. Drop it once
      # either the firmware or the library is fixed.
      #
      # orjson is unpatched (ACE when serializing, deserialization cache
      # poisoning); the meteorjson fork replaces it. See
      # lib/orjsonMeteorjson.nix.
      homeAssistant = pkgsUnstable.home-assistant.override {
        packageOverrides = lib.composeExtensions (import ../../lib/orjsonMeteorjson.nix) (
          _final: prev: {
            airgradient = prev.airgradient.overridePythonAttrs (old: {
              patches = (old.patches or [ ]) ++ [
                ./_homeassistant/airgradient-null-temperature-unit.patch
              ];
            });
          }
        );
      };

      secretsFile = config.sops.templates."homeassistant-secrets.yaml".path;

      # Custom components for devices with no core integration, packaged the
      # same way as auth_oidc (buildHomeAssistantComponent) so they stay
      # declarative — no HACS. Built against the base unstable HA python set
      # (pkgsUnstable.home-assistant.python3Packages); the module's
      # extraComponents/extraPackages override doesn't change that interpreter,
      # so composition is sound (nixpkgs#341366).
      hapy = pkgsUnstable.home-assistant.python3Packages;

      # Python libs the components require but nixpkgs doesn't package. Versions
      # are pinned to the component manifests' `requirements` — the
      # manifestRequirementsCheckHook fails the component build otherwise. These
      # are intentionally NOT independently renovate-tracked: they move in
      # lockstep with their component. When Renovate moves a component source,
      # renovate-hashes.yml runs reconcile-ha-component-requirements.sh, which
      # reads its manifest's exact requirement and updates this source pin plus
      # hash. An added, missing, or non-exact requirement fails CI for review.
      #
      # Pinned to whatever ha_blueair's manifest.json requires — the version
      # is an `==` constraint there and manifestCheckPhase enforces it, so
      # this moves in lockstep with the component below, not independently.
      blueair-api = hapy.buildPythonPackage {
        pname = "blueair-api";
        version = "2.1.5";
        pyproject = true;
        src = pkgsUnstable.fetchPypi {
          pname = "blueair_api";
          version = "2.1.5";
          hash = "sha256-/AfWhErK6Epc9zXSi3C58OeNMOX+wsr4nRy35JnFqFA=";
        };
        build-system = [ hapy.setuptools ];
        dependencies = with hapy; [
          aiohttp
          aiomqtt
        ];
        pythonImportsCheck = [ "blueair_api" ];
        doCheck = false;
      };

      # Bambu Lab 3D printer (HACS greghesp/ha-bambulab). Only python dep is
      # beautifulsoup4; its manifest also declares the ffmpeg/mqtt HA components
      # (added to extraComponents below) for the chamber camera + MQTT link.
      bambu_lab = pkgsUnstable.buildHomeAssistantComponent {
        owner = "greghesp";
        domain = "bambu_lab";
        # `version` and `tag` are one number written twice, so renovate
        # rewrites them together: the marker below opens a span that runs
        # through the `tag` line, and every occurrence of the old version in
        # it is replaced. The span deliberately stops short of `hash`, which
        # is regenerated in CI (scripts/regen-fetch-hashes.sh, #625).
        # renovate: datasource=github-releases depName=greghesp/ha-bambulab
        version = "2.4.1";
        src = pkgsUnstable.fetchFromGitHub {
          owner = "greghesp";
          repo = "ha-bambulab";
          tag = "v2.4.1";
          hash = "sha256-yMWlv7sjhi5r7ZRKRF4z71VBDVWridMKDrwlW3U5oC4=";
        };
        dependencies = [ hapy.beautifulsoup4 ];
      };

      # Hoymiles DTU-Pro-S solar gateway (HACS wil-lem/ha-hoymiles-modbus-tcp).
      # Polls the DTU over Modbus TCP, port 502 — what the wired DTU serves.
      # The protobuf API on TCP 10081 (used by the earlier hoymiles_wifi
      # component) is reportedly Wi-Fi-only and is closed on this unit (#1147).
      # Its manifest requirements (Pymodbus, PyYAML) are unpinned and both come
      # from the HA python set, so nothing is packaged locally for it.
      #
      # Upstream publishes no tags or releases, so this is pinned to a commit
      # with a nixpkgs-style unstable version and is not Renovate-tracked —
      # neither github-releases nor github-tags has anything to follow. Bump by
      # hand: new `rev` + `version` date, then `task hashes`.
      hoymiles_modbus_tcp = pkgsUnstable.buildHomeAssistantComponent {
        owner = "wil-lem";
        domain = "hoymiles_modbus_tcp";
        version = "0.1.1-unstable-2026-05-09";
        src = pkgsUnstable.fetchFromGitHub {
          owner = "wil-lem";
          repo = "ha-hoymiles-modbus-tcp";
          rev = "969bc907c91537f063a26b29e555cc188ea9adac";
          hash = "sha256-gUTe2QzD3oCzHsAXPqZJXX2bbIv/ITSVXtVld7EvglE=";
        };
        dependencies = with hapy; [
          pymodbus
          pyyaml
        ];
      };

      # Blueair Blue Pure 211i (HACS dahlb/ha_blueair). Domain is `ha_blueair`.
      ha_blueair = pkgsUnstable.buildHomeAssistantComponent {
        owner = "dahlb";
        domain = "ha_blueair";
        # Pinned by immutable commit rev, not tag: dahlb/ha_blueair re-cuts
        # release tags in place, which silently invalidates a tag-pinned fetch
        # hash (see #454). The marker's span covers `version` and `rev`, so
        # renovate rewrites the human-readable version and the commit it
        # resolves to in one edit — no trailing `# vX.Y.Z` comment to keep in
        # sync. The hash is regenerated in CI
        # (scripts/regen-fetch-hashes.sh, #625).
        # renovate: datasource=github-tags depName=dahlb/ha_blueair
        version = "1.66.10";
        src = pkgsUnstable.fetchFromGitHub {
          owner = "dahlb";
          repo = "ha_blueair";
          rev = "db802df3e9dd71141a381229740665e6592904b2";
          hash = "sha256-eYNOAaoPajqhD8pJxq95qL3bX0Cpqkk2ibw77L1pQrE=";
        };
        dependencies = [ blueair-api ];
      };
    in
    {
      myObservability.monitoredSystemdUnits = [ "home-assistant" ];

      myRecovery.apps.homeassistant = {
        kind = "postgres";
        order = 70;
        units = [ "home-assistant.service" ];
        paths = [ "/var/lib/hass" ];
        database = "hass";
        health.url = "http://127.0.0.1:8123/manifest.json";
      };

      # MQTT broker user. ACL grants HA full access — HA bridges every
      # publisher's topic via its own auto-discovery prefix and re-emits
      # state on the entity-level topics, so a narrower ACL would just mean
      # maintaining a per-publisher list here.
      myMosquitto.users.homeassistant.acl = [ "readwrite #" ];

      myAuthentik.oidcApps.homeassistant = {
        blueprintsDir = ./homeassistant-blueprints;
        # Creds no longer flow through a per-app env file; auth_oidc reads
        # them from HA's own secrets.yaml (rendered from sops below). Opt out
        # of the env-file path — the sops secret pair + blueprint are still
        # provisioned by the aggregator regardless of this flag.
        clientCredsInAppEnv = false;
        homepage = {
          group = "Home";
          icon = "home-assistant";
          description = "Smart home";
        };
        displayName = "Home Assistant";
      };

      # auth_oidc resolves client_id/secret via HA's `!secret` tag, which
      # reads <configDir>/secrets.yaml. Render that file from the sops pair
      # the oidcApps aggregator provisions (homeassistant/oidc_client_*), then
      # symlink it into the config dir (tmpfiles below). The symlink (rather
      # than a direct sops `path = /var/lib/hass/...`) avoids a race where
      # /var/lib/hass doesn't exist yet at sops activation.
      sops.templates."homeassistant-secrets.yaml" = {
        owner = "hass";
        content = ''
          oidc_client_id: ${config.sops.placeholder."homeassistant/oidc_client_id"}
          oidc_client_secret: ${config.sops.placeholder."homeassistant/oidc_client_secret"}
        '';
        restartUnits = [ "home-assistant.service" ];
      };

      # Take the unstable module alongside the unstable package (docs/agents/app-packaging.md:
      # "a per-package unstable pin may also need the unstable module"). The
      # stable module declares http.server_host/server_port with defaults, so
      # it always renders an http: block that current HA warns about and
      # 2027.2 rejects; the unstable module dropped those options.
      disabledModules = [ "services/home-automation/home-assistant.nix" ];
      imports = [
        "${inputs.nixpkgs-unstable}/nixos/modules/services/home-automation/home-assistant.nix"
      ];

      services.home-assistant = {
        enable = true;
        package = homeAssistant;
        configDir = "/var/lib/hass";

        # default_config pulls in the discovery/onboarding stack, but the
        # native module only ships python deps for the components listed here
        # (unlike the container image, which bundles everything). Any
        # integration you want to add in the UI must be listed so its handler
        # loads — otherwise the config flow fails "Invalid handler specified".
        # Extend as integrations are added (zha, matter, …).
        extraComponents = [
          "default_config"

          # Weather + external data sources. All core; each is a UI config
          # flow after deploy, some need a free API token (noted inline).
          "met" # met.no — kept for side-by-side comparison with ECCC
          # Environment Canada (ECCC): local weather + outdoor air quality
          # (AQHI) + ECCC weather warnings. One config flow yields a weather
          # entity, an AQHI sensor, and alert entities — more accurate over
          # Canada than met.no.
          "environment_canada"
          "forecast_solar" # PV production forecast — pairs with hoymiles solar
          "co2signal" # grid carbon intensity (Electricity Maps; free API token)
          "purpleair" # hyperlocal outdoor PM2.5 / wildfire smoke
          "openuv" # UV index + safe-exposure time (free API token)
          "aurora" # NOAA northern-lights probability

          "esphome"
          "mqtt"

          # Devices
          "roomba" # iRobot Roomba/Braava
          "airgradient" # AirGradient air-quality monitor
          "hue" # Philips Hue bridge + bulbs/switches
          "sense" # Sense whole-home power monitor
          "ring" # Ring doorbell / camera (OAuth + 2FA on setup)
          # Nest thermostat. Setup is involved and one-time — do it when ready:
          #   1. Enable the Smart Device Management (SDM) API + register at the
          #      Device Access Console (one-time ~$5 USD fee) in a Google Cloud
          #      project.
          #   2. Create OAuth 2.0 (Web) client credentials in that GCP project;
          #      add https://my.home-assistant.io/redirect/oauth as an authorized
          #      redirect URI.
          #   3. In HA add the Nest integration and paste the client_id/secret
          #      (Application Credentials) + the SDM project_id, then complete the
          #      Google OAuth consent + Pub/Sub authorization it walks you through.
          # The component only needs to be present (this line); the rest is UI.
          "nest"
          "flo" # Flo by Moen leak sensors
          "androidtv" # Fire TV (ADB debugging) + Shield fallback
          "androidtv_remote" # NVIDIA Shield / Google TV remote protocol
          "cast" # Google Cast targets (Shield)
          "jellyfin" # Jellyfin sessions — watch-state automations
          "ffmpeg" # bambu_lab chamber camera (custom component, below)

          # Zigbee / Z-Wave radios (coordinator hardware not yet acquired).
          # Declaring a serial-using component makes the nixpkgs HA module
          # auto-grant device access (adds `dialout` + ttyUSB/ttyACM/ttyAMA
          # DeviceAllow), so a plugged-in USB coordinator works with no extra
          # systemd rules.
          "zha" # Zigbee — plug in a coordinator, pick its serial port in the UI
          # Z-Wave: the zwave_js integration talks to a zwave-js-server over a
          # websocket, NOT the stick directly. When the coordinator arrives,
          # enable NixOS `services.zwave-js` (serialPort = the stick, plus a
          # sops-provided `secretsConfigFile` holding the S0/S2 network keys),
          # then add the Z-Wave JS integration in the UI pointing at
          # ws://127.0.0.1:3000. Matter over Wi-Fi is already covered by the
          # `matter` component + matter-server app below; Matter over Thread
          # would additionally need a Thread border router (`thread`/`otbr`).
          "zwave_js"

          # Automation helpers
          "workday" # binary_sensor for work/holiday days
          "season" # current season sensor

          # Platform fits
          "prometheus" # export HA metrics to the existing Prometheus/Grafana
          "matter" # pairs with the matter-server app in this repo
        ];

        # Postgres recorder backend needs the psycopg2 driver injected.
        extraPackages = ps: [ ps.psycopg2 ];

        # Declarative custom integrations (HACS components packaged in the let
        # block above) — no HACS runtime. auth_oidc is the SSO provider; the
        # rest are devices with no core integration.
        customComponents = [
          pkgsUnstable.home-assistant-custom-components.auth_oidc
          bambu_lab
          hoymiles_modbus_tcp
          ha_blueair
        ];

        # Fully declarative configuration.yaml (immutable symlink from the
        # store; `configWritable` stays at its false default — the repo's
        # declarative posture). UI-configured integrations live in .storage/
        # and are unaffected.
        config = {
          default_config = { };

          # Core config is YAML-owned: the nixpkgs module already renders
          # `homeassistant.time_zone` from `time.timeZone` (profiles/base.nix),
          # and any core key in YAML makes HA lock the UI location fields.
          # So elevation (metres) must be declared here; the UI can't set it.
          # Latitude/longitude are deliberately not set here (public repo).
          homeassistant.elevation = 1045;

          # UI-authored automations/scripts/scenes write to these files in the
          # config dir (the visual editors are file-based, not .storage-based).
          # The `!include` lines are what wire them in — without them the UI
          # editors have nowhere to write. `!include` is unquoted by the
          # module's renderer just like `!secret`. The target files are
          # UI-owned runtime state, seeded empty by the tmpfiles rules below;
          # they are NOT store-managed, so UI edits persist. Device onboarding
          # (config-flow: Hue pairing, discovery, OAuth) is separate again — it
          # lives in .storage/ and needs none of this.
          automation = "!include automations.yaml";
          script = "!include scripts.yaml";
          scene = "!include scenes.yaml";

          recorder.db_url = "postgresql://@/hass";

          # auth_oidc, configured entirely in YAML. `!secret` values are
          # unquoted by the module's renderer and resolved from secrets.yaml.
          # slug/issuer come from homeassistant-blueprints/homeassistant.yaml
          # (per_provider issuer_mode, app slug `homeassistant`).
          auth_oidc = {
            client_id = "!secret oidc_client_id";
            client_secret = "!secret oidc_client_secret";
            discovery_url = "https://${authentikHost}/application/o/homeassistant/.well-known/openid-configuration";
            display_name = "authentik";
          };
        };
      };

      # Recorder role: peer auth on the unix socket, role == system user
      # `hass` == db name, so there's no password to plumb (see the peer-auth
      # pattern in docs/agents/app-packaging.md). Merges into the shared cluster
      # from modules/system/postgresql.nix.
      services.postgresql = {
        ensureDatabases = [ "hass" ];
        ensureUsers = [
          {
            name = "hass";
            ensureDBOwnership = true;
          }
        ];
      };

      systemd = {
        # Ordering: HA needs the postgres cluster up (recorder) and the sops
        # secret rendered + symlinked before it parses configuration.yaml
        # (auth_oidc reads !secret from /var/lib/hass/secrets.yaml). Without
        # the sops edge, a boot where HA starts before the secret renders
        # fails config parse and drops into recovery mode.
        #
        # No capability tweaks needed: the nixpkgs module already grants
        # CAP_NET_RAW / CAP_NET_ADMIN, so default_config's dhcp integration
        # works out of the box — the AF_PACKET restriction the container hit
        # (#201) is native's by default.
        services.home-assistant = {
          after = [
            "postgresql.service"
            "sops-install-secrets.service"
            "systemd-tmpfiles-setup.service"
          ];
          wants = [
            "postgresql.service"
            "sops-install-secrets.service"
          ];
          # Seed the UI-editor include targets and link secrets.yaml into the
          # config dir before HA parses configuration.yaml, else the `!include`
          # lines fail on a fresh dir and `!secret` can't resolve — both drop HA
          # into recovery mode. A preStart (part of this unit's own start) is
          # race-free on `switch` AND on a first boot — a tmpfiles rule isn't,
          # because `systemd-tmpfiles-setup` runs early (before hass's
          # StateDirectory `/var/lib/hass` exists on a fresh host, so an `L+`
          # link into it silently fails) and `systemd-tmpfiles-resetup` has no
          # ordering edge back to this unit to retry. That first-boot race left
          # amos1's secrets.yaml symlink uncreated → recovery mode. The include
          # seeds only write when absent, so UI/agent edits survive rebuilds;
          # the secrets.yaml link is refreshed every start (`ln -sf`) so the
          # target stays correct across sops re-renders.
          preStart = lib.mkAfter ''
            ln -sf ${secretsFile} /var/lib/hass/secrets.yaml
            [ -e /var/lib/hass/automations.yaml ] || echo '[]' > /var/lib/hass/automations.yaml
            [ -e /var/lib/hass/scenes.yaml ] || echo '[]' > /var/lib/hass/scenes.yaml
            [ -e /var/lib/hass/scripts.yaml ] || echo '{}' > /var/lib/hass/scripts.yaml
          '';
        };
      };

      # Native on-disk state → preservation + restic, and satisfies the
      # server-apps impermanence guard. Replaces the container volume that
      # was preserved under the wholesale /var/lib/containers rule.
      myAppState.homeassistant = {
        stateDir = "/var/lib/hass";
        user = "hass";
        group = "hass";
      };

      # L2 presence on the IoT VLAN for mDNS/SSDP discovery. iot-network.nix
      # already builds the host `iot` vlan30 sub-iface (no host IP by default,
      # for bambuddy's static macvlan). Native HA is in the host netns, so
      # give the host itself a DHCP lease on vlan30.
      #
      # What the lease buys is L2 reachability *outbound* — HA and
      # matter-server initiating to devices, with conntrack letting the
      # answers home. It is emphatically not a decision to answer on vlan30:
      # the NixOS allowlist is global, so holding a lease here silently put
      # the whole server allowlist (SSH and administrative service ports) on the IoT
      # segment until #476. iot-network.nix now gates the interface at the
      # head of nixos-fw; keep that gate in mind before assuming a port
      # opened elsewhere is reachable from a device.
      networking.interfaces.iot.useDHCP = lib.mkIf iotEnabled (lib.mkForce true);

      # That lease is what turns on dhcpcd (nixpkgs enables it only when
      # some interface uses DHCP), so its state is owned here. dhcpcd keeps
      # its DUID and leases in /var/lib/dhcpcd, which is not preserved; see
      # myAppStateAudit in modules/system/app-state.nix. Gated on the
      # evaluated unit, as the audit sees it, not on the options that
      # usually produce it: overriding the lease off or disabling
      # dhcpcd.service must not leave a stale exemption.
      myAppStateAudit.exemptions.homeassistant-dhcpcd =
        lib.mkIf (iotEnabled && (config.systemd.services.dhcpcd.enable or false))
          {
            unit = "dhcpcd.service";
            directories = [ "/var/lib/dhcpcd" ];
            disposition = "pending";
            reason = "Unreviewed since the #1024 StateDirectory audit found it; preserve it with `myAppState` or re-declare it `disposable` with the reason.";
          };

      myCaddy.apps.homeassistant = {
        host = homeassistantHost;
        routeConfig = ''
          reverse_proxy localhost:${toString port}
        '';
      };
    };
}
