# Shelfmark - book + audiobook search / request hub (calibrain/shelfmark)
# Container; upstream ships no nixpkgs module. Auth is OIDC against
# authentik, configured entirely from env: shelfmark's settings resolver
# checks the environment before its own config files, so AUTH_METHOD and
# the OIDC_* vars below are authoritative and the matching fields render
# read-only in the UI. `DISABLE_LOCAL_AUTH` drops the "a local admin must
# exist before OIDC can be enabled" prerequisite, so there is no
# first-boot account registration and no UI bootstrap step — the first
# authentik login provisions the account.
#
# Admin rights come from authentik group membership rather than a
# database role: `OIDC_ADMIN_GROUP = Infrastructure` promotes anyone in
# that group to shelfmark admin on each login, while the
# application's policy binding admits the whole Users group as
# non-admins. Non-admins see only their own downloads and submit
# requests for approval, which is the point of running it with real
# identities instead of forward-auth.
#
# Volumes. `/books` is bookorbit's book-dock (the shared ingest folder
# it watches) and is the destination for ebooks *and* audiobooks:
# bookorbit is the single library for both, so nothing here writes to a
# library directory directly and there is no `/audiobooks` mount.
# `/mnt/content/Downloads` is mounted at its *host* path deliberately:
# for torrent/usenet releases shelfmark has to open the exact path its
# download client reports, and sabnzbd runs natively on the host, so
# only an identical path avoids a Remote Path Mapping.
#
# Direct Download uses the bundled chromium to solve Cloudflare
# challenges, which is why this is the standard image and not
# `shelfmark-lite` — upstream calls out that an external resolver
# (our flaresolverr, at its published
# `myServiceEndpoints.flaresolverr.containerUrl` via
# USING_EXTERNAL_BYPASSER + EXT_BYPASSER_URL) is slower and less
# reliable. It wants ~2GB of headroom; swap to lite + flaresolverr if
# this ever lands on a host that can't spare it.
#
# Prowlarr and sabnzbd are wired from env too, so the search and
# download path comes up configured on a fresh install. Both generate
# their own API key into their own config file, so the values can't come
# from sops — they're read off disk at boot by
# `myRuntimeCredentials` (modules/system/runtime-credentials.nix), the
# same registry homepage's widgets pull from, and handed to podman as a
# second --env-file. Both run natively on the host, so their URLs are the
# container-side ones each publishes in `myServiceEndpoints`
# (modules/system/service-endpoints.nix) rather than a container name or
# a copied port.
{ inputs, ... }:
{
  flake.modules.nixos.shelfmark =
    {
      config,
      hostSpec,
      ...
    }:
    let
      sopsFolder = (builtins.toString inputs.nix-secrets) + "/sops";
      shelfmarkHost = "shelfmark.${hostSpec.serverDomain}";
      # Native host services, reached over the podman bridge. The empty
      # fallback leaves the diagnostic to the assertion below.
      upstreams = [
        "prowlarr"
        "sabnzbd"
      ];
      containerUrl =
        name:
        let
          url = (config.myServiceEndpoints.${name} or { }).containerUrl or null;
        in
        if url == null then "" else url;
      # Where shelfmark's UI links audiobooks: bookorbit's public route.
      audiobookLibraryUrl =
        let
          url = (config.myServiceEndpoints.bookorbit or { }).publicUrl or null;
        in
        if url == null then "" else url;
      # gatus already owns 127.0.0.1:8084 on the host, so publish on a
      # distinct host port and leave the container on the image default
      # (which is also what its built-in HEALTHCHECK probes).
      hostPort = 8085;
      containerPort = 8084;
    in
    {
      assertions =
        map (name: {
          assertion = containerUrl name != "";
          message = "modules/apps/shelfmark.nix runs in a container and needs myServiceEndpoints.${name}.containerUrl, published by modules/apps/${name}.nix.";
        }) upstreams
        ++ [
          {
            assertion = audiobookLibraryUrl != "";
            message = "modules/apps/shelfmark.nix links audiobooks to myServiceEndpoints.bookorbit.publicUrl, published by modules/apps/bookorbit.nix.";
          }
        ];

      myObservability.monitoredSystemdUnits = [ "podman-shelfmark" ];

      myRecovery.apps.shelfmark = {
        kind = "sqlite";
        order = 260;
        units = [ "podman-shelfmark.service" ];
        stateRefs = [
          {
            kind = "container";
            name = "shelfmark";
          }
        ];
        health.url = "http://127.0.0.1:8085/api/health";
      };

      myAuthentik.oidcApps.shelfmark = {
        extraEntries = [ ./shelfmark-blueprints/extra.yaml ];
        # Shelfmark requires email_verified: true for account linking and
        # logs a skipped email-based link on every login otherwise.
        emailVerified = true;
        grantTypes = [
          "authorization_code"
          "refresh_token"
        ];
        propertyMappings = [
          { managed = "openid"; }
          { managed = "email"; }
          { managed = "profile"; }
          { keyOf = "scope-shelfmark-groups"; }
        ];
        redirectUris = [
          {
            matchingMode = "strict";
            url = "https://shelfmark.@serverDomain@/api/auth/oidc/callback";
          }
        ];
        appRestartUnit = [ "podman-shelfmark.service" ];
        displayName = "Shelfmark";
        # Anna's Archive donator key, which buys fast (no-wait,
        # no-bypasser) Direct Download slots. It rides along in the
        # OIDC env file rather than a template of its own — that file
        # already exists, already bounces the container on rotation,
        # and this is the only other secret shelfmark reads.
        #
        # Deliberately NOT under the `<app>/<key>` convention: the key
        # belongs to the AA account, not to shelfmark, so it lives in
        # server-shared.yaml where a second consumer can reach it without
        # a per-host copy. No `restartUnits` on the secret — the template
        # referencing it re-renders on rotation and carries them.
        extraSecrets."annas-archive/authkey".sopsFile = "${sopsFolder}/server-shared.yaml";
        extraEnvLines = ''
          AA_DONATOR_KEY=${config.sops.placeholder."annas-archive/authkey"}
        '';
        homepage = {
          group = "Requests";
          icon = "shelfmark";
          # Bindery is the default path; shelfmark is where you go when
          # the indexers it searches don't have the book.
          description = "Book and Audiobook search";
        };
      };

      myContainerApp.shelfmark = {
        port = hostPort;
        inherit containerPort;
        linuxServer = true;
        stateDirs = [
          "/var/lib/containers/shelfmark"
          "/var/lib/containers/shelfmark/config"
        ];
      };

      virtualisation.oci-containers.containers.shelfmark = {
        # renovate: datasource=docker depName=ghcr.io/calibrain/shelfmark
        image = "ghcr.io/calibrain/shelfmark:v1.9.1";
        volumes = [
          "/var/lib/containers/shelfmark/config:/config"
          "/mnt/content/books_intake:/books"
          # Same path inside and out — see the volumes note above.
          "/mnt/content/Downloads:/mnt/content/Downloads"
        ];
        environment = {
          AUTH_METHOD = "oidc";
          # No local accounts exist, so the login page is the authentik
          # button alone. This is also what makes OIDC usable without
          # first registering a local admin.
          DISABLE_LOCAL_AUTH = "true";
          OIDC_DISCOVERY_URL = config.myAuthentik.oidcApps.shelfmark.discoveryUrl;
          OIDC_USE_ADMIN_GROUP = "true";
          OIDC_GROUP_CLAIM = "groups";
          OIDC_ADMIN_GROUP = "Infrastructure";
          OIDC_BUTTON_LABEL = "Sign in with authentik";
          # Caddy terminates TLS and shelfmark is never reachable over
          # plain HTTP, so the session cookie can be Secure-only.
          SESSION_COOKIE_SECURE = "true";

          # Both sabnzbd categories land under complete_dir, i.e. inside
          # the /mnt/content/Downloads mount above, which is what makes
          # the identical-path trick work end to end. The audiobook
          # category has to be named explicitly; left empty, audiobooks
          # would be filed under `books`.
          PROWLARR_ENABLED = "true";
          PROWLARR_URL = containerUrl "prowlarr";
          PROWLARR_USENET_CLIENT = "sabnzbd";
          SABNZBD_URL = containerUrl "sabnzbd";
          SABNZBD_CATEGORY = "books";
          SABNZBD_CATEGORY_AUDIOBOOK = "audiobooks";

          # Audiobooks go to the book-dock alongside ebooks, and bookorbit
          # files them into its audiobook library on finalize. Pinned
          # explicitly rather than left empty (which would also resolve to
          # /books) so the UI can't point it back at a library directory.
          # Hardlinking stays off: the dock is emptied by bookorbit as it
          # finalizes, and hardlinks would also suppress archive extraction
          # for the zip/rar releases audiobooks frequently arrive as.
          DESTINATION_AUDIOBOOK = "/books";
          HARDLINK_TORRENTS_AUDIOBOOK = "false";

          # Upstream's default is `rename`, which renames single-file
          # downloads but leaves multi-file ones with their original names
          # and drops every part straight into the destination root — so a
          # 39-part MP3 audiobook lands as 39 loose files in the top level of
          # the dock, indistinguishable from the next release's parts.
          # `organize` keeps each release in its own folder with zero-padded
          # part numbers, which is also the one-folder-per-audiobook layout
          # bookorbit's scanner merges into a single book. Organize mode
          # warns against ingest folders (see FILE_ORGANIZATION below); for
          # audiobooks the per-book folder is the lesser evil.
          FILE_ORGANIZATION_AUDIOBOOK = "organize";
          # `{ (Year)}` and `{ - Part }{PartNumber}` are conditional blocks —
          # a brace block whose token resolves empty renders as nothing at
          # all, so a single-file m4b gets `Title.m4b` rather than
          # `Title - Part .m4b`, and a book with no year gets `Title` rather
          # than `Title ()`.
          TEMPLATE_AUDIOBOOK_ORGANIZE = "{Author}/{Title}{ (Year)}/{Title}{ - Part }{PartNumber}";

          # Ebooks stay on `rename`: organize mode warns against ingest
          # folders, and bookorbit wants files to ingest, not a managed tree
          # to walk. Pinned rather than left to the UI so it can't drift into
          # organize and quietly break the hand-off.
          FILE_ORGANIZATION = "rename";

          AUDIOBOOK_LIBRARY_URL = audiobookLibraryUrl;
        };
        environmentFiles = [
          config.sops.templates."shelfmark.env".path
          config.myRuntimeCredentials.consumers.shelfmark.envFile
        ];
      };

      # Shelfmark builds its OIDC callback URL from the incoming request,
      # so X-Forwarded-Proto / -Host have to survive the hop. Caddy sets
      # both on `reverse_proxy` by default; the redirect_uri in the
      # blueprint is pinned to the value they produce.
      myCaddy.apps.shelfmark = {
        host = shelfmarkHost;
        upstream.port = hostPort;
      };

      # The readers are declared in prowlarr.nix / sabnzbd.nix next to the
      # services that write the keys.
      myRuntimeCredentials.consumers.shelfmark = {
        vars = [
          "PROWLARR_API_KEY"
          "SABNZBD_API_KEY"
        ];
        units = [ "podman-shelfmark.service" ];
      };

      # users.db holds the accounts, per-user delivery preferences and
      # the request queue — the only sqlite in /config, everything else
      # there is JSON. Stage a consistent copy for the nightly restic
      # run rather than trusting a mid-write hot copy.
      mySqliteQuiesce.apps.shelfmark.databases = [
        "/var/lib/containers/shelfmark/config/users.db"
      ];
    };
}
