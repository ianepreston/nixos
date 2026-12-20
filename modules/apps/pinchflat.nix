# Pinchflat - yt-dlp channel/playlist subscription manager
# Native services.pinchflat from nixpkgs, running the Pinchflat-NGX fork
# (Phoenix/Elixir app backed by SQLite). User/group overridden to the
# shared server-${env}:servers user so writes against /mnt/content/youtube land with the UID/GID
# the NAS expects — pinchflat drops Jellyfin-friendly NFOs alongside
# the media, and Jellyfin reads them via the same NFS share.
# auth/caddy/homepage wiring is generated from
# `myAuthentik.forwardAuthApps.pinchflat` by modules/apps/authentik.nix
# (pinchflat ships no native OIDC — only BASIC_AUTH_* env vars — so we
# gate it via forward-auth and skip the built-in basic auth entirely).
#
# SECRET_KEY_BASE is sourced from sops via secretsFile. The nixpkgs
# module enforces an assertion that either `selfhosted = true` (weak
# secret) or `secretsFile` is set; we go with sops. The key must be
# a 64-byte hex string (`openssl rand -hex 64`).
_: {
  flake.modules.nixos.pinchflat =
    {
      config,
      hostSpec,
      pkgs,
      ...
    }:
    let
      port = 8945;
    in
    {
      myObservability.monitoredSystemdUnits = [ "pinchflat" ];

      myRecovery.apps.pinchflat = {
        kind = "sqlite";
        order = 190;
        units = [ "pinchflat.service" ];
        stateRefs = [
          {
            kind = "native";
            name = "pinchflat";
          }
        ];
      };

      sops.secrets."pinchflat/secret_key_base" = {
        inherit (hostSpec) sopsFile;
        restartUnits = [ "pinchflat.service" ];
      };

      sops.templates."pinchflat.env" = {
        content = ''
          SECRET_KEY_BASE=${config.sops.placeholder."pinchflat/secret_key_base"}
        '';
        restartUnits = [ "pinchflat.service" ];
      };

      myAuthentik.forwardAuthApps.pinchflat = {
        upstream = { inherit port; };
        displayName = "Pinchflat";
        homepage = {
          group = "Acquisition";
          icon = "pinchflat";
          description = "YouTube subscription downloader";
        };
      };

      services.pinchflat = {
        enable = true;
        # nixpkgs marks upstream pinchflat insecure for CVEs in its
        # dependencies and points at this maintained fork, which packages
        # identically. Its migrations move the DB forward, so going back to
        # upstream means restoring a backup, not just swapping the package.
        package = pkgs.pinchflat-ngx;
        inherit port;
        # The module only creates its own user when cfg.user ==
        # "pinchflat", so overriding to server-${env} skips that block.
        user = hostSpec.serverUser;
        group = hostSpec.serverGroup;
        mediaDir = "/mnt/content/youtube";
        secretsFile = config.sops.templates."pinchflat.env".path;
      };

      myAppState.pinchflat = {
        stateDir = "/var/lib/pinchflat";
        user = hostSpec.serverUser;
      };

      mySqliteQuiesce.apps.pinchflat.databases = [
        "/var/lib/pinchflat/db/pinchflat.db"
      ];
    };
}
