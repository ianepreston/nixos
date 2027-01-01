# Synthetic compositions for the recovery manifest's state references, its
# restore invariant and the `myAppState.<name>.backup` policy
# (modules/system/recovery.nix, modules/system/app-state.nix,
# modules/system/sqlite-quiesce.nix).
#
# The real modules are evaluated with stub options for the rest of NixOS, so
# the cases run on every system. Each case lists the manifest paths/swaps or
# restic paths/excludes it must render, or the complete set of recovery and
# backup-policy assertion messages it must fail with. A failing case with
# recovery entries must also refuse to evaluate its manifest (`nix eval` of
# the manifest skips system assertions) unless `manifestEvaluates` says the
# failure touches no referenced state.
#
# `deleteModel` replays `restic restore --delete` over a live tree, with
# everything the exclusion lines reach missing from the snapshot. It models
# restic itself, so an empty include list restores the whole snapshot: the
# case the manifest (invariant 2) and the template's `restic_restore` both
# refuse. The jellyfin- and paperless-shaped cases use it to show the
# excluded live artwork survives a subset restore and the paperless index is
# removed only where the policy acknowledges it.
{ inputs, lib }:
let
  stubs =
    let
      inherit (lib) mkOption types;
      list = mkOption {
        type = types.listOf types.str;
        default = [ ];
      };
    in
    {
      options = {
        assertions = mkOption {
          type = types.listOf types.unspecified;
          default = [ ];
        };
        warnings = list;
        preservation = {
          enable = mkOption {
            type = types.bool;
            default = false;
          };
          preserveAt = mkOption {
            type = types.attrsOf (
              types.submodule {
                options.directories = mkOption {
                  type = types.listOf (types.attrsOf types.str);
                  default = [ ];
                };
              }
            );
            default = { };
          };
        };
        services.restic.backups.server = {
          paths = list;
          exclude = list;
        };
        systemd.services = mkOption {
          type = types.attrsOf types.unspecified;
          default = { };
        };
        systemd.tmpfiles.rules = list;
        myContainerApp = mkOption {
          type = types.attrsOf (types.submodule { options.stateDirs = list; });
          default = { };
        };
      };
    };

  evaluate =
    pkgs: module:
    (lib.evalModules {
      modules = [
        inputs.self.modules.nixos.recovery
        inputs.self.modules.nixos.app-state
        inputs.self.modules.nixos.mySqliteQuiesce
        stubs
        { _module.args.pkgs = pkgs; }
        module
      ];
    }).config;

  # One volume entry per name, each with its own order.
  entry = order: name: attrs: {
    myRecovery.apps.${name} = {
      kind = "volume";
      inherit order;
      units = [ "${name}.service" ];
    }
    // attrs;
  };
  native = name: {
    kind = "native";
    inherit name;
  };
  container = name: {
    kind = "container";
    inherit name;
  };

  resticPaths = import ../../system/_app-state/restic-paths.nix { inherit lib; };
  # Live files a restore of `restored` with `--delete` removes, from a
  # snapshot of `live` that lacks every file an exclusion reaches: under a
  # restored path the snapshot wins (so excluded files go), elsewhere the
  # live tree is untouched. No `--include` at all restores everything.
  deleteModel =
    {
      live,
      excluded,
      restored,
    }:
    let
      # The same line split and canonical form recovery.nix requires.
      lines = lib.concatMap resticPaths.excludeLines excluded;
      bad = lib.filter (l: resticPaths.lineProblem l != null) lines;
      snapshot =
        if bad != [ ] then
          throw "deleteModel: non-canonical exclusion lines ${builtins.toJSON bad}"
        else
          lib.filter (f: !lib.any (e: (resticPaths.reach e f).covers) lines) live;
      isRestored = f: restored == [ ] || lib.any (resticPaths.within f) restored;
      after = lib.filter (f: !isRestored f) live ++ lib.filter isRestored snapshot;
    in
    lib.subtractLists after live;

  at = name: "myRecovery.apps.${name}";
  literalMsg =
    name: r:
    "${at name}: restore path `${r}` must be an absolute, normalized literal path of printable ASCII (no non-ASCII bytes, trailing `/`, `.`, `..`, whitespace or restic pattern syntax such as `*`, `?`, `[`, `\\` or `$`).";
  outsideMsg =
    name: r:
    "${at name}: restore path `${r}` is not inside any restic backup path, so no snapshot holds it.";
  coversMsg =
    name: e: r:
    "${at name}: restic exclusion `${e}` may match restore path `${r}` or an ancestor, so the snapshot lacks data restic's `--delete` would remove from the live tree.";
  underMsg =
    name: e: r:
    "${at name}: restic exclusion `${e}` may match below restore path `${r}`, so restic's `--delete` would remove that live data on restore. Declare it in the owning `myAppState.<name>.backup` policy, with `restoreSubset` (restore around it) or `restoreDeletesExcluded`.";
  emptyVolumeMsg =
    name:
    "${at name}: a volume entry must restore at least one path; with no `--include`, `restic restore --delete` restores the whole snapshot. Reference its state in `stateRefs` or list `paths`.";
  lineMsg =
    l: reason:
    "myRecovery: restic exclusion line `${l}` ${reason}; recovery can only check exclusions restic reads verbatim, so write it as one canonical line of printable ASCII (no `$`, `.` or `..` components, `//`, trailing `/`, surrounding whitespace, control or non-ASCII characters, or comments).";
  dotReason = "has a `.` or `..` component, which restic cleans away";
  dollarReason = "contains `$`, which restic expands from the environment";
  spaceReason = "has leading or trailing whitespace, which restic's exclude-file reader trims";
  controlReason = "contains a byte outside printable ASCII (a control character, Unicode whitespace or any other non-ASCII character)";
  # Code points restic's strings.TrimSpace strips or that hide in a path,
  # built from JSON escapes so the source stays ASCII.
  u = hex: builtins.fromJSON ''"\u${hex}"'';
  nonAscii = {
    nbsp = u "00a0";
    nel = u "0085";
    thinSpace = u "2009";
    ideographicSpace = u "3000";
    zeroWidthSpace = u "200b";
    bom = u "feff";
  };
  # Each placed where it is hardest to see: trailing, or leading for the BOM.
  nonAsciiPlacements = with nonAscii; [
    (x: x + nbsp)
    (x: x + nel)
    (x: x + thinSpace)
    (x: x + ideographicSpace)
    (x: x + zeroWidthSpace)
    (x: bom + x)
  ];
  # server-backups.nix's shared container cache globs.
  containerCacheGlobs = [
    "/var/lib/containers/*/cache"
    "/var/lib/containers/*/Cache"
    "/var/lib/containers/*/tmp"
  ];
  exactlyOneMsg =
    name:
    "myAppState.${name}.backup: `exclude` needs exactly one of `restoreSubset` (restore around the excluded data) or `restoreDeletesExcluded = true` (a whole restore removes it).";
  restic = paths: { services.restic.backups.server.paths = paths; };

  jellyfinLive = map (f: "/var/lib/jellyfin/${f}") [
    "data/jellyfin.db"
    "config/system.xml"
    "plugins/p.dll"
    "root/default/x"
    "metadata/library/ab/poster.jpg"
    "metadata/People/A/headshot.jpg"
    "log/log.txt"
  ];
  paperlessLive = map (f: "/var/lib/paperless-ngx/${f}") [
    "media/documents/originals/0001.pdf"
    "hf_cache/model.bin"
    "llm_index/index.db"
  ];
in
{
  inherit evaluate deleteModel;

  # The model itself, against the template's semantics.
  modelCases = {
    subset-keeps-unrestored-files = {
      args = {
        live = jellyfinLive;
        excluded = [ "/var/lib/jellyfin/metadata" ];
        restored = [ "/var/lib/jellyfin/data" ];
      };
      deletes = [ ];
    };
    multi-line-element-excludes-each-line = {
      args = {
        live = jellyfinLive;
        excluded = [ "/elsewhere\n/var/lib/jellyfin/metadata\r\n" ];
        restored = [ "/var/lib/jellyfin" ];
      };
      deletes = [
        "/var/lib/jellyfin/metadata/library/ab/poster.jpg"
        "/var/lib/jellyfin/metadata/People/A/headshot.jpg"
      ];
    };
    empty-include-restores-whole-snapshot = {
      args = {
        live = jellyfinLive;
        excluded = [ "/var/lib/jellyfin/metadata" ];
        restored = [ ];
      };
      deletes = [
        "/var/lib/jellyfin/metadata/library/ab/poster.jpg"
        "/var/lib/jellyfin/metadata/People/A/headshot.jpg"
      ];
    };
    glob-exclusion-is-missing-from-snapshot = {
      args = {
        live = jellyfinLive;
        excluded = [ "/var/lib/*/metadata" ];
        restored = [ "/var/lib/jellyfin" ];
      };
      deletes = [
        "/var/lib/jellyfin/metadata/library/ab/poster.jpg"
        "/var/lib/jellyfin/metadata/People/A/headshot.jpg"
      ];
    };
  };

  cases = {
    native-whole-state = {
      module = {
        myAppState.app.stateDir = "/srv/app";
      }
      // entry 10 "app" { stateRefs = [ (native "app") ]; };
      paths.app = [ "/srv/app" ];
    };

    container-minimal-roots = {
      module = {
        myContainerApp = {
          ct.stateDirs = [
            "/c/ct"
            "/c/ct/config"
            "/c/ct/cache"
          ];
          two.stateDirs = [
            "/c/two/a"
            "/c/two/b"
            "/c/two/a/x"
            "/c/two/b"
          ];
        };
        # oci-containers.nix's restic contribution, not loaded here.
        services.restic.backups.server.paths = [
          "/c/ct"
          "/c/two/a"
          "/c/two/b"
        ];
      }
      // lib.recursiveUpdate (entry 10 "ct" { stateRefs = [ (container "ct") ]; }) (
        entry 20 "two" { stateRefs = [ (container "two") ]; }
      );
      paths = {
        ct = [ "/c/ct" ];
        two = [
          "/c/two/a"
          "/c/two/b"
        ];
      };
    };

    database-only-empty-state = {
      module =
        restic [ "/var/backup/postgresql" ]
        // entry 10 "db" {
          kind = "postgres";
          database = "db";
          stateRefs = [ ];
        };
      paths.db = [ ];
    };

    mariadb-with-container-state = {
      module =
        lib.recursiveUpdate
          {
            myContainerApp.hortusfox.stateDirs = [
              "/var/lib/containers/hortusfox"
              "/var/lib/containers/hortusfox/public/img"
            ];
            services.restic.backups.server.paths = [
              "/var/backup/mysql"
              "/var/lib/containers/hortusfox"
            ];
          }
          (
            entry 155 "hortusfox" {
              kind = "mariadb";
              database = "hortusfox";
              stateRefs = [ (container "hortusfox") ];
            }
          );
      paths.hortusfox = [ "/var/lib/containers/hortusfox" ];
    };

    mariadb-database-only-empty-state = {
      module =
        restic [ "/var/backup/mysql" ]
        // entry 10 "db" {
          kind = "mariadb";
          database = "db";
          stateRefs = [ ];
        };
      paths.db = [ ];
    };

    sqlite-staging-from-quiesce = {
      module = {
        myAppState.sq.stateDir = "/srv/sq";
        mySqliteQuiesce.apps.sq.databases = [
          "/srv/sq/a.db"
          "/srv/sq/profiles/*/b.db"
        ];
      }
      // entry 10 "sq" {
        kind = "sqlite";
        stateRefs = [ (native "sq") ];
        sqliteOwner = "sq";
      };
      paths.sq = [
        "/srv/sq"
        "/var/backup/sqlite/sq"
      ];
      swaps.sq = [
        {
          live = "/srv/sq/a.db";
          staged = "/var/backup/sqlite/sq/a.db";
          owner = "sq";
        }
        {
          live = "/srv/sq/profiles/*/b.db";
          staged = "/var/backup/sqlite/sq/b.db";
          owner = "sq";
        }
      ];
    };

    explicit-extra-path-follows-derived = {
      module = {
        myAppState.app.stateDir = "/srv/app";
      }
      // restic [ "/srv/extra" ]
      // entry 10 "app" {
        stateRefs = [ (native "app") ];
        paths = [ "/srv/extra" ];
      };
      paths.app = [
        "/srv/app"
        "/srv/extra"
      ];
    };

    preserve-only-state-stays-out = {
      module = {
        myAppState = {
          app.stateDir = "/srv/app";
          cache = {
            stateDir = "/srv/cache";
            backup = false;
          };
        };
      };
      resticPaths = [ "/srv/app" ];
      resticExclude = [ ];
    };

    jellyfin-subset-keeps-excluded-artwork = {
      module = {
        myAppState.jellyfin = {
          stateDir = "/var/lib/jellyfin";
          backup = {
            exclude = [ "metadata" ];
            restoreSubset = [
              "data"
              "config"
              "plugins"
              "root"
            ];
          };
        };
      }
      // entry 80 "jellyfin" { stateRefs = [ (native "jellyfin") ]; };
      paths.jellyfin = [
        "/var/lib/jellyfin/data"
        "/var/lib/jellyfin/config"
        "/var/lib/jellyfin/plugins"
        "/var/lib/jellyfin/root"
      ];
      resticExclude = [ "/var/lib/jellyfin/metadata" ];
      live = jellyfinLive;
      deletes = [ ];
    };

    paperless-whole-restore-removes-index = {
      module = {
        myAppState.paperless-ngx = {
          stateDir = "/var/lib/paperless-ngx";
          backup = {
            exclude = [ "llm_index" ];
            restoreDeletesExcluded = true;
          };
        };
      }
      // restic [ "/var/backup/postgresql" ]
      // entry 180 "paperless-ngx" {
        kind = "postgres";
        database = "paperless_ngx";
        stateRefs = [ (native "paperless-ngx") ];
      };
      paths.paperless-ngx = [ "/var/lib/paperless-ngx" ];
      resticExclude = [ "/var/lib/paperless-ngx/llm_index" ];
      live = paperlessLive;
      deletes = [ "/var/lib/paperless-ngx/llm_index/index.db" ];
    };

    unresolved-references-fail = {
      module = entry 10 "app" {
        stateRefs = [
          (native "ghost")
          (container "phantom")
        ];
      };
      fail = [
        "myRecovery.apps.app.stateRefs: `container:phantom` names no myContainerApp.phantom declaration on this host."
        "myRecovery.apps.app.stateRefs: `native:ghost` names no myAppState.ghost declaration on this host."
        (emptyVolumeMsg "app")
      ];
    };

    unbacked-state-references-fail = {
      module = {
        myAppState.cache = {
          stateDir = "/srv/cache";
          backup = false;
        };
        myContainerApp.empty.stateDirs = [ ];
      }
      // entry 10 "app" {
        stateRefs = [
          (native "cache")
          (container "empty")
        ];
      };
      fail = [
        "myRecovery.apps.app.stateRefs: myAppState.cache is not backed up (`backup.enable = false`), so there is nothing to restore from it."
        "myRecovery.apps.app.stateRefs: myContainerApp.empty is not backed up (no `stateDirs`), so there is nothing to restore from it."
        (outsideMsg "app" "/srv/cache")
      ];
    };

    ambiguous-references-fail = {
      module = {
        myAppState.app.stateDir = "/srv/app";
      }
      // lib.recursiveUpdate (entry 10 "app" {
        stateRefs = [
          (native "app")
          (native "app")
        ];
      }) (entry 20 "other" { stateRefs = [ (native "app") ]; });
      fail = [
        "myRecovery.apps.app.stateRefs: each state declaration may be referenced once."
        "myRecovery.apps: `native:app` is restored by more than one entry (app, other); reference it from one."
      ];
    };

    explicit-paths-duplicating-derived-fail = {
      module = {
        myAppState.app.stateDir = "/srv/app";
      }
      // entry 10 "app" {
        stateRefs = [ (native "app") ];
        paths = [
          "/srv/app"
          "/srv/app/sub"
        ];
      };
      fail = [
        "myRecovery.apps.app.paths: `/srv/app` duplicates `/srv/app`, which `stateRefs` already restores; drop it from `paths` (to restore part of a state directory, set the owner's `backup.restoreSubset`)."
        "myRecovery.apps.app.paths: `/srv/app/sub` duplicates `/srv/app`, which `stateRefs` already restores; drop it from `paths` (to restore part of a state directory, set the owner's `backup.restoreSubset`)."
      ];
    };

    explicit-paths-of-unreferenced-state-fail = {
      module = {
        myAppState.app.stateDir = "/srv/app";
        myContainerApp.ct.stateDirs = [
          "/c/ct"
          "/c/ct/config"
        ];
        services.restic.backups.server.paths = [
          "/c/ct"
          "/var/backup/sqlite"
          "/srv/dup"
        ];
      }
      // entry 10 "app" {
        stateRefs = [ ];
        paths = [
          "/srv/app"
          "/c/ct/config"
          "/var/backup/sqlite/app"
          "/srv/trailing/"
          "/srv/dup"
          "/srv/dup"
        ];
      };
      fail = [
        "myRecovery.apps.app.paths: `/c/ct/config` is state owned by myContainerApp.ct; reference it with `stateRefs = [ { kind = \"container\"; name = \"ct\"; } ]` instead of listing it."
        "myRecovery.apps.app.paths: `/srv/app` is state owned by myAppState.app; reference it with `stateRefs = [ { kind = \"native\"; name = \"app\"; } ]` instead of listing it."
        (literalMsg "app" "/srv/trailing/")
        "myRecovery.apps.app.paths: `/var/backup/sqlite/app` is SQLite staging, which comes from `mySqliteQuiesce.apps.<name>` with `kind = \"sqlite\"`; drop it from `paths`."
        "myRecovery.apps.app.paths: entries must be distinct."
      ];
    };

    hand-written-exclude-under-restored-path-fails = {
      module = {
        myAppState.app.stateDir = "/srv/app";
        services.restic.backups.server.exclude = [
          "/srv/app/cache"
          "/srv/*/tmp"
        ];
      }
      // entry 10 "app" { stateRefs = [ (native "app") ]; };
      fail = [
        (underMsg "app" "/srv/app/cache" "/srv/app")
        (underMsg "app" "/srv/*/tmp" "/srv/app")
      ];
    };

    # B1: an empty volume restore would include, and `--delete` across,
    # the whole snapshot.
    empty-volume-restore-fails = {
      module = entry 10 "app" { stateRefs = [ ]; };
      fail = [ (emptyVolumeMsg "app") ];
    };

    # B2: pattern syntax on every restore-path surface.
    pattern-restore-paths-fail = {
      module = {
        myAppState.st.stateDir = "/srv/st?";
        myContainerApp.ct.stateDirs = [ "/c/ct*" ];
        services.restic.backups.server.paths = [
          "/c"
          "/srv"
        ];
      }
      // entry 10 "app" {
        stateRefs = [
          (native "st")
          (container "ct")
        ];
        paths = [
          "/srv/app*"
          "/srv/[ab]"
          "/srv/x\\y"
          "/srv/$HOME"
          "/srv/a b"
        ];
      };
      fail = map (literalMsg "app") [
        "/srv/st?"
        "/c/ct*"
        "/srv/app*"
        "/srv/[ab]"
        "/srv/x\\y"
        "/srv/$HOME"
        "/srv/a b"
      ];
    };

    # B2: glob and relative exclusions are matched, not skipped.
    pattern-exclusions-reaching-restore-fail = {
      module = {
        myAppState.app.stateDir = "/srv/app";
        services.restic.backups.server.exclude = [
          "/srv/ap?"
          "/srv/**"
          "cache"
          "/srv/app/[c]ache"
          "/srv/app/$X"
        ];
      }
      // entry 10 "app" { stateRefs = [ (native "app") ]; };
      fail = [
        (coversMsg "app" "/srv/ap?" "/srv/app")
        (coversMsg "app" "/srv/**" "/srv/app")
        (underMsg "app" "/srv/**" "/srv/app")
        (coversMsg "app" "cache" "/srv/app")
        (underMsg "app" "cache" "/srv/app")
        (underMsg "app" "/srv/app/[c]ache" "/srv/app")
        (lineMsg "/srv/app/$X" dollarReason)
      ];
    };

    pattern-exclusions-elsewhere-pass = {
      module = {
        myAppState.app.stateDir = "/srv/app";
        services.restic.backups.server.exclude = [
          "/other/*/cache"
          "/srv/apps/*"
          "!/srv/app/keep"
        ];
      }
      // entry 10 "app" { stateRefs = [ (native "app") ]; };
      paths.app = [ "/srv/app" ];
    };

    # The shared container cache globs, acknowledged by their owner.
    acknowledged-container-cache-globs-pass = {
      module = lib.recursiveUpdate {
        myContainerApp.ct.stateDirs = [ "/c/ct" ];
        myRecovery.deletableExcludes = [ "/c/*/cache" ];
        services.restic.backups.server = {
          paths = [ "/c/ct" ];
          exclude = [ "/c/*/cache" ];
        };
      } (entry 10 "ct" { stateRefs = [ (container "ct") ]; });
      paths.ct = [ "/c/ct" ];
    };

    unacknowledged-container-cache-glob-fails = {
      module = {
        myContainerApp.ct.stateDirs = [ "/c/ct" ];
        services.restic.backups.server = {
          paths = [ "/c/ct" ];
          exclude = [ "/c/*/cache" ];
        };
      }
      // entry 10 "ct" { stateRefs = [ (container "ct") ]; };
      fail = [ (underMsg "ct" "/c/*/cache" "/c/ct") ];
    };

    # An acknowledgement never covers an exclusion of the restore path
    # itself or of an ancestor.
    acknowledged-ancestor-exclusion-still-fails = {
      module = lib.recursiveUpdate {
        myContainerApp.ct.stateDirs = [ "/c/ct" ];
        myRecovery.deletableExcludes = [ "/c/*" ];
        services.restic.backups.server = {
          paths = [ "/c/ct" ];
          exclude = [ "/c/*" ];
        };
      } (entry 10 "ct" { stateRefs = [ (container "ct") ]; });
      fail = [ (coversMsg "ct" "/c/*" "/c/ct") ];
    };

    # B3: a referenced state's failing policy blocks the manifest, even
    # where no recovery assertion fails.
    referenced-policy-conflict-refuses-manifest = {
      module = {
        myAppState.app = {
          stateDir = "/srv/app";
          backup = {
            exclude = [ "cache" ];
            restoreSubset = [ "data" ];
            restoreDeletesExcluded = true;
          };
        };
      }
      // entry 10 "app" { stateRefs = [ (native "app") ]; };
      fail = [ (exactlyOneMsg "app") ];
    };

    referenced-policy-overlap-refuses-manifest = {
      module = {
        myAppState.app = {
          stateDir = "/srv/app";
          backup = {
            exclude = [ "cache" ];
            restoreSubset = [ "cache" ];
            restoreDeletesExcluded = true;
          };
        };
      }
      // entry 10 "app" { stateRefs = [ (native "app") ]; };
      fail = [
        (exactlyOneMsg "app")
        "myAppState.app.backup.restoreSubset: `cache` overlaps excluded `cache`; restic's `--delete` would remove the live excluded data."
        (coversMsg "app" "/srv/app/cache" "/srv/app/cache")
      ];
    };

    unreferenced-policy-failure-keeps-manifest = {
      module = {
        myAppState = {
          app.stateDir = "/srv/app";
          other = {
            stateDir = "/srv/other";
            backup.exclude = [ "cache" ];
          };
        };
      }
      // entry 10 "app" { stateRefs = [ (native "app") ]; };
      fail = [ (exactlyOneMsg "other") ];
      manifestEvaluates = true;
    };

    # B4: exclusions of a restore path or its ancestors, from any source.
    ancestor-exclusion-of-subset-fails = {
      module = {
        myAppState.app = {
          stateDir = "/srv/app";
          backup.restoreSubset = [ "data" ];
        };
        services.restic.backups.server.exclude = [ "/srv/app" ];
      }
      // entry 10 "app" { stateRefs = [ (native "app") ]; };
      fail = [ (coversMsg "app" "/srv/app" "/srv/app/data") ];
    };

    other-policy-excluding-restore-path-fails = {
      module = {
        myAppState = {
          parent = {
            stateDir = "/srv";
            backup = {
              exclude = [ "app" ];
              restoreDeletesExcluded = true;
            };
          };
          app = {
            stateDir = "/srv/app";
            backup.restoreSubset = [ "data" ];
          };
        };
      }
      // entry 10 "app" { stateRefs = [ (native "app") ]; };
      fail = [ (coversMsg "app" "/srv/app" "/srv/app/data") ];
    };

    sqlite-staging-exclusions-fail = {
      module = {
        myAppState.sq.stateDir = "/srv/sq";
        mySqliteQuiesce.apps.sq.databases = [ "/srv/sq/a.db" ];
        services.restic.backups.server.exclude = [
          "/var/backup/sqlite/sq"
          "/var/backup/sqlite"
          "/var/backup/sqlite/sq/a.db"
        ];
      }
      // entry 10 "sq" {
        kind = "sqlite";
        stateRefs = [ (native "sq") ];
      };
      fail = [
        (coversMsg "sq" "/var/backup/sqlite/sq" "/var/backup/sqlite/sq")
        (coversMsg "sq" "/var/backup/sqlite" "/var/backup/sqlite/sq")
        (underMsg "sq" "/var/backup/sqlite/sq/a.db" "/var/backup/sqlite/sq")
      ];
    };

    postgres-dump-exclusion-fails = {
      module = {
        services.restic.backups.server = {
          paths = [ "/var/backup/postgresql" ];
          exclude = [ "/var/backup/postgresql" ];
        };
      }
      // entry 10 "db" {
        kind = "postgres";
        database = "db";
        stateRefs = [ ];
      };
      fail = [ (coversMsg "db" "/var/backup/postgresql" "/var/backup/postgresql") ];
    };

    mariadb-dump-exclusion-fails = {
      module = {
        services.restic.backups.server = {
          paths = [ "/var/backup/mysql" ];
          exclude = [ "/var/backup/mysql" ];
        };
      }
      // entry 10 "db" {
        kind = "mariadb";
        database = "db";
        stateRefs = [ ];
      };
      fail = [ (coversMsg "db" "/var/backup/mysql" "/var/backup/mysql") ];
    };

    mariadb-missing-database-fails = {
      module =
        restic [ "/var/backup/mysql" ]
        // entry 10 "db" {
          kind = "mariadb";
          stateRefs = [ ];
        };
      fail = [
        "myRecovery.apps.db: postgres and mariadb entries require `database` and only those entries may set it; sqlite entries require a matching mySqliteQuiesce.apps.db declaration."
      ];
    };

    restore-path-outside-backup-fails = {
      module = entry 10 "app" {
        stateRefs = [ ];
        paths = [ "/srv/extra" ];
      };
      fail = [ (outsideMsg "app" "/srv/extra") ];
    };

    # Exclusion lines restic would not read verbatim (trimmed, expanded,
    # cleaned, comments, control characters) fail, negated ones included.
    noncanonical-exclusion-lines-fail = {
      module = {
        myAppState.app.stateDir = "/srv/app";
        services.restic.backups.server.exclude = [
          "/srv/./app/cache"
          "/srv/other/../app/cache"
          "/$STATE/cache"
          "/srv/$RESTIC_OPTIONAL_PREFIX/app"
          " /srv/app/cache"
          "/srv/app/cache "
          "\t/srv/app"
          "/srv/a\rpp"
          "#/srv/app"
          "//srv/app"
          "/srv/app/"
          "!"
          "! /srv/app"
          "!/srv/./app"
        ];
      }
      // entry 10 "app" { stateRefs = [ (native "app") ]; };
      fail = [
        (lineMsg "/srv/./app/cache" dotReason)
        (lineMsg "/srv/other/../app/cache" dotReason)
        (lineMsg "/$STATE/cache" dollarReason)
        (lineMsg "/srv/$RESTIC_OPTIONAL_PREFIX/app" dollarReason)
        (lineMsg " /srv/app/cache" spaceReason)
        (lineMsg "/srv/app/cache " spaceReason)
        (lineMsg "\t/srv/app" controlReason)
        (lineMsg "/srv/a\rpp" controlReason)
        (lineMsg "#/srv/app" "is a comment line in restic's exclude file")
        (lineMsg "//srv/app" "contains `//`, which restic cleans away")
        (lineMsg "/srv/app/" "ends in `/`, which restic cleans away")
        (lineMsg "!" "negates nothing usable")
        (lineMsg "! /srv/app" "negates nothing usable")
        (lineMsg "!/srv/./app" dotReason)
      ];
    };

    # Each line of a multi-line element is its own exclusion, after a
    # negation and across CRLF line endings too.
    multi-line-exclusion-elements-split = {
      module = {
        myAppState.app.stateDir = "/srv/app";
        services.restic.backups.server.exclude = [
          "/elsewhere/path\n/srv/app/a"
          "!/elsewhere/keep\n/srv/app/b"
          "/elsewhere/crlf\r\n/srv/app/c\r\n"
        ];
      }
      // entry 10 "app" { stateRefs = [ (native "app") ]; };
      fail = [
        (underMsg "app" "/srv/app/a" "/srv/app")
        (underMsg "app" "/srv/app/b" "/srv/app")
        (underMsg "app" "/srv/app/c" "/srv/app")
      ];
    };

    canonical-negations-and-lines-elsewhere-pass = {
      module = {
        myAppState.app.stateDir = "/srv/app";
        services.restic.backups.server.exclude = [
          "!/srv/app/keep"
          "/elsewhere/one\n!/srv/app/keep2\r\n/elsewhere/two"
        ];
      }
      // entry 10 "app" { stateRefs = [ (native "app") ]; };
      paths.app = [ "/srv/app" ];
    };

    # Every current host's exclusion list (hpp-1, amos1 and tests-server
    # render the same five lines), with the shapes that restore beside it.
    current-host-exclusions-pass = {
      module =
        lib.recursiveUpdate
          {
            myAppState = {
              jellyfin = {
                stateDir = "/var/lib/jellyfin";
                backup = {
                  exclude = [ "metadata" ];
                  restoreSubset = [
                    "data"
                    "config"
                    "plugins"
                    "root"
                  ];
                };
              };
              paperless-ngx = {
                stateDir = "/var/lib/paperless-ngx";
                backup = {
                  exclude = [ "llm_index" ];
                  restoreDeletesExcluded = true;
                };
              };
            };
            myContainerApp.ct.stateDirs = [
              "/var/lib/containers/ct"
              "/var/lib/containers/ct/cache"
            ];
            myRecovery.deletableExcludes = containerCacheGlobs;
            services.restic.backups.server = {
              paths = [
                "/var/backup/postgresql"
                "/var/lib/containers/ct"
              ];
              exclude = containerCacheGlobs;
            };
          }
          (
            lib.foldl lib.recursiveUpdate { } [
              (entry 10 "jellyfin" { stateRefs = [ (native "jellyfin") ]; })
              (entry 20 "paperless-ngx" {
                kind = "postgres";
                database = "paperless_ngx";
                stateRefs = [ (native "paperless-ngx") ];
              })
              (entry 30 "ct" { stateRefs = [ (container "ct") ]; })
            ]
          );
      resticExclude = containerCacheGlobs ++ [
        "/var/lib/jellyfin/metadata"
        "/var/lib/paperless-ngx/llm_index"
      ];
      paths = {
        jellyfin = [
          "/var/lib/jellyfin/data"
          "/var/lib/jellyfin/config"
          "/var/lib/jellyfin/plugins"
          "/var/lib/jellyfin/root"
        ];
        paperless-ngx = [ "/var/lib/paperless-ngx" ];
        ct = [ "/var/lib/containers/ct" ];
      };
    };

    # Non-ASCII bytes on every surface: an exclusion line, a restore path
    # from state, from a container and listed explicitly. restic would trim
    # the Unicode spaces (Go's strings.TrimSpace), so none may pass.
    non-ascii-exclusion-lines-fail = {
      module = {
        myAppState.app.stateDir = "/srv/app";
        services.restic.backups.server.exclude = map (f: f "/srv/app/data") nonAsciiPlacements;
      }
      // entry 10 "app" { stateRefs = [ (native "app") ]; };
      fail = map (f: lineMsg (f "/srv/app/data") controlReason) nonAsciiPlacements;
    };

    non-ascii-restore-paths-fail = {
      module = {
        myAppState.st.stateDir = "/srv/st" + nonAscii.nbsp;
        myContainerApp.ct.stateDirs = [ (nonAscii.bom + "/c/ct") ];
        services.restic.backups.server.paths = [
          "/c"
          "/srv"
        ];
      }
      // entry 10 "app" {
        stateRefs = [
          (native "st")
          (container "ct")
        ];
        paths = [ ("/srv/x" + nonAscii.zeroWidthSpace) ];
      };
      fail = map (literalMsg "app") [
        ("/srv/st" + nonAscii.nbsp)
        (nonAscii.bom + "/c/ct")
        ("/srv/x" + nonAscii.zeroWidthSpace)
      ];
    };

    backup-policy-ambiguities-fail = {
      module.myAppState = {
        undecided = {
          stateDir = "/srv/undecided";
          backup.exclude = [ "cache" ];
        };
        both = {
          stateDir = "/srv/both";
          backup = {
            exclude = [ "cache" ];
            restoreSubset = [ "data" ];
            restoreDeletesExcluded = true;
          };
        };
        overlap = {
          stateDir = "/srv/overlap";
          backup = {
            exclude = [
              "data/cache"
              "data/cache"
            ];
            restoreSubset = [
              "data"
              "config"
              "config"
            ];
          };
        };
        nothing-to-acknowledge = {
          stateDir = "/srv/nothing";
          backup.restoreDeletesExcluded = true;
        };
        disabled = {
          stateDir = "/srv/disabled";
          backup = {
            enable = false;
            restoreSubset = [ "data" ];
          };
        };
      };
      fail = [
        "myAppState.both.backup: `exclude` needs exactly one of `restoreSubset` (restore around the excluded data) or `restoreDeletesExcluded = true` (a whole restore removes it)."
        "myAppState.disabled.backup: `exclude`, `restoreSubset` and `restoreDeletesExcluded` describe backed-up state; drop them or set `enable = true`."
        "myAppState.nothing-to-acknowledge.backup: `restoreDeletesExcluded` acknowledges `exclude` entries, and there are none."
        "myAppState.overlap.backup.exclude: entries must be distinct."
        "myAppState.overlap.backup.restoreSubset: `data` overlaps excluded `data/cache`; restic's `--delete` would remove the live excluded data."
        "myAppState.overlap.backup.restoreSubset: `data` overlaps excluded `data/cache`; restic's `--delete` would remove the live excluded data."
        "myAppState.overlap.backup.restoreSubset: entries must be distinct."
        "myAppState.undecided.backup: `exclude` needs exactly one of `restoreSubset` (restore around the excluded data) or `restoreDeletesExcluded = true` (a whole restore removes it)."
      ];
    };
  };

  # Subpaths the policy type rejects outright.
  badSubpaths = [
    "/abs"
    "../up"
    "a/./b"
    "trailing/"
    ""
    "metadata*"
    "a?b"
    "[ab]"
    "x\\y"
    "$HOME"
    "!neg"
    "a b"
    "trail "
    "nl\nx"
    "tab\tx"
    "**"
  ]
  # The reviewer's `data<U+00A0>` and every other non-ASCII placement.
  ++ map (f: f "data") nonAsciiPlacements;
}
