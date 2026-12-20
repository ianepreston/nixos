# Radarr - movie management
# Native services.radarr from nixpkgs (system user `radarr` overridden
# to the shared server-${env}:servers user so writes back to the
# NFS-mounted Movies share land with the UID/GID the NAS expects).
# auth/caddy/homepage wiring is generated from
# `myAuthentik.forwardAuthApps.radarr` by modules/apps/authentik.nix.
_:
let
  arrLib = import ./_arr-lib.nix;
in
{
  flake.modules.nixos.radarr =
    {
      config,
      hostSpec,
      lib,
      ...
    }:
    let
      # The port radarr actually listens on, so the route, widget and
      # published endpoint follow any override of the listener. Radarr
      # binds every interface by default, so containers on the podman
      # bridge can reach it too.
      listener = arrLib.mkLocalListener {
        inherit (config.services.radarr.settings.server) port;
        unit = "radarr.service";
        containerHost = config.myContainerNetwork.default.hostAlias;
      };
    in
    {
      myObservability.monitoredSystemdUnits = [ "radarr" ];

      myRecovery.apps.radarr = {
        kind = "sqlite";
        order = 220;
        units = [ "radarr.service" ];
        stateRefs = [
          {
            kind = "native";
            name = "radarr";
          }
        ];
      };

      myAuthentik.forwardAuthApps.radarr = {
        upstream = { inherit (listener) port; };
        displayName = "Radarr";
        # Skip forward_auth for the REST API, healthcheck, and iCal feeds
        # so non-browser clients (iOS app, calendar subscribers) can
        # authenticate with the native API key instead of the authentik
        # session cookie they don't have.
        bypassAuthPaths = [
          "/api/*"
          "/ping"
          "/feed/*"
        ];
        homepage = {
          group = "Acquisition";
          icon = "radarr";
          description = "Movie manager";
          widget = {
            type = "radarr";
            url = listener.widgetUrl;
            key = "{{HOMEPAGE_VAR_RADARR_API_KEY}}";
          };
        };
      };

      myServiceEndpoints.radarr = lib.mkIf config.services.radarr.enable listener.endpoint;

      myRuntimeCredentials.readers.RADARR_API_KEY = {
        sourceUnit = "radarr.service";
        readScript = ''
          ${arrLib.mkArrApiKeyScript "/var/lib/radarr/.config/Radarr/config.xml"}
        '';
      };

      services.radarr = {
        enable = true;
        user = hostSpec.serverUser;
        group = hostSpec.serverGroup;
        settings = arrLib.externalAuthSettings // {
          # nixpkgs' default, pinned here as the one declaration; mkDefault
          # so a host can still set the port with a plain assignment.
          server.port = lib.mkDefault 7878;
        };
      };

      myAppState.radarr = {
        stateDir = "/var/lib/radarr";
        user = hostSpec.serverUser;
      };

      mySqliteQuiesce.apps.radarr.databases = [
        "/var/lib/radarr/.config/Radarr/radarr.db"
        "/var/lib/radarr/.config/Radarr/logs.db"
      ];
    };
}
