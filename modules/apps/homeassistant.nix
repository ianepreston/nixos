# Home Assistant - smart-home automation hub
#
# Native services.home-assistant:
#   * OIDC     — the auth_oidc custom component from nixpkgs, configured in
#                configuration.yaml below.
#   * proxy    — NOT yaml: HA reads the http: block from .storage/http
#                (Settings > System > Network) and ignores it in
#                configuration.yaml. A fresh instance must set
#                use_x_forwarded_for + trusted proxies 127.0.0.1/::1 (Caddy,
#                host netns) in that UI.
#   * DHCP     — the nixpkgs module grants CAP_NET_RAW, so the dhcp
#                integration works.
#   * recorder — postgres over the unix socket (peer auth).
#
# The HA package and its custom components are pinned to nixpkgs-unstable
# (per-package overlay, see docs/agents/app-packaging.md) because stable
# freezes a year-old HA; the rest of the system stays on stable.
#
# Operator first-boot steps (UI/.storage-owned, not yaml):
#   * MQTT: add the MQTT integration with broker 127.0.0.1:1883, username
#     `homeassistant`, password from `task secrets:view:<host>`
#     (homeassistant.mqtt_password).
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
      pg = config.myPostgresApp.homeassistant;
      port = 8123;
      iotEnabled = hostSpec.iotTrunkInterface != null;

      # HA and its custom components must share one python interpreter
      # (nixpkgs#341366), so both come from unstable.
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
      homeAssistant =
        (pkgsUnstable.home-assistant.override {
          packageOverrides = lib.composeExtensions (import ../../lib/orjsonMeteorjson.nix) (
            _final: prev: {
              # nixpkgs pins pytest-asyncio 0.26 for HA's own test set, and it
              # fails collection under pytest 9.2 (`_arg2fixturedefs`). The
              # libraries are only dependencies here, so skip their suites.
              aioflo = prev.aioflo.overridePythonAttrs { doCheck = false; };
              pyopenuv = prev.pyopenuv.overridePythonAttrs { doCheck = false; };
              forecast-solar = prev.forecast-solar.overridePythonAttrs { doCheck = false; };
              aiopurpleair = prev.aiopurpleair.overridePythonAttrs { doCheck = false; };
              airgradient = prev.airgradient.overridePythonAttrs (old: {
                patches = (old.patches or [ ]) ++ [
                  ./_homeassistant/airgradient-null-temperature-unit.patch
                ];
              });
            }
          );
        }).overrideAttrs
          (old: {
            # Keep the debounce test's event-loop clock fixed while it simulates time.
            patches = (old.patches or [ ]) ++ [ ./_homeassistant/debounce-test-clock.patch ];
          });

      secretsFile = config.sops.templates."homeassistant-secrets.yaml".path;

      # Custom components for devices with no core integration, packaged with
      # buildHomeAssistantComponent (no HACS). Built against the base unstable
      # HA python set; the module's extraComponents/extraPackages override
      # doesn't change that interpreter (nixpkgs#341366).
      hapy = pkgsUnstable.home-assistant.python3Packages;

      # Python libs the components require but nixpkgs doesn't package.
      # Versions must equal the component manifest's `==` requirement (the
      # manifest check fails the build otherwise), so they are NOT
      # renovate-tracked on their own: when Renovate bumps a component,
      # renovate-hashes.yml runs reconcile-ha-component-requirements.sh to
      # update the pin and hash. An added, missing or non-exact requirement
      # fails CI for review.
      #
      # blueair-api: required by ha_blueair below.
      blueair-api = hapy.buildPythonPackage {
        pname = "blueair-api";
        version = "2.2.2";
        pyproject = true;
        src = pkgsUnstable.fetchPypi {
          pname = "blueair_api";
          version = "2.2.2";
          hash = "sha256-uLfVEYe8yQ382A9m0fAko9XSOAWQjHtUvR1XhEwG4kg=";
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
        # is regenerated in CI (scripts/regen-fetch-hashes.sh).
        # renovate: datasource=github-releases depName=greghesp/ha-bambulab
        version = "3.0.2";
        src = pkgsUnstable.fetchFromGitHub {
          owner = "greghesp";
          repo = "ha-bambulab";
          tag = "v3.0.2";
          hash = "sha256-qky0K8uZ8Jx/znxKSwoLwqiHpEZ6wUqs1bj9AV9R66c=";
        };
        dependencies = [ hapy.beautifulsoup4 ];
      };

      # Hoymiles DTU-Pro-S solar gateway (HACS wil-lem/ha-hoymiles-modbus-tcp).
      # Polls the DTU over Modbus TCP 502, which the wired DTU serves; don't
      # switch to a component using the protobuf API on TCP 10081, which is
      # closed on this unit (#1147). Its requirements (Pymodbus, PyYAML) are
      # unpinned and come from the HA python set.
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
        # Pinned by commit rev, not tag: upstream re-cuts release tags in
        # place, which silently invalidates a tag-pinned hash (#454). The
        # marker's span covers `version` and `rev`, so renovate rewrites both
        # in one edit. The hash is regenerated in CI
        # (scripts/regen-fetch-hashes.sh).
        # renovate: datasource=github-tags depName=dahlb/ha_blueair
        version = "1.66.13";
        src = pkgsUnstable.fetchFromGitHub {
          owner = "dahlb";
          repo = "ha_blueair";
          rev = "de9a9f5b72e049070fe50ee5d3b4df98fecff689";
          hash = "sha256-VsdkUmZNhexjC+W61LqtN+l+gndk7zWxvnWqnTBCHOs=";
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
        stateRefs = [
          {
            kind = "native";
            name = "homeassistant";
          }
        ];
        inherit (pg.connection) database;
        health.url = "http://127.0.0.1:8123/manifest.json";
      };

      # MQTT broker user. ACL grants HA full access — HA bridges every
      # publisher's topic via its own auto-discovery prefix and re-emits
      # state on the entity-level topics, so a narrower ACL would just mean
      # maintaining a per-publisher list here.
      myMosquitto.users.homeassistant.acl = [ "readwrite #" ];

      myAuthentik.oidcApps.homeassistant = {
        authentikGroup = "Home";
        grantTypes = [
          "authorization_code"
          "refresh_token"
        ];
        redirectUris = [
          {
            matchingMode = "strict";
            url = "https://homeassistant.@serverDomain@/auth/oidc/callback";
          }
        ];
        # auth_oidc reads the creds from HA's secrets.yaml (rendered below),
        # not an env file. The sops pair + blueprint are still provisioned.
        clientCredsInAppEnv = false;
        homepage = {
          group = "Home";
          icon = "home-assistant";
          description = "Smart home";
        };
        displayName = "Home Assistant";
      };

      # auth_oidc resolves client_id/secret via `!secret` from
      # <configDir>/secrets.yaml, rendered here from the oidcApps sops pair and
      # symlinked in by preStart below. Not a direct sops `path` under
      # /var/lib/hass: that dir may not exist yet at sops activation.
      sops.templates."homeassistant-secrets.yaml" = {
        owner = "hass";
        content = ''
          oidc_client_id: ${config.sops.placeholder."homeassistant/oidc_client_id"}
          oidc_client_secret: ${config.sops.placeholder."homeassistant/oidc_client_secret"}
        '';
        restartUnits = [ "home-assistant.service" ];
      };

      # The unstable module alongside the unstable package: the stable
      # module always renders an http: block (http.server_host/server_port
      # defaults) that current HA warns about and 2027.2 rejects.
      disabledModules = [ "services/home-automation/home-assistant.nix" ];
      imports = [
        "${inputs.nixpkgs-unstable}/nixos/modules/services/home-automation/home-assistant.nix"
      ];

      services.home-assistant = {
        enable = true;
        package = homeAssistant;
        configDir = "/var/lib/hass";

        # The module only ships python deps for the components listed here.
        # Any integration added in the UI must be listed, otherwise its config
        # flow fails "Invalid handler specified".
        extraComponents = [
          "default_config"

          # Weather + external data sources. Each is a UI config flow; some
          # need a free API token (noted inline).
          "met" # met.no — kept for side-by-side comparison with ECCC
          # Environment Canada: weather, AQHI air quality and warnings.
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
          # Nest thermostat. One-time UI setup:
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

          # Zigbee / Z-Wave radios. Declaring a serial-using component makes
          # the nixpkgs module grant device access (`dialout` + ttyUSB/ttyACM/
          # ttyAMA DeviceAllow), so a USB coordinator needs no extra rules.
          "zha" # Zigbee — plug in a coordinator, pick its serial port in the UI
          # Z-Wave: the zwave_js integration talks to a zwave-js-server over a
          # websocket, NOT the stick directly. To use one, enable NixOS
          # `services.zwave-js` (serialPort = the stick, plus a
          # sops-provided `secretsConfigFile` holding the S0/S2 network keys),
          # then add the Z-Wave JS integration in the UI pointing at
          # ws://127.0.0.1:3000. Matter over Wi-Fi is already covered by the
          # `matter` component + matterjs-server app; Matter over Thread
          # would additionally need a Thread border router (`thread`/`otbr`).
          "zwave_js"

          # Automation helpers
          "workday" # binary_sensor for work/holiday days
          "season" # current season sensor

          # Platform fits
          "prometheus" # export HA metrics to the existing Prometheus/Grafana
          "matter" # pairs with the matterjs-server app in this repo
        ];

        # Postgres recorder backend needs the psycopg2 driver injected.
        extraPackages = ps: [ ps.psycopg2 ];

        customComponents = [
          pkgsUnstable.home-assistant-custom-components.auth_oidc
          bambu_lab
          hoymiles_modbus_tcp
          ha_blueair
        ];

        # configuration.yaml is an immutable store symlink (`configWritable`
        # false). UI-configured integrations live in .storage/, unaffected.
        config = {
          default_config = { };

          # Core config is YAML-owned: the nixpkgs module already renders
          # `homeassistant.time_zone` from `time.timeZone` (profiles/base.nix),
          # and any core key in YAML makes HA lock the UI location fields.
          # So elevation (metres) must be declared here; the UI can't set it.
          # Latitude/longitude are deliberately not set here (public repo).
          homeassistant.elevation = 1045;

          # The UI's automation/script/scene editors write to these files,
          # so the `!include`s are required. The targets are UI-owned runtime
          # state (seeded by preStart below, not store-managed), so UI edits
          # persist. The module's renderer leaves `!include`/`!secret`
          # unquoted.
          automation = "!include automations.yaml";
          script = "!include scripts.yaml";
          scene = "!include scenes.yaml";

          recorder.db_url = "postgresql://@/${pg.connection.database}";

          # `!secret` values resolve from secrets.yaml. The issuer comes from
          # myAuthentik.oidcApps.homeassistant (per_provider issuer_mode, app
          # slug `homeassistant`).
          auth_oidc = {
            client_id = "!secret oidc_client_id";
            client_secret = "!secret oidc_client_secret";
            discovery_url = config.myAuthentik.oidcApps.homeassistant.discoveryUrl;
            display_name = "authentik";
          };
        };
      };

      # Recorder role: peer auth on the unix socket, role == system user
      # `hass` == db name, so there's no password to plumb. The recorder's
      # `postgresql://@/` URL uses libpq's default socket directory, which is
      # the contract's `connection.socketDirectory`.
      myPostgresApp.homeassistant = {
        auth = "peer";
        dbName = "hass";
        consumerService = [ "home-assistant.service" ];
      };

      systemd = {
        # HA needs postgres (recorder) and the sops secret rendered before it
        # parses configuration.yaml; starting before the secret renders
        # fails config parse and drops HA into recovery mode.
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
          # into recovery mode. Don't move this to tmpfiles: on a first boot
          # `systemd-tmpfiles-setup` runs before the StateDirectory exists, so
          # an `L+` link into it silently fails and nothing retries. The
          # include seeds only write when absent, so UI edits survive; the
          # secrets.yaml link is refreshed every start.
          preStart = lib.mkAfter ''
            ln -sf ${secretsFile} /var/lib/hass/secrets.yaml
            [ -e /var/lib/hass/automations.yaml ] || echo '[]' > /var/lib/hass/automations.yaml
            [ -e /var/lib/hass/scenes.yaml ] || echo '[]' > /var/lib/hass/scenes.yaml
            [ -e /var/lib/hass/scripts.yaml ] || echo '{}' > /var/lib/hass/scripts.yaml
          '';
        };
      };

      myAppState.homeassistant = {
        stateDir = "/var/lib/hass";
        user = "hass";
        group = "hass";
      };

      # L2 presence on the IoT VLAN for mDNS/SSDP discovery: HA runs in the
      # host netns, so the host takes a DHCP lease on iot-network.nix's `iot`
      # vlan30 sub-iface (no host IP by default).
      #
      # The lease is for *outbound* reachability (HA and matterjs-server
      # initiating to devices; conntrack lets replies to those sessions back
      # but not discovery replies to multicast queries). The NixOS allowlist
      # is global, so iot-network.nix gates `iot` at the head of nixos-fw
      # (#476): a port opened elsewhere is not reachable from a device.
      networking.interfaces.iot.useDHCP = lib.mkIf iotEnabled (lib.mkForce true);

      # That lease turns on dhcpcd; /var/lib/dhcpcd holds only the lease,
      # which is re-acquired on boot, so it is disposable. Gated on the
      # evaluated unit, as the audit sees it, so disabling the lease or
      # dhcpcd.service leaves no stale exemption. See myAppStateAudit in
      # modules/system/app-state.nix.
      myAppStateAudit.exemptions.homeassistant-dhcpcd =
        lib.mkIf (iotEnabled && (config.systemd.services.dhcpcd.enable or false))
          {
            unit = "dhcpcd.service";
            directories = [ "/var/lib/dhcpcd" ];
            disposition = "disposable";
            reason = "The IoT-VLAN DHCP lease is re-acquired on boot; /var/lib/dhcpcd holds no durable server state.";
          };

      myCaddy.apps.homeassistant = {
        host = homeassistantHost;
        upstream.port = port;
      };
    };
}
