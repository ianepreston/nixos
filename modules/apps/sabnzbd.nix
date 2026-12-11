# Sabnzbd - usenet downloader
# Native services.sabnzbd from nixpkgs (Python service; user/group
# overridden to the shared server-${env}:servers user so writes
# against /mnt/content/Downloads keep their NFS UID alignment).
# auth/caddy/homepage wiring is generated from
# `myAuthentik.forwardAuthApps.sabnzbd` by modules/apps/authentik.nix.
#
# Sabnzbd refuses any HTTP request whose Host header doesn't match the
# local hostname or an entry in `host_whitelist`. The home-operations
# container baked an entrypoint that re-applied
# SABNZBD__HOST_WHITELIST_ENTRIES to the .ini on every start; we get
# the same effect by pinning host/host_whitelist via
# `services.sabnzbd.settings` — the module's preStart merges these on
# top of the existing on-disk ini (allowConfigWrite is true on
# stateVersion < 26.05, so user-editable values like usenet provider
# credentials are preserved). `host = 0.0.0.0` lets co-located
# containers (e.g. bindery) reach sabnzbd via
# `host.containers.internal:<port>`; without that the service binds
# to 127.0.0.1 only and bridge traffic gets refused at the TCP layer.
# `host.containers.internal` is whitelisted alongside the public FQDN
# for the same reason.
#
# Port is 18080, not the sabnzbd default 8080. It moved here because the
# network controller retired in #714 held 8080 on amos1, and it stays
# here now that 8080 is free: this port is mirrored into app state
# nothing in this repo manages. The sonarr/radarr/lidarr/prowlarr
# download-client rows and mylar3's `sab_host` are UI-authored, and
# shelfmark persists its own copy of SABNZBD_URL next to the env var, so
# returning to the default would mean a hand-edit in five apps on a live
# host and buy nothing. One port for one app on every server is worth
# more than reclaiming a default. In-repo consumers reach it through
# `myServiceEndpoints.sabnzbd` rather than repeating the port.
_: {
  flake.modules.nixos.sabnzbd =
    {
      config,
      hostSpec,
      lib,
      pkgs,
      ...
    }:
    let
      # The port sabnzbd actually listens on (declared in `settings.misc`
      # below), so the route, widget and published endpoint follow any
      # override of the listener.
      inherit (config.services.sabnzbd.settings.misc) port;
      # podman's name for the host on its bridge; whitelisted below and
      # published as the container-side endpoint.
      containerHost = "host.containers.internal";
      sabnzbdHost = "sabnzbd.${hostSpec.serverDomain}";
      sabnzbdUser = hostSpec.serverUser;
      inherit (hostSpec) serverUid serverGid;
      # incomplete/ lives on the local SSD, not the NFS share. par2
      # verify and unrar then read it back without bouncing TLS-wrapped
      # NFS RX against simultaneous NFS TX. Sibling of /var/lib/sabnzbd
      # so it's NOT pulled into restic (restic snapshots /var/lib/sabnzbd
      # only). Preserved via /persist (bind mount below) but ephemeral
      # in intent — partial downloads aren't worth keeping across reboots
      # except for in-flight resume. See #276.
      incompleteDir = "/var/lib/sabnzbd-incomplete";
      # Where finished downloads land on the NFS share. Importers (the *arrs,
      # mylar3, bindery, shelfmark) copy or move them out; nothing prunes it.
      completeDir = "/mnt/content/Downloads/complete";
      # Shared node_exporter textfile-collector drop dir; see
      # modules/system/observability-options.nix.
      textfileDir = config.myObservability.nodeExporterTextfileDirectory;
      appriseConfigDir = "/var/lib/containers/apprise/config";
      appriseConfigFile = "${appriseConfigDir}/sabnzbd.yml";
      # Apprise URL pointing the local apprise lib at our apprise-api
      # container under the `sabnzbd` stateful key; apprise-api fans
      # this out to whatever URLs sabnzbd.yml lists (currently the
      # shared discord alerts webhook).
      appriseUrl = "apprise://localhost:8002/sabnzbd";
      # Comic post-processing scripts (ComicRN.py under
      # /mnt/content/Downloads/sabnzbd_scripts) use `#!/usr/bin/env python`
      # and prefer the `requests` module (falling back to urllib if absent).
      # They can't find an interpreter because nixpkgs' sabnzbd wrapper does
      # an *absolute* `--set PATH` to its own tool list (par2/unrar/…) — which
      # wipes whatever systemd puts on PATH, so `systemd.services.sabnzbd.path`
      # never reaches the script subprocess (sabnzbd's create_env copies the
      # already-clobbered os.environ). Inject python into the wrapper's PATH
      # directly. `--replace-fail` is a canary: if upstream stops emitting
      # `export PATH='`, the build fails loudly instead of silently dropping
      # python again.
      scriptPython = pkgs.python3.withPackages (ps: [ ps.requests ]);
      #
      # orjson is unpatched (ACE when serializing, deserialization cache
      # poisoning); the meteorjson fork replaces it in sabnzbd's python env.
      # See lib/orjsonMeteorjson.nix.
      orjsonPatchedPython = pkgs.python3.override {
        self = orjsonPatchedPython;
        packageOverrides = import ../../lib/orjsonMeteorjson.nix;
      };
      sabnzbdPackage = (pkgs.sabnzbd.override { python3 = orjsonPatchedPython; }).overrideAttrs (old: {
        postFixup = (old.postFixup or "") + ''
          substituteInPlace $out/bin/sabnzbd \
            --replace-fail "export PATH='" "export PATH='${scriptPython}/bin:"
        '';
      });
    in
    {
      myObservability.monitoredSystemdUnits = [ "sabnzbd(-.+)?" ];

      myRecovery.apps.sabnzbd = {
        kind = "volume";
        order = 240;
        units = [ "sabnzbd.service" ];
        paths = [ "/var/lib/sabnzbd" ];
      };

      myObservability.metricRuleGroups.sabnzbd.groups = [
        {
          name = "sabnzbd";
          rules = [
            {
              # The timer below refreshes this every five minutes. The 30m
              # window tolerates a first-write/scrape gap on a new host.
              alert = "SabnzbdIncompleteStale";
              expr = "sabnzbd_incomplete_oldest_seconds > 86400";
              for = "30m";
              labels.severity = "warning";
              annotations = {
                summary = "sabnzbd has a stale file in incomplete/ on {{ $labels.instance }}";
                description = "A file under sabnzbd's incomplete dir has been there for >24h ({{ $value | humanizeDuration }}). Stalled download, wedged post-processing, or forgotten paused queue.";
              };
            }
            {
              alert = "SabnzbdIncompleteLarge";
              expr = "sabnzbd_incomplete_dir_bytes > 200 * 1024 * 1024 * 1024";
              for = "30m";
              labels.severity = "warning";
              annotations = {
                summary = "sabnzbd incomplete dir over 200 GiB on {{ $labels.instance }}";
                description = "sabnzbd_incomplete_dir_bytes = {{ $value | humanize1024 }}B for 30m. Either a release got stuck in post-processing or multiple downloads are piling up faster than they're finishing.";
              };
            }
            {
              # Fed by downloads-complete-metrics below (hourly). Nothing
              # prunes complete/ (#1001): every importer should have taken
              # its files within days, so a month-old file was orphaned.
              alert = "DownloadsCompleteStale";
              expr = "downloads_complete_oldest_seconds > 30 * 86400";
              for = "1h";
              labels.severity = "warning";
              annotations = {
                summary = "Files older than 30 days in Downloads/complete/{{ $labels.category }} on {{ $labels.instance }}";
                description = "The oldest file under {{ $labels.category }} has sat in the sabnzbd complete dir for {{ $value | humanizeDuration }}. Its importer never took it or never cleaned up; check the import, then delete the job folders by hand. downloads_complete_bytes{category=\"{{ $labels.category }}\"} has the size.";
              };
            }
          ];
        }
      ];

      myAuthentik.forwardAuthApps.sabnzbd = {
        inherit port;
        displayName = "Sabnzbd";
        # Skip forward_auth for the API so non-browser clients (bindery,
        # scripts) can authenticate with the native apikey instead of an
        # authentik session cookie. The whole API is the single /api path
        # (url_base is unset, so no /sabnzbd prefix); query params don't
        # affect Caddy path matching.
        bypassAuthPaths = [ "/api" ];
        homepage = {
          group = "Acquisition";
          icon = "sabnzbd";
          description = "Usenet downloader";
          widget = {
            type = "sabnzbd";
            url = "http://localhost:${toString port}";
            key = "{{HOMEPAGE_VAR_SABNZBD_API_KEY}}";
          };
        };
      };

      # `host = 0.0.0.0` and the whitelist entry (both below) are what make
      # the container-side URL usable.
      myServiceEndpoints.sabnzbd = {
        url = "http://127.0.0.1:${toString port}";
        containerUrl = "http://${containerHost}:${toString port}";
        unit = "sabnzbd.service";
      };

      myRuntimeCredentials.readers.SABNZBD_API_KEY = {
        sourceUnit = "sabnzbd.service";
        readScript = ''
          awk -F= '/^[[:space:]]*api_key[[:space:]]*=/ { gsub(/^[[:space:]]+|[[:space:]]+$/,"",$2); print $2; exit }' /var/lib/sabnzbd/sabnzbd.ini
        '';
      };

      services.sabnzbd = {
        enable = true;
        package = sabnzbdPackage;
        user = sabnzbdUser;
        group = hostSpec.serverGroup;
        # Opt out of the stateVersion < 26.05 default that points
        # configFile at /var/lib/sabnzbd/sabnzbd.ini (deprecated). With
        # null + allowConfigWrite=true (also a stateVersion < 26.05
        # default), the module's preStart merges existing-ini ⊕ settings
        # ⊕ secretFiles on each start — same behaviour as the old
        # host_whitelist oneshot, minus the bespoke sed.
        configFile = null;
        settings = {
          misc = {
            host = "0.0.0.0";
            # Uniform across servers; see the header for why it is not 8080.
            # mkDefault so a host can still set it with a plain assignment.
            port = lib.mkDefault 18080;
            host_whitelist = "${sabnzbdHost},${containerHost}";
            # RAM article cache. Pinned here because the nixpkgs module
            # declares cache_limit as an option with default "" and that
            # empty default is rendered into public-settings.ini, which the
            # preStart merge layers *over* the on-disk ini — so a UI-set
            # value silently reverts to empty on every restart (same fate as
            # any other declared-with-default misc field). sabnzbd recommends
            # ~25% of RAM; 2G suits the 8GB+ servers this runs on. Empty
            # cache means every article is written to disk before assembly.
            cache_limit = "2G";
            # Incomplete on local SSD; finished media gets renamed onto
            # the NFS share by sabnzbd's post-processing step. See #276
            # for the throughput story (par2 + direct_unpack reading
            # incomplete back over NFS was eating ~30 MB/s on amos1).
            download_dir = incompleteDir;
          };
          # Codified per-account connection caps (#276). The .ini is
          # writable (allowConfigWrite=true on stateVersion<26.05), so
          # operator-side tuning sticks, but the canonical value lives
          # here so a fresh deploy doesn't silently revert to the
          # provider's default. Only `connections` is set here; other
          # fields (port, ssl, credentials) come from the on-disk ini
          # via the module's preStart merge.
          servers."news.frugalusenet.com" = {
            name = "news.frugalusenet.com";
            displayname = "news.frugalusenet.com";
            host = "news.frugalusenet.com";
            # ~50 saturates frugal's per-account throughput ceiling
            # (~40-50 MB/s); past that, extra conns just pay TLS
            # overhead without adding bandwidth. See the issue thread.
            connections = 50;
          };
          apprise = {
            apprise_enable = 1;
            apprise_urls = appriseUrl;
          };
        };
      };

      myAppState.sabnzbd = {
        stateDir = "/var/lib/sabnzbd";
        user = sabnzbdUser;
      };

      # Incomplete dir: bind-mounted from /persist so partial downloads
      # survive a reboot (sabnzbd resumes them on start). It remains absent
      # from restic: a half-finished NZB unpack is not useful to restore.
      myAppState.sabnzbd-incomplete = {
        stateDir = incompleteDir;
        user = sabnzbdUser;
        group = hostSpec.serverGroup;
        backup = false;
      };

      # Apprise notifications. sabnzbd's bundled apprise library posts
      # to our apprise-api container under the `sabnzbd` stateful key;
      # apprise-api itself reads /config/sabnzbd.yml (rendered below)
      # to decide where to fan out. Wiring lives here, not in
      # apprise.nix, so the destination travels with sabnzbd's module
      # and apprise stays unaware of who its consumers are.
      sops.templates."apprise-sabnzbd.env" = {
        content = ''
          DISCORD_WEBHOOK=${config.sops.placeholder."discord/alerts_webhook"}
        '';
        restartUnits = [ "apprise-sabnzbd-config.service" ];
      };

      systemd = {
        # Make sure incompleteDir exists before sabnzbd starts (the
        # preservation bind-mount creates the path, but only on
        # impermanence hosts; tmpfiles covers the non-impermanent case
        # and pins ownership either way).
        tmpfiles.rules = [
          "d ${incompleteDir} 0700 ${sabnzbdUser} ${hostSpec.serverGroup} - -"
        ];

        services = {
          # Publish two textfile-collector metrics for #276's alerts:
          #   sabnzbd_incomplete_oldest_seconds — age of the oldest file
          #     in the incomplete dir. >24h is a stalled download /
          #     wedged post-processor / forgotten paused queue.
          #   sabnzbd_incomplete_dir_bytes — total size of the incomplete
          #     dir. Threshold rule in modules/system/victoriametrics.nix
          #     covers the "shared with /persist, no dedicated mount" case
          #     (issue's option (a/b), not (c)).
          # Atomic write via tempfile + rename so a crashed run never
          # leaves a partial `.prom` for node_exporter to scrape.
          sabnzbd-incomplete-metrics = {
            description = "publish sabnzbd incomplete-dir metrics to node_exporter textfile collector";
            serviceConfig = {
              Type = "oneshot";
              User = "root";
              Environment = [
                "INCOMPLETE_DIR=${incompleteDir}"
                "OUT=${textfileDir}/sabnzbd.prom"
                "PATH=${
                  pkgs.lib.makeBinPath [
                    pkgs.coreutils
                    pkgs.findutils
                    pkgs.gawk
                  ]
                }"
              ];
            };
            script = ''
              set -eu
              oldest=0
              if [ -d "$INCOMPLETE_DIR" ]; then
                oldest_mtime=$(find "$INCOMPLETE_DIR" -type f -printf '%T@\n' 2>/dev/null | sort -n | head -1 || true)
                if [ -n "$oldest_mtime" ]; then
                  now=$(date +%s)
                  oldest=$(awk -v now="$now" -v t="$oldest_mtime" 'BEGIN { printf "%d", now - t }')
                fi
              fi
              bytes=$(du -sb "$INCOMPLETE_DIR" 2>/dev/null | awk '{print $1}')
              : ''${bytes:=0}
              tmp=$(mktemp -p "$(dirname "$OUT")" .sabnzbd.prom.XXXXXX)
              {
                echo "# HELP sabnzbd_incomplete_oldest_seconds Age in seconds of the oldest file under sabnzbd's incomplete dir."
                echo "# TYPE sabnzbd_incomplete_oldest_seconds gauge"
                echo "sabnzbd_incomplete_oldest_seconds $oldest"
                echo "# HELP sabnzbd_incomplete_dir_bytes Total bytes under sabnzbd's incomplete dir."
                echo "# TYPE sabnzbd_incomplete_dir_bytes gauge"
                echo "sabnzbd_incomplete_dir_bytes $bytes"
              } > "$tmp"
              chmod 0644 "$tmp"
              mv "$tmp" "$OUT"
            '';
          };

          # Per-category age and size of what is left in the NFS complete
          # dir, for DownloadsCompleteStale. The scan runs as the share's
          # owner because root is squashed on the NAS; the script (and why
          # a failed scan keeps the previous file) is documented inline.
          downloads-complete-metrics = {
            description = "publish sabnzbd complete-dir staleness metrics to node_exporter textfile collector";
            unitConfig.RequiresMountsFor = [ completeDir ];
            serviceConfig = {
              Type = "oneshot";
              User = "root";
              # A hung NFS mount must fail the unit (SystemdUnitFailed)
              # rather than wedge the timer.
              TimeoutStartSec = "10m";
              Environment = [
                "COMPLETE_DIR=${completeDir}"
                "OUT=${textfileDir}/downloads-complete.prom"
                "RUN_UID=${toString serverUid}"
                "RUN_GID=${toString serverGid}"
                "PATH=${
                  pkgs.lib.makeBinPath [
                    pkgs.coreutils
                    pkgs.findutils
                    pkgs.gawk
                    pkgs.util-linux
                  ]
                }"
              ];
            };
            script = builtins.readFile ./_sabnzbd/complete-metrics.sh;
          };

          apprise-sabnzbd-config = {
            description = "Render apprise stateful config for sabnzbd";
            wantedBy = [ "multi-user.target" ];
            before = [ "podman-apprise.service" ];
            # Explicit ordering on the sops decryption unit
            # (sops.useSystemdActivation = true in modules/system/sops.nix).
            # Without this, EnvironmentFile= points at
            # /run/secrets/rendered/apprise-sabnzbd.env before sops has
            # rendered the template, the unit fails with "Failed to load
            # environment files", and only the sops template's restartUnits
            # hook (which fires after rendering) recovers it ~minutes later.
            # See #194. ConditionPathExists below belt-and-suspenders the
            # case where sops *finishes* but this specific render failed.
            after = [ "sops-install-secrets.service" ];
            wants = [ "sops-install-secrets.service" ];
            unitConfig.ConditionPathExists = config.sops.templates."apprise-sabnzbd.env".path;
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              EnvironmentFile = config.sops.templates."apprise-sabnzbd.env".path;
            };
            script = ''
              set -e
              install -d -m 0750 -o ${toString serverUid} -g ${toString serverGid} ${appriseConfigDir}
              umask 027
              # Apprise needs Discord webhooks in discord://ID/TOKEN form,
              # not the raw https URL stored in sops (which alertmanager
              # consumes directly). Discord accepts (and pastes from its UI)
              # both discord.com and the legacy discordapp.com hostnames, so
              # strip either prefix — the second expansion is a no-op when
              # the first matched.
              discord_path="''${DISCORD_WEBHOOK#https://discord.com/api/webhooks/}"
              discord_path="''${discord_path#https://discordapp.com/api/webhooks/}"
              cat > ${appriseConfigFile} <<EOF
              urls:
                - discord://$discord_path
              EOF
              chown ${toString serverUid}:${toString serverGid} ${appriseConfigFile}
              chmod 0640 ${appriseConfigFile}
            '';
          };
        };

        timers.sabnzbd-incomplete-metrics = {
          description = "Periodic sabnzbd incomplete-dir metrics refresh";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            # 5m matches the SabnzbdIncompleteStale `for: 30m` window —
            # plenty of samples to debounce, low enough to surface a
            # newly-stalled download within an hour.
            OnBootSec = "2m";
            OnUnitActiveSec = "5m";
            AccuracySec = "30s";
          };
        };

        timers.downloads-complete-metrics = {
          description = "Periodic sabnzbd complete-dir staleness refresh";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            # Hourly: the threshold is 30 days, and the NFS walk is not free.
            OnBootSec = "10m";
            OnUnitActiveSec = "1h";
            AccuracySec = "1m";
          };
        };
      };

    };
}
