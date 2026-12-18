# Synthetic compositions for the recovery manifest's state references and
# the `myAppState.<name>.backup` policy (modules/system/recovery.nix,
# modules/system/app-state.nix, modules/system/sqlite-quiesce.nix).
#
# The real modules are evaluated with stub options for the rest of NixOS, so
# the cases run on every system. Each case lists the manifest paths/swaps or
# restic paths/excludes it must render, or the complete set of recovery and
# backup-policy assertion messages it must fail with (a failing case's
# manifest must also refuse to evaluate, since `nix eval` of the manifest
# skips system assertions).
#
# `deleteModel` replays `restic restore --delete` for the restored paths over
# a live tree, with the backup's exclusions missing from the snapshot. The
# jellyfin- and paperless-shaped cases use it to show the excluded live
# artwork survives a subset restore and the paperless index is removed only
# where the policy acknowledges it.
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

  within = a: b: a == b || lib.hasPrefix "${b}/" a;
  # Live files left after restoring `restored` with `--delete` from a
  # snapshot of `live` that lacks everything under `excluded`: under a
  # restored path the snapshot wins (so excluded files go), elsewhere the
  # live tree is untouched. Returns the live files the restore removes.
  deleteModel =
    {
      live,
      excluded,
      restored,
    }:
    let
      snapshot = lib.filter (f: !lib.any (within f) excluded) live;
      after =
        lib.filter (f: !lib.any (within f) restored) live
        ++ lib.filter (f: lib.any (within f) restored) snapshot;
    in
    lib.subtractLists after live;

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
      module = entry 10 "db" {
        kind = "postgres";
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
        "myRecovery.apps.app.paths: `/srv/trailing/` must be an absolute, normalized path (no trailing `/`, `.` or `..`)."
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
        "myRecovery.apps.app: restic excludes `/srv/app/cache`, under restored path `/srv/app`, so restic's `--delete` would remove that live data on restore. Declare the exclusion in the owner's `myAppState.<name>.backup` policy, with `restoreSubset` or `restoreDeletesExcluded`."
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
  ];
}
