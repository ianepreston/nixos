# Audiobookshelf - audiobook + podcast manager
# Native services.audiobookshelf from nixpkgs (Node service; user
# overridden to server-${env}:servers so reads against /mnt/content/
# audiobooks line up with the NFS UID the NAS expects). OIDC against
# authentik is configured in the audiobookshelf UI under Settings →
# Authentication → OpenID Connect (clientCredsInAppEnv = false on
# myAuthentik.oidcApps); this module only stages the authentik side.
_: {
  flake.modules.nixos.audiobookshelf =
    { hostSpec, ... }:
    let
      audiobookshelfHost = "audiobookshelf.${hostSpec.serverDomain}";
      port = 13378;
    in
    {
      myObservability.monitoredSystemdUnits = [ "audiobookshelf" ];

      myRecovery.apps.audiobookshelf = {
        kind = "sqlite";
        order = 20;
        units = [ "audiobookshelf.service" ];
        stateRefs = [
          {
            kind = "native";
            name = "audiobookshelf";
          }
        ];
        health.url = "http://127.0.0.1:13378/healthcheck";
      };

      myAuthentik.oidcApps.audiobookshelf = {
        blueprintsDir = ./audiobookshelf-blueprints;
        clientCredsInAppEnv = false;
        homepage = {
          group = "Consumption";
          icon = "audiobookshelf";
          description = "Audiobooks";
        };
        displayName = "Audiobookshelf";
      };

      services.audiobookshelf = {
        enable = true;
        user = hostSpec.serverUser;
        group = hostSpec.serverGroup;
        inherit port;
      };

      myAppState.audiobookshelf = {
        stateDir = "/var/lib/audiobookshelf";
        user = hostSpec.serverUser;
      };

      mySqliteQuiesce.apps.audiobookshelf.databases = [
        "/var/lib/audiobookshelf/config/absdatabase.sqlite"
      ];

      myCaddy.apps.audiobookshelf = {
        host = audiobookshelfHost;
        upstream.port = port;
      };
    };
}
