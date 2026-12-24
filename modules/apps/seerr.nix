# Seerr - media request + discovery manager (Overseerr/Jellyseerr successor)
# Container; OIDC against authentik gated to the Users group. Seerr
# doesn't read OIDC settings from env vars — they live in its own
# settings.json — so this module registers via myAuthentik.oidcApps
# with clientCredsInAppEnv = false. On first boot, complete owner
# setup, then add an OIDC provider in the Seerr UI under Settings →
# Users → OpenID Connect using the client_id / client_secret from
# `seerr/oidc_client_*` in sops; the blueprint already pins the
# redirect URIs to /login and /profile/settings/linked-accounts.
_: {
  flake.modules.nixos.seerr =
    {
      hostSpec,
      ...
    }:
    let
      seerrHost = "seerr.${hostSpec.serverDomain}";
      port = 5055;
    in
    {
      myObservability.monitoredSystemdUnits = [ "podman-seerr" ];

      myRecovery.apps.seerr = {
        kind = "volume";
        order = 250;
        units = [ "podman-seerr.service" ];
        stateRefs = [
          {
            kind = "container";
            name = "seerr";
          }
        ];
      };

      myAuthentik.oidcApps.seerr = {
        grantTypes = [
          "authorization_code"
          "refresh_token"
        ];
        redirectUris = [
          {
            matchingMode = "strict";
            url = "https://seerr.@serverDomain@/login";
          }
          {
            matchingMode = "strict";
            url = "https://seerr.@serverDomain@/profile/settings/linked-accounts";
          }
        ];
        clientCredsInAppEnv = false;
        homepage = {
          group = "Requests";
          icon = "jellyseerr";
          description = "Media requests";
          widget = {
            type = "jellyseerr";
            url = "http://localhost:${toString port}";
            key = "{{HOMEPAGE_VAR_SEERR_API_KEY}}";
          };
        };
        displayName = "Seerr";
      };

      # Must use jq + explicit path: settings.json has additional
      # `apiKey` fields under per-arr-server configs that a regex match
      # would also pick up. The file is generated on first boot; the
      # myRuntimeCredentials read retry covers seerr not having written
      # it yet.
      myRuntimeCredentials.readers.SEERR_API_KEY = {
        sourceUnit = "podman-seerr.service";
        readScript = ''
          jq -r '.main.apiKey // empty' /var/lib/containers/seerr/settings.json
        '';
      };

      myContainerApp.seerr.port = port;

      virtualisation.oci-containers.containers.seerr = {
        # renovate: datasource=docker depName=ghcr.io/seerr-team/seerr
        image = "ghcr.io/seerr-team/seerr:v3.5.2";
        volumes = [
          "/var/lib/containers/seerr:/app/config"
        ];
        environment = {
          PORT = toString port;
        };
      };

      myCaddy.apps.seerr = {
        host = seerrHost;
        upstream.port = port;
      };
    };
}
