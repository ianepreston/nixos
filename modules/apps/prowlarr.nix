# Prowlarr - indexer aggregator for the *arr stack
# Native services.prowlarr from nixpkgs, with the upstream DynamicUser
# overridden to a static "prowlarr" system user (UID 891). DynamicUser
# allocates a fresh UID after `bootstrap:reinstall` against a preserved
# /persist, which leaves the persisted state dir owned by the old UID
# and unwritable — pinning the UID statically makes that recovery path
# deterministic. State lives at /var/lib/prowlarr (the StateDirectory
# resolves to the real path, not the DynamicUser /var/lib/private/
# symlink).
# auth/caddy/homepage wiring is generated from
# `myAuthentik.forwardAuthApps.prowlarr` by modules/apps/authentik.nix.
_: {
  flake.modules.nixos.prowlarr =
    { config, lib, ... }:
    let
      arrLib = import ./_arr-lib.nix;
      # The port prowlarr actually listens on, so the route, widget and
      # published endpoint follow any override of the listener. It listens
      # on every interface (`bindAddress = "*"` below), so containers on
      # the podman bridge can reach it too.
      listener = arrLib.mkLocalListener {
        inherit (config.services.prowlarr.settings.server) port;
        unit = "prowlarr.service";
        containerHost = config.myContainerNetwork.default.hostAlias;
      };
      uid = 891;
    in
    {
      myObservability.monitoredSystemdUnits = [ "prowlarr" ];

      myRecovery.apps.prowlarr = {
        kind = "sqlite";
        order = 210;
        units = [ "prowlarr.service" ];
        stateRefs = [
          {
            kind = "native";
            name = "prowlarr";
          }
        ];
        sqliteOwner = "prowlarr";
      };

      myAuthentik.forwardAuthApps.prowlarr = {
        upstream = { inherit (listener) port; };
        displayName = "Prowlarr";
        # Skip forward_auth for the REST API, healthcheck, and per-indexer
        # Torznab paths so non-browser clients can authenticate with the
        # native API key. The Torznab wildcards matter for sabnzbd: prowlarr
        # generates release download links from the request Host header, and
        # sabnzbd (native host service) fetches those NZBs through caddy —
        # /{indexerId}/download must reach prowlarr, whose own 401 gates it.
        bypassAuthPaths = [
          "/api/*"
          "/ping"
          "/*/api"
          "/*/download"
        ];
        homepage = {
          group = "Acquisition";
          icon = "prowlarr";
          description = "Indexer manager";
          widget = {
            type = "prowlarr";
            url = listener.widgetUrl;
            key = "{{HOMEPAGE_VAR_PROWLARR_API_KEY}}";
          };
        };
      };

      myServiceEndpoints.prowlarr = lib.mkIf config.services.prowlarr.enable listener.endpoint;

      myRuntimeCredentials.readers.PROWLARR_API_KEY = {
        sourceUnit = "prowlarr.service";
        readScript = ''
          ${arrLib.mkArrApiKeyScript "/var/lib/prowlarr/config.xml"}
        '';
      };

      services.prowlarr = {
        enable = true;
        settings = arrLib.externalAuthSettings // {
          server = {
            # mkDefault so a host can still set the port with a plain
            # assignment.
            port = lib.mkDefault 9696;
            bindAddress = "*";
          };
        };
      };

      users.users.prowlarr = {
        inherit uid;
        group = "prowlarr";
        isSystemUser = true;
      };
      users.groups.prowlarr.gid = uid;

      # Override DynamicUser → static "prowlarr". Re-add the hardening
      # DynamicUser used to imply, since dropping the flag also drops
      # those implicit defaults.
      systemd.services.prowlarr.serviceConfig = {
        DynamicUser = lib.mkForce false;
        User = "prowlarr";
        Group = "prowlarr";
        NoNewPrivileges = true;
        RemoveIPC = true;
        PrivateTmp = true;
        ProtectHome = "read-only";
        ProtectSystem = "strict";
        RestrictSUIDSGID = true;
      };

      myAppState.prowlarr = {
        stateDir = "/var/lib/prowlarr";
        user = "prowlarr";
        group = "prowlarr";
      };

      mySqliteQuiesce.apps.prowlarr.databases = [
        "/var/lib/prowlarr/prowlarr.db"
        "/var/lib/prowlarr/logs.db"
      ];
    };
}
