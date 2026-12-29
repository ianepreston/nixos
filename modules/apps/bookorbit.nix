# BookOrbit - self-hosted ebook / audiobook / comic library + reader
# Container; not in nixpkgs (NestJS + Vue). PUID:PGID are pinned to
# server-${env}:servers for NFS UID alignment (the library lives on the
# Synology share under /mnt/content).
#
# Postgres via myPostgresApp (TCP + sops `bookorbit/db_password`). The
# app needs the `uuid-ossp`, `pg_trgm`, and `vector` (pgvector)
# extensions present in its database. None of the three are
# "trusted" extensions, so `CREATE EXTENSION` needs superuser — the
# contract's `extensions` pre-creates them as the postgres superuser
# before the container starts (the app's own migrations then
# `CREATE EXTENSION IF NOT EXISTS` as no-ops).
#
# OIDC is configured in the app UI (Settings -> OIDC / SSO) and stored
# in bookorbit's own postgres, not via env — so this registers via
# myAuthentik.oidcApps with clientCredsInAppEnv = false. After first boot, complete the local
# admin setup (the SETUP_BOOTSTRAP_TOKEN is sent as the x-setup-token
# header by the setup wizard), then under Settings -> OIDC / SSO add a
# provider with:
#   Issuer:        https://authentik.<serverDomain>/application/o/bookorbit/
#   Client ID:     bookorbit/oidc_client_id     (in sops)
#   Client secret: bookorbit/oidc_client_secret (in sops)
# The blueprint provider strictly matches two redirect URIs: the web one,
# https://bookorbit.<serverDomain>/oauth2-callback, and bookorbit://oauth2-callback
# for the official iOS/watchOS app. The latter is compiled into the App Store
# binary, so NATIVE_REDIRECT_URI must stay unset here — overriding it only
# desynchronizes bookorbit's own allowlist from authentik's.
#
# ## Requests: pinned indexer plugins
#
# BookOrbit ships no shadow-library indexer source. Two community indexers
# from orbit-plugins/bookorbit-plugins-extra (MIT) — LibGen and Z-Library —
# are pinned by commit and content hash, then copied to
# /var/lib/containers/bookorbit/data/plugins/indexers/libgen/index.mjs and
# /var/lib/containers/bookorbit/data/plugins/indexers/zlibrary/index.mjs
# before every container start (the container's
# /data/plugins/indexers/{libgen,zlibrary}/). Nix places no other plugin
# directory. Plugins run inside BookOrbit's Node process with its database
# credentials, encryption keys and library mounts — the loader wrapper is not
# a sandbox. Keep the UI's signed plugin auto-update off: a UI update survives
# only until the next restart, when the pre-start copy overwrites it with the
# pinned file. The copy, not a symlink, is required because the container
# cannot see /nix/store.
#
# Renovate tracks orbit-plugins/bookorbit-plugins-extra main through one
# shared commit pin, so both plugins move to the same commit; the
# renovate-hashes workflow regenerates both content hashes through the
# `regen-hash:` markers below. For a manual bump, change the commit and take
# the new index.mjs SHA-256 values from the repository's
# updates/{libgen,zlibrary}.json (or run `task hashes`).
#
# Requests needs BOOK_REQUEST_ENCRYPTION_KEY
# (`bookorbit/book_request_encryption_key` in sops) before a source or download
# client with a credential can be saved.
# Changing that key later makes stored credentials undecryptable: generate it
# once and do not rotate it casually.
#
# One-time UI setup after first boot, per host (Settings -> Server -> Requests):
#   - add a LibGen source (default base URL https://libgen.li)
#   - add a Z-Library source: enter a trusted HTTPS base URL that serves the
#     Z-Library API directly, and enter either the account e-mail + password
#     (password in the Session ID field) or the session cookies
#     `remix_userid:remix_userkey`; resolving a file spends one of the
#     account's daily downloads
#   - add the sources for audiobooks the same way, with a download client
#     where a source needs one
#   - set the default ebook and audiobook destinations
#   - turn on request auto-grab and periodic re-search
#   - leave plugin auto-update off
#   - add a SABnzbd download client:
#       URL:           http://host.containers.internal:18080
#       API key:       SABnzbd's own (from its UI)
#       Categories:    books, audiobooks
#       Path mapping (remote -> local), one per category:
#         /mnt/content/Downloads/complete/books -> /mnt/content/Downloads/complete/books
#         /mnt/content/Downloads/complete/audiobooks -> /mnt/content/Downloads/complete/audiobooks
#       Use hardlinks: off
#       Remove completed downloads: on
#     BookOrbit refuses to import from a download client without a path
#     mapping, even when both sides are the same path. SABnzbd runs natively
#     and reports host paths, so each mapping is identity; the container sees
#     each category dir at the same path because it is bind-mounted there
#     (and writable, since BookOrbit deletes the job folder through the
#     mapping). Hardlinks stay off: the downloads and book dock are separate
#     bind mounts, so linking cannot succeed and import copies instead.
#     Remove completed downloads is on because nothing else prunes
#     complete/. Only the books and audiobooks category dirs are mounted
#     rather than all of complete/: BookOrbit, including its indexer
#     plugins, runs in one process with write access to these mounts, so
#     exposing just the two requested categories limits that write access.
#
# ## Followed series and authors (`bookorbit-follower`)
#
# `bookorbit-follower` (modules/apps/_bookorbit/follower.py) runs daily from
# `bookorbit-follower.timer` (Persistent) and files BookOrbit requests for new
# releases of followed series and authors. It is driven by two collections
# owned by the API key's user: `Following` follows ebooks and
# `Following (audio)` follows audiobooks. Each book in a collection follows
# the series it carries, or its author when the book has no series; the same
# book in both collections is followed for both media kinds. Only releases on
# or after a follow was first seen are filed; an ebook whose print edition or
# work date is older than that counts as backlist. Fill older gaps on demand
# with a manual `sudo bookorbit-follower --fill-gaps <series id|slug|name>`
# run.
# `sudo bookorbit-follower --dry-run` logs what would be held or filed after
# the ownership checks without creating requests or writing state; plain
# `sudo bookorbit-follower` runs the daily pass on demand. The wrapper starts
# a transient systemd unit with the service's user, group, credentials, state
# dir and environment; an exclusive state lock keeps timer and manual runs
# from overlapping.
#
# State lives in /var/lib/containers/bookorbit/follower/state.json, inside the
# container's preserved, backed-up state dir and outside data/, with resolved
# follow targets, announced or undated works, and filed Hardcover book IDs
# keyed by media kind.
#
# Credentials arrive through systemd LoadCredential:
#   bookorbit/follower_api_key (host sops file): a BookOrbit API key owned by
#     the user whose collections count, permissions `book_request_access` and
#     `book_request_auto_approve`, not Administrator, expiry never.
#   hardcover/api_token (server-shared.yaml): a Hardcover token with
#     `read:catalog`.
# A 401 from either API or a missing required collection fails the unit; one
# unresolvable follow is logged and skipped.
#
# One-time operator setup per host before live filing:
#   - create the `Following` and `Following (audio)` collections owned by the
#     API key's user and add the books to follow;
#   - create the BookOrbit API key and Hardcover token, and provision the two
#     sops secrets.
# Complete the Requests sources, destinations and automation settings listed
# in the one-time UI setup section for both media kinds.
{ inputs, ... }:
let
  # renovate: datasource=git-refs depName=orbit-plugins/bookorbit-plugins-extra
  rev = "cd36dff78b6ea96dd6817fb699fd20561d658330";

  # Also published as flake packages so `task hashes` can reach each content
  # hash through the `regen-hash:` markers below.
  mkLibgenPlugin =
    pkgs:
    pkgs.fetchurl {
      name = "bookorbit-libgen-index.mjs";
      url = "https://raw.githubusercontent.com/orbit-plugins/bookorbit-plugins-extra/${rev}/indexers/libgen/index.mjs";
      # regen-hash: packages.x86_64-linux.bookorbit-libgen-plugin
      hash = "sha256-vDG2TJPp6K+B/SYCA2fr7s9DLgWQ9nD1Pa0cPjYIdCQ=";
    };

  mkZlibraryPlugin =
    pkgs:
    pkgs.fetchurl {
      name = "bookorbit-zlibrary-index.mjs";
      url = "https://raw.githubusercontent.com/orbit-plugins/bookorbit-plugins-extra/${rev}/indexers/zlibrary/index.mjs";
      # regen-hash: packages.x86_64-linux.bookorbit-zlibrary-plugin
      hash = "sha256-6ntpUwiXPNTvAWVSPs5Wsp0kc8V1KrwcRkIqlulTj/E=";
    };
in
{
  perSystem =
    { pkgs, ... }:
    {
      packages = {
        bookorbit-libgen-plugin = mkLibgenPlugin pkgs;
        bookorbit-zlibrary-plugin = mkZlibraryPlugin pkgs;
      };
    };

  flake.modules.nixos.bookorbit =
    {
      config,
      hostSpec,
      lib,
      pkgs,
      ...
    }:
    let
      sopsFolder = (builtins.toString inputs.nix-secrets) + "/sops";
      bookorbitHost = "bookorbit.${hostSpec.serverDomain}";
      pg = config.myPostgresApp.bookorbit;
      libgenPlugin = mkLibgenPlugin pkgs;
      zlibraryPlugin = mkZlibraryPlugin pkgs;
      # doCheck = false: ruff (git-hooks.nix) is the single Python authority;
      # writePython3's flake8 pass conflicts with ruff-format's W503 style.
      follower = pkgs.writers.writePython3 "bookorbit-follower" {
        doCheck = false;
      } (builtins.readFile ./_bookorbit/follower.py);
      followerCommand = pkgs.writeShellApplication {
        name = "bookorbit-follower";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.systemd
        ];
        text = ''
          if [ "$(id -u)" -ne 0 ]; then
            echo "bookorbit-follower: run as root with sudo" >&2
            exit 1
          fi
          exec systemd-run \
            --quiet --pipe --wait --collect \
            --unit="bookorbit-follower-manual-$$" \
            --property=Type=oneshot \
            --property=User=${hostSpec.serverUser} \
            --property=Group=${hostSpec.serverGroup} \
            --property=StateDirectory=containers/bookorbit/follower \
            --property=StateDirectoryMode=0750 \
            --property=LoadCredential=bookorbit_api_key:${
              config.sops.secrets."bookorbit/follower_api_key".path
            } \
            --property=LoadCredential=hardcover_api_token:${config.sops.secrets."hardcover/api_token".path} \
            --setenv=BOOKORBIT_URL=${config.myServiceEndpoints.bookorbit.url} \
            --setenv=STATE_FILE=/var/lib/containers/bookorbit/follower/state.json \
            ${follower} "$@"
        '';
      };
      # 3000 is grafana's on the server hosts; pick a free port and let
      # the container's PORT match it (publish + caddy + app all agree).
      port = 3017;
    in
    {
      environment.systemPackages = [ followerCommand ];

      myObservability.monitoredSystemdUnits = [
        "podman-bookorbit"
        "bookorbit-follower"
      ];

      myRecovery.apps.bookorbit = {
        kind = "postgres";
        order = 50;
        units = [ "podman-bookorbit.service" ];
        stateRefs = [
          {
            kind = "container";
            name = "bookorbit";
          }
        ];
        inherit (pg.connection) database;
        health.url = "http://127.0.0.1:3017/api/v1/health";
      };

      myPostgresApp.bookorbit = {
        consumerService = [ "podman-bookorbit.service" ];
        extensions = [
          "uuid-ossp"
          "pg_trgm"
          "vector"
        ];
        # uuid-ossp and pg_trgm are bundled with the server package.
        extensionPackages = ps: [ ps.pgvector ];
      };

      myAuthentik.oidcApps.bookorbit = {
        openInNewTab = false;
        redirectUris = [
          {
            matchingMode = "strict";
            url = "https://bookorbit.@serverDomain@/oauth2-callback";
          }
          {
            matchingMode = "strict";
            url = "bookorbit://oauth2-callback";
          }
        ];
        clientCredsInAppEnv = false;
        homepage = {
          group = "Consumption";
          icon = "bookorbit";
          description = "Ebook + audiobook library";
        };
        displayName = "BookOrbit";
      };

      sops = {
        # JWT_SECRET signs login tokens; SETUP_BOOTSTRAP_TOKEN gates the
        # one-time /auth/setup endpoint; BOOK_REQUEST_ENCRYPTION_KEY encrypts
        # stored request-source and download-client credentials. Declared here
        # so the env template's placeholders resolve; restartUnits lives on
        # the template only.
        secrets = {
          "bookorbit/jwt_secret".sopsFile = hostSpec.sopsFile;
          "bookorbit/setup_bootstrap_token".sopsFile = hostSpec.sopsFile;
          "bookorbit/book_request_encryption_key".sopsFile = hostSpec.sopsFile;
          # Read by bookorbit-follower through LoadCredential on each timer
          # run; nothing to restart on rotation.
          "bookorbit/follower_api_key".sopsFile = hostSpec.sopsFile;
          # Hardcover account token shared across server hosts, like the
          # Anna's Archive key; no restartUnits for the same reason.
          "hardcover/api_token".sopsFile = "${sopsFolder}/server-shared.yaml";
        };

        # DATABASE_URL embeds the role password, so it (and the app secrets)
        # come through sops.templates rather than plain env.
        templates."bookorbit.env" = {
          content = ''
            DATABASE_URL=postgres://${pg.connection.user}:${
              config.sops.placeholder.${pg.secretName}
            }@${pg.connection.containerHost}:${toString pg.connection.port}/${pg.connection.database}
            JWT_SECRET=${config.sops.placeholder."bookorbit/jwt_secret"}
            SETUP_BOOTSTRAP_TOKEN=${config.sops.placeholder."bookorbit/setup_bootstrap_token"}
            BOOK_REQUEST_ENCRYPTION_KEY=${config.sops.placeholder."bookorbit/book_request_encryption_key"}
          '';
          restartUnits = [ "podman-bookorbit.service" ];
        };
      };

      myContainerApp.bookorbit = {
        inherit port;
        linuxServer = true;
        stateDirs = [
          "/var/lib/containers/bookorbit"
          "/var/lib/containers/bookorbit/data"
        ];
        # Upstream compose's cap set: the entrypoint needs
        # CHOWN/DAC_OVERRIDE/FOWNER/SET[UG]ID to fix /data perms and drop
        # privileges. KILL goes beyond upstream (#1122): the image's
        # entrypoint is `tini -s --`, running as root, and the app runs as
        # PUID after su-exec. Without CAP_KILL root cannot signal another
        # uid, so on `podman stop` tini fails to forward SIGTERM ("Operation
        # not permitted"), exits 1, and node is SIGKILLed when the namespace
        # is torn down — never shut down cleanly, and the unit ends failed.
        capabilities = [
          "CHOWN"
          "DAC_OVERRIDE"
          "FOWNER"
          "KILL"
          "SETGID"
          "SETUID"
        ];
        # Once SIGTERM reaches node, NestJS (enableShutdownHooks) closes the
        # app and then re-raises the signal, so tini exits 128+15. That is
        # the clean-stop result; without it a successful `systemctl stop`
        # still leaves the unit failed and trips the recovery stop guard
        # (#1017). Anything else (tini's forwarding failure, a SIGKILL after
        # podman's stop timeout) stays a failure.
        cleanStopExitStatus = [ 143 ];
      };

      virtualisation.oci-containers.containers.bookorbit = {
        # Track the semver tag rather than the rolling `latest` / `sha-*`
        # tags so renovate PRs carry a version and changelog and a too-new
        # release can be held back; the digest pin keeps it reproducible.
        # renovate: datasource=docker depName=ghcr.io/bookorbit/bookorbit
        image = "ghcr.io/bookorbit/bookorbit:3.14.0@sha256:7311c33f36776d505b85e865b7a79e34590bfc9bdba1c02e2b87ee817ea067e4";
        # The image starts as root (caps above), repairs /data ownership,
        # then drops to PUID:PGID. Don't set `user` — it short-circuits
        # the entrypoint's permission fix.
        volumes = [
          "/var/lib/containers/bookorbit/data:/data"
          "/mnt/content/books:/books"
          "/mnt/content/audiobooks:/audiobooks"
          "/mnt/content/Comics:/comics"
          "/mnt/content/books_intake:/data/book-dock"
          # SABnzbd's complete dirs for the two request categories, mounted
          # writable at the same host path so the identity path mappings work
          # and BookOrbit can remove finished jobs. Only these categories are
          # exposed: the container (and its plugins) gains write access to
          # each mount.
          "/mnt/content/Downloads/complete/books:/mnt/content/Downloads/complete/books"
          "/mnt/content/Downloads/complete/audiobooks:/mnt/content/Downloads/complete/audiobooks"
        ];
        environment = {
          NODE_ENV = "production";
          PORT = toString port;
          APP_URL = "https://${bookorbitHost}";
          # authentik.<serverDomain> resolves to a private/LAN address on
          # this network; bookorbit rejects local issuer/discovery URLs
          # unless this is set. Trusted self-hosted IdP, so allow it.
          OIDC_ALLOW_LOCAL_ISSUERS = "true";
        };
        environmentFiles = [ config.sops.templates."bookorbit.env".path ];
        # Mirror the upstream compose hardening: read-only rootfs with a
        # tmpfs for /tmp; the minimal cap set is myContainerApp's
        # `capabilities` above.
        extraOptions = [
          "--init"
          "--read-only"
          "--tmpfs=/tmp"
          "--security-opt=no-new-privileges"
        ];
      };

      systemd = {
        services = {
          # Place the pinned plugins in the container's /data tree before
          # every start, overwriting UI-updated copies so the hash pins stay
          # authoritative. The image's entrypoint repairs /data ownership
          # before dropping to PUID:PGID.
          podman-bookorbit.preStart = ''
            install -D -m 0644 ${libgenPlugin} /var/lib/containers/bookorbit/data/plugins/indexers/libgen/index.mjs
            install -D -m 0644 ${zlibraryPlugin} /var/lib/containers/bookorbit/data/plugins/indexers/zlibrary/index.mjs
          '';

          bookorbit-follower = {
            description = "Follow BookOrbit series and authors on Hardcover and file requests";
            after = [
              "podman-bookorbit.service"
              "sops-install-secrets.service"
            ];
            wants = [
              "podman-bookorbit.service"
              "sops-install-secrets.service"
            ];
            serviceConfig = {
              Type = "oneshot";
              User = hostSpec.serverUser;
              Group = hostSpec.serverGroup;
              ExecStart = follower;
              # Inside the container app's preserved + backed-up state dir,
              # outside data/ (the image re-owns /data), so no separate
              # myAppState entry.
              StateDirectory = "containers/bookorbit/follower";
              StateDirectoryMode = "0750";
              LoadCredential = [
                "bookorbit_api_key:${config.sops.secrets."bookorbit/follower_api_key".path}"
                "hardcover_api_token:${config.sops.secrets."hardcover/api_token".path}"
              ];
              Environment = [
                "BOOKORBIT_URL=${config.myServiceEndpoints.bookorbit.url}"
                "STATE_FILE=/var/lib/containers/bookorbit/follower/state.json"
              ];
            };
          };
        };

        timers.bookorbit-follower = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "*-*-* 06:00:00";
            # Catch up after a host was down at 06:00.
            Persistent = true;
            Unit = "bookorbit-follower.service";
          };
        };
      };

      myCaddy.apps.bookorbit = {
        host = bookorbitHost;
        upstream.port = port;
      };

      # Published so other apps link to the library through its route,
      # while the container that serves it is declared.
      myServiceEndpoints.bookorbit =
        lib.mkIf (config.virtualisation.oci-containers.containers ? bookorbit)
          {
            url = "http://127.0.0.1:${toString port}";
            publicUrl = "https://${config.myCaddy.apps.bookorbit.host}";
            unit = "podman-bookorbit.service";
          };
    };
}
