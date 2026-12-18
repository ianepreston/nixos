# Mylar3 - comics manager
# Container; auth/caddy/homepage wired via myAuthentik.forwardAuthApps.
_: {
  flake.modules.nixos.mylar3 =
    {
      config,
      hostSpec,
      pkgs,
      ...
    }:
    let
      inherit (hostSpec) serverUser;
      port = 8090;
      # Comics library on the NFS share. The perms-sweep below keeps it
      # world-readable; see the mylar3-comics-perms unit for the why.
      comicsDir = "/mnt/content/Comics";
      # LinuxServer image nests its app data under /config/mylar, so the
      # SQLite DB lands here on the host (the /config mount is
      # /var/lib/containers/mylar3). Rollback-journal mode + local btrfs,
      # so a root `sqlite3 -readonly` reads it cleanly alongside the
      # running container.
      dbPath = "/var/lib/containers/mylar3/mylar/mylar.db";
      # Shared node_exporter textfile-collector drop dir; see
      # modules/system/observability-options.nix.
      textfileDir = config.myObservability.nodeExporterTextfileDirectory;
    in
    {
      myObservability.monitoredSystemdUnits = [ "podman-mylar3" ];

      myRecovery.apps.mylar3 = {
        kind = "volume";
        order = 160;
        units = [ "podman-mylar3.service" ];
        stateRefs = [
          {
            kind = "container";
            name = "mylar3";
          }
        ];
      };

      myObservability.metricRuleGroups.mylar3.groups = [
        {
          name = "mylar3";
          rules = [
            {
              # The textfile timer below publishes the oldest Snatched item.
              # Its SQL covers both issues and annuals; see that unit for the
              # manual recovery paths.
              alert = "MylarSnatchedStuck";
              expr = "mylar3_snatched_oldest_seconds > 21600";
              for = "30m";
              labels.severity = "warning";
              annotations = {
                summary = "Mylar has a stuck Snatched issue on {{ $labels.instance }}";
                description = "A Mylar issue has been Snatched for >6h ({{ $value | humanizeDuration }}) without importing — completed-download-handling likely lost the SAB nzo_id, or the release is unavailable. See the manual post_process runbook in modules/apps/mylar3.nix.";
              };
            }
          ];
        }
      ];

      myAuthentik.forwardAuthApps.mylar = {
        inherit port;
        displayName = "Mylar";
        # Skip forward_auth for Mylar's REST API (single `/api` endpoint,
        # authenticated by an `apikey` query param) so non-browser clients
        # can reach it with the native API key instead of the authentik
        # session cookie they don't have.
        bypassAuthPaths = [ "/api" ];
        homepage = {
          group = "Acquisition";
          icon = "mylar";
          description = "Comics manager";
        };
      };

      myContainerApp.mylar3 = {
        inherit port;
        linuxServer = true;
      };

      systemd = {
        # Stuck-Snatched detector. Mylar's SAB
        # completed-download-handling tracks each grab by the nzo_id SAB
        # returns at send time and has no recovery when that id vanishes
        # (SAB retry/re-add, or a failed slot purged by
        # sab_remove_failed) — the historycheck loops "Cannot find nzb …
        # was it removed?" forever and the issue sits in Snatched without
        # ever importing. The files are usually complete on disk; only
        # Mylar's bookkeeping is wedged. Recover with a folder-based
        # manual post-process:
        #   curl 'http://localhost:8090/post_process?nzb_name=Manual+Run&nzb_folder=/downloads/complete/comics/<folder>'
        # then `podman restart mylar3` to flush the in-memory CDH list.
        #
        # `Status='Snatched'` is the authoritative "awaiting
        # download/import" state (the `snatched` table accumulates stale
        # rows and isn't reliable on its own); we join to `snatched` only
        # for the per-issue snatch timestamp (DateAdded, stored in local
        # time — both sides of the subtraction are interpreted as UTC by
        # strftime so the tz offset cancels and the age is true).
        #
        # Annuals live in a SEPARATE `annuals` table, not `issues` — a
        # stuck annual (e.g. a mis-matched grab that filed the wrong
        # issue number) never appears in `issues` and so would silently
        # escape a `issues`-only count. Both gauges therefore union the
        # two tables (annuals filtered by `NOT Deleted` — soft-deleted
        # rows aren't real stucks). Recovering an annuals-table stuck is
        # different from the runbook above: `/failed_handling` aborts on
        # annuals ("issuenzb not found … sandwich was not defined"), and
        # for a mis-matched grab it would wrongly blacklist the good
        # release it actually fetched — reset it with
        #   curl -sG http://localhost:8090/markissues --data-urlencode action=Retry --data-urlencode 'issueids[]=<IssueID>'
        # (annuals-aware; sets Wanted + re-searches, no blacklist).
        #
        # The >6h threshold lives in the MylarSnatchedStuck rule above.
        services.mylar3-snatched-metrics = {
          description = "publish mylar3 stuck-Snatched metrics to node_exporter textfile collector";
          serviceConfig = {
            Type = "oneshot";
            User = "root";
            Environment = [
              "DB=${dbPath}"
              "OUT=${textfileDir}/mylar3.prom"
              "PATH=${
                pkgs.lib.makeBinPath [
                  pkgs.coreutils
                  pkgs.sqlite
                ]
              }"
            ];
          };
          script = builtins.readFile ./_mylar3/snatched-metrics.sh;
        };

        timers.mylar3-snatched-metrics = {
          description = "Periodic mylar3 stuck-Snatched metrics refresh";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "3m";
            OnUnitActiveSec = "5m";
            AccuracySec = "30s";
          };
        };

        # Mylar metatags every grab (enable_meta): comictagger rewrites
        # the .cbz into a fresh file via Python's tempfile.mkstemp, which
        # hardcodes mode 0600 and ignores umask. So every imported comic
        # lands -rw------- owned by server-${env}, readable only by that
        # user — anything browsing the NFS share as another account (SMB,
        # other tooling) is locked out. Mylar's own enable_perm chmod is
        # capped at chmod_file=0660 (no other-read), fires unreliably over
        # NFS from inside the container, and only touches new grabs.
        #
        # Instead: a host-side sweep running as the file owner
        # (server-${env}; root is squashed on the NAS and can't chmod
        # these) that ensures a+r on files / a+rx on dirs. The `! -perm`
        # predicates skip anything already correct, so steady-state runs
        # only stat the tree and chmod the handful of new imports.
        services.mylar3-comics-perms = {
          description = "ensure comics under ${comicsDir} stay world-readable";
          serviceConfig = {
            Type = "oneshot";
            User = serverUser;
            Group = "servers";
            Environment = [
              "DIR=${comicsDir}"
              "PATH=${
                pkgs.lib.makeBinPath [
                  pkgs.coreutils
                  pkgs.findutils
                ]
              }"
            ];
          };
          script = ''
            set -eu
            [ -d "$DIR" ] || exit 0
            find "$DIR" -type d ! -perm -0555 -exec chmod a+rx {} + || true
            find "$DIR" -type f ! -perm -0444 -exec chmod a+r {} + || true
          '';
        };

        timers.mylar3-comics-perms = {
          description = "Periodic comics world-readable sweep";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "5m";
            OnUnitActiveSec = "15m";
            AccuracySec = "1m";
          };
        };
      };

      virtualisation.oci-containers.containers.mylar3 = {
        # lscr.io is a pull alias for ghcr.io/linuxserver/* and serves no tag
        # list, so Renovate looks the image up on ghcr.io (#1156).
        # renovate: datasource=docker depName=ghcr.io/linuxserver/mylar3
        image = "lscr.io/linuxserver/mylar3:0.11.0";
        volumes = [
          "/var/lib/containers/mylar3:/config"
          "/mnt/content/Comics:/comics"
          "/mnt/content/Downloads:/downloads"
        ];
      };
    };
}
