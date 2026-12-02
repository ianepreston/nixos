# Wealthfolio - personal investment and net-worth tracker (#835).
#
# Uses the native `services.wealthfolio` module (in nixpkgs since 26.11). The
# service uses DynamicUser; its StateDirectory's real storage is therefore
# /var/lib/private/wealthfolio, not the public symlink under /var/lib.
#
# Wealthfolio's own password login stays off because Caddy's Authentik
# forward-auth is the sole login boundary and the listener is loopback-only.
# `secret_key` still protects encrypted broker credentials/API keys at rest and
# signs the app's JWTs, so losing it makes those encrypted values unrecoverable.
_: {
  flake.modules.nixos.wealthfolio =
    {
      config,
      hostSpec,
      ...
    }:
    let
      port = 8093;
      stateDir = "/var/lib/private/wealthfolio";
      wealthfolioHost = "wealthfolio.${hostSpec.serverDomain}";
    in
    {
      myObservability.monitoredSystemdUnits = [ "wealthfolio" ];

      myAuthentik.forwardAuthApps.wealthfolio = {
        inherit port;
        displayName = "Wealthfolio";
        authentikGroup = "Home";
        homepage = {
          group = "Home";
          icon = "wealthfolio";
          description = "Investment tracker";
        };
      };

      sops.secrets."wealthfolio/secret_key" = {
        inherit (hostSpec) sopsFile;
        restartUnits = [ "wealthfolio.service" ];
      };

      services.wealthfolio = {
        enable = true;
        inherit port;
        secretKeyFile = config.sops.secrets."wealthfolio/secret_key".path;
        authRequired = false;
        corsAllowOrigins = "https://${wealthfolioHost}";
      };

      # DynamicUser + StateDirectory stores data at the private path.
      # dynamicUser makes the preservation entry match systemd's on-disk
      # owner (nobody:nogroup 0755) rather than resetting it to root 0700
      # under the running service on every tmpfiles re-setup (#949).
      myAppState.wealthfolio = {
        inherit stateDir;
        dynamicUser = true;
      };

      # 3.9 keeps one database per profile under a UUID it generates on first
      # start; WF_DB_PATH only names a legacy file to adopt, which never existed
      # here. Glob it so the quiesce follows whichever profile the host has.
      mySqliteQuiesce.apps.wealthfolio.databases = [ "${stateDir}/profiles/*/app.db" ];

      myRecovery.apps.wealthfolio = {
        kind = "sqlite";
        order = 285;
        units = [ "wealthfolio.service" ];
        paths = [ stateDir ];
        # DynamicUser's id-mapped StateDirectory persists files as nobody.
        sqliteOwner = "nobody";
        health.url = "http://127.0.0.1:${toString port}/api/v1/healthz";
      };
    };
}
