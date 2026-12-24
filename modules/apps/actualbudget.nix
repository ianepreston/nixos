# Actual Budget - personal finance + budgeting
# Container; OIDC against authentik gated to the Home group. Actual
# reads OIDC config straight from env vars (ACTUAL_OPENID_*) so the
# whole flow is wired here — first OIDC user to log in becomes the
# server owner.
_: {
  flake.modules.nixos.actualbudget =
    {
      config,
      hostSpec,
      ...
    }:
    let
      actualHost = "actualbudget.${hostSpec.serverDomain}";
      port = 5006;
    in
    {
      myObservability.monitoredSystemdUnits = [ "podman-actualbudget" ];

      myRecovery.apps.actualbudget = {
        kind = "volume";
        order = 10;
        units = [ "podman-actualbudget.service" ];
        stateRefs = [
          {
            kind = "container";
            name = "actualbudget";
          }
        ];
      };

      myAuthentik.oidcApps.actualbudget = {
        authentikGroup = "Home";
        grantTypes = [
          "authorization_code"
          "refresh_token"
        ];
        redirectUris = [
          {
            matchingMode = "strict";
            url = "https://actualbudget.@serverDomain@/openid/callback";
          }
        ];
        appRestartUnit = [ "podman-actualbudget.service" ];
        clientIdVar = "ACTUAL_OPENID_CLIENT_ID";
        clientSecretVar = "ACTUAL_OPENID_CLIENT_SECRET";
        homepage = {
          group = "Home";
          icon = "actual-budget";
          description = "Personal finance";
        };
        displayName = "Actual Budget";
      };

      myContainerApp.actualbudget.port = port;

      virtualisation.oci-containers.containers.actualbudget = {
        # renovate: datasource=docker depName=actualbudget/actual-server
        image = "docker.io/actualbudget/actual-server:26.12.0";
        volumes = [
          "/var/lib/containers/actualbudget:/data"
        ];
        environment = {
          ACTUAL_LOGIN_METHOD = "openid";
          ACTUAL_ALLOWED_LOGIN_METHODS = "password,openid";
          ACTUAL_USER_CREATION_MODE = "login";
          ACTUAL_OPENID_AUTH_METHOD = "openid";
          ACTUAL_OPENID_DISCOVERY_URL = config.myAuthentik.oidcApps.actualbudget.discoveryUrl;
          ACTUAL_OPENID_SERVER_HOSTNAME = "https://${actualHost}";
          ACTUAL_TRUSTED_PROXIES = "${config.myContainerNetwork.default.subnet},127.0.0.1/32";
        };
        environmentFiles = [ config.sops.templates."actualbudget.env".path ];
      };

      myCaddy.apps.actualbudget = {
        host = actualHost;
        upstream.port = port;
      };
    };
}
