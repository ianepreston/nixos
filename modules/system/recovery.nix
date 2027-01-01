# Recovery manifest - app-owned metadata for the operator recovery dispatcher.
#
# scripts/recovery.sh (behind `task recovery:*`) and its target side
# scripts/_recovery/remote.sh own the restore mechanics: stopping units,
# restic, postgres/mariadb replay, SQLite replacement, and health polling. App
# modules own the facts those mechanics need, declared beside the service
# so no second, hand-synchronized inventory can drift.
#
# Restore paths come from the state owners rather than a parallel list:
# `stateRefs` names the `myAppState` (native) or `myContainerApp` (container)
# declaration whose state the entry restores, and that declaration's backup
# policy decides whether the whole directory or a subset is restored. SQLite
# staging comes from `mySqliteQuiesce`. `paths` is only for data no state
# declaration owns.
_: {
  flake.modules.nixos.recovery =
    {
      config,
      lib,
      ...
    }:
    let
      inherit (config.myRecovery) apps;
      sqliteApps = config.mySqliteQuiesce.apps;
      # Hosts without the container platform declare no container state.
      containerApps = config.myContainerApp or { };
      orders = map (app: app.order) (lib.attrValues apps);

      resticPaths = import ./_app-state/restic-paths.nix { inherit lib; };
      inherit (resticPaths) within;
      overlaps = a: b: within a b || within b a;
      # restore_pg and restore_mariadb in scripts/_recovery/remote.sh always
      # include the services.postgresqlBackup / services.mysqlBackup dump
      # directories.
      pgDumpDir = "/var/backup/postgresql";
      mysqlDumpDir = "/var/backup/mysql";
      backupPaths = config.services.restic.backups.server.paths or [ ];
      # E: the lines restic reads from the exclude list, split as its
      # exclude-file reader splits them; only canonical ones are matched
      # (non-canonical ones fail invariant 0).
      excludeLines = lib.unique (
        lib.concatMap resticPaths.excludeLines (config.services.restic.backups.server.exclude or [ ])
      );
      badExcludeLines = lib.filter (l: resticPaths.lineProblem l != null) excludeLines;
      canonicalExcludes = lib.filter (l: resticPaths.lineProblem l == null) excludeLines;
      refName = ref: "${ref.kind}:${ref.name}";
      ownerOf = ref: "${if ref.kind == "native" then "myAppState" else "myContainerApp"}.${ref.name}";

      # A container lists a parent and its children so tmpfiles creates the
      # whole tree; the children are redundant as restore roots, the same
      # minimal set oci-containers.nix gives restic.
      minimalRoots =
        dirs:
        let
          ds = lib.unique dirs;
        in
        lib.filter (d: !lib.any (other: other != d && within d other) ds) ds;

      # What a reference restores, or null when it names no declaration.
      resolve =
        ref:
        if ref.kind == "native" then
          let
            st = config.myAppState.${ref.name} or null;
          in
          if st == null then
            null
          else
            {
              backedUp = st.backup.enable;
              paths =
                if st.backup.restoreSubset == null then
                  [ st.stateDir ]
                else
                  map (sub: "${st.stateDir}/${sub}") st.backup.restoreSubset;
              # Exclusions a whole restore is declared to remove.
              deletesExcluded = lib.optionals st.backup.restoreDeletesExcluded (
                map (e: "${st.stateDir}/${e}") st.backup.exclude
              );
            }
        else
          let
            ct = containerApps.${ref.name} or null;
          in
          if ct == null then
            null
          else
            {
              backedUp = ct.stateDirs != [ ];
              paths = minimalRoots ct.stateDirs;
              deletesExcluded = [ ];
            };
      resolved = app: lib.filter (r: r != null) (map resolve app.stateRefs);
      derivedPaths = app: lib.concatMap (r: r.paths) (resolved app);

      # Every declared state root, so an explicit path that belongs to a
      # state owner is pointed at the reference to use instead.
      stateRoots =
        lib.mapAttrsToList (n: st: {
          ref = {
            kind = "native";
            name = n;
          };
          root = st.stateDir;
        }) config.myAppState
        ++ lib.concatLists (
          lib.mapAttrsToList (
            n: ct:
            map (root: {
              ref = {
                kind = "container";
                name = n;
              };
              inherit root;
            }) (minimalRoots ct.stateDirs)
          ) containerApps
        );
      # Everything `restic restore --delete` includes for an entry, in the
      # order the manifest lists it (postgres' dump directory is prepended
      # by the template, not the manifest).
      manifestPaths =
        name: app:
        derivedPaths app ++ app.paths ++ lib.optional (app.kind == "sqlite") sqliteApps.${name}.stagingDir;
      restoreSet =
        name: app:
        lib.optional (app.kind == "postgres") pgDumpDir
        ++ lib.optional (app.kind == "mariadb") mysqlDumpDir
        ++ manifestPaths name app;

      # Restore invariant, checked per entry against its complete restore
      # set R (`restoreSet`: derived state paths with any restoreSubset, the
      # explicit `paths`, the SQLite staging directory, the postgres or
      # mariadb dump directory) and the complete exclusion set E (every line of
      # `services.restic.backups.server.exclude`: policy excludes, the shared
      # container globs, anything hand-written, each element split into the
      # lines restic reads):
      #   0. every line of E is one restic uses verbatim (`lineProblem`:
      #      printable ASCII bytes only, and no `$`, `.`/`..`, `//`, trailing
      #      `/`, surrounding space or comment), so the matcher sees what
      #      restic matches;
      #      checked once for the host in `recoveryAssertions`;
      #   1. every path in R is an absolute literal path (printable ASCII
      #      only; no restic pattern syntax, whitespace, `.` or `..`) inside a
      #      restic backup path, so
      #      its `--include` selects exactly that data and the snapshot has it;
      #   2. a volume entry's R is non-empty: with no `--include` the
      #      template restores, and `--delete`s, the whole snapshot;
      #   3. no exclusion in E may match a path in R or one of its ancestors,
      #      since the snapshot then lacks data `--delete` removes live;
      #   4. an exclusion in E that may match below a path in R is allowed
      #      only when its owner declared that a restore removes it: the
      #      referenced state's `restoreDeletesExcluded` exclusions, or
      #      `myRecovery.deletableExcludes`;
      #   5. the manifest refuses to evaluate while any recovery assertion or
      #      any backup-policy assertion of a referenced state fails
      #      (`manifestFailures`).
      # Exclusion matching is conservative (restic-paths.nix): any pattern
      # syntax in a component matches every name.
      appProblems =
        name: app:
        let
          at = "myRecovery.apps.${name}";
          derived = derivedPaths app;
          refNames = map refName app.stateRefs;
          restored = restoreSet name app;
          acknowledged = lib.concatMap resticPaths.excludeLines (
            lib.concatMap (r: r.deletesExcluded) (resolved app) ++ config.myRecovery.deletableExcludes
          );
        in
        lib.concatMap (
          ref:
          let
            r = resolve ref;
          in
          if r == null then
            [ "${at}.stateRefs: `${refName ref}` names no ${ownerOf ref} declaration on this host." ]
          else
            lib.optional (!r.backedUp)
              "${at}.stateRefs: ${ownerOf ref} is not backed up (${
                if ref.kind == "native" then "`backup.enable = false`" else "no `stateDirs`"
              }), so there is nothing to restore from it."
        ) app.stateRefs
        ++ lib.optional (
          lib.length refNames != lib.length (lib.unique refNames)
        ) "${at}.stateRefs: each state declaration may be referenced once."
        ++ lib.optional (
          lib.length app.paths != lib.length (lib.unique app.paths)
        ) "${at}.paths: entries must be distinct."
        ++ lib.concatMap (
          p:
          map (
            d:
            "${at}.paths: `${p}` duplicates `${d}`, which `stateRefs` already restores; drop it from `paths` (to restore part of a state directory, set the owner's `backup.restoreSubset`)."
          ) (lib.filter (overlaps p) derived)
        ) app.paths
        ++ lib.concatMap (
          p:
          map (
            s:
            "${at}.paths: `${p}` is state owned by ${ownerOf s.ref}; reference it with `stateRefs = [ { kind = \"${s.ref.kind}\"; name = \"${s.ref.name}\"; } ]` instead of listing it."
          ) (lib.filter (s: overlaps p s.root) stateRoots)
        ) (lib.filter (p: !lib.any (overlaps p) derived) app.paths)
        ++ map (
          p:
          "${at}.paths: `${p}` is SQLite staging, which comes from `mySqliteQuiesce.apps.<name>` with `kind = \"sqlite\"`; drop it from `paths`."
        ) (lib.filter (p: overlaps p config.mySqliteQuiesce.stagingRoot) app.paths)
        # Invariant 1.
        ++ map (
          r:
          "${at}: restore path `${r}` must be an absolute, normalized literal path of printable ASCII (no non-ASCII bytes, trailing `/`, `.`, `..`, whitespace or restic pattern syntax such as `*`, `?`, `[`, `\\` or `$`)."
        ) (lib.filter (r: !resticPaths.isLiteralPath r) restored)
        ++ map (
          r: "${at}: restore path `${r}` is not inside any restic backup path, so no snapshot holds it."
        ) (lib.filter (r: resticPaths.isLiteralPath r && !lib.any (within r) backupPaths) restored)
        # Invariant 2.
        ++
          lib.optional (app.kind == "volume" && restored == [ ])
            "${at}: a volume entry must restore at least one path; with no `--include`, `restic restore --delete` restores the whole snapshot. Reference its state in `stateRefs` or list `paths`."
        # Invariants 3 and 4.
        ++ lib.concatMap (
          r:
          lib.concatMap (
            e:
            let
              reach = resticPaths.reach e r;
            in
            lib.optional reach.covers "${at}: restic exclusion `${e}` may match restore path `${r}` or an ancestor, so the snapshot lacks data restic's `--delete` would remove from the live tree."
            ++
              lib.optional (reach.under && !lib.elem e acknowledged)
                "${at}: restic exclusion `${e}` may match below restore path `${r}`, so restic's `--delete` would remove that live data on restore. Declare it in the owning `myAppState.<name>.backup` policy, with `restoreSubset` (restore around it) or `restoreDeletesExcluded`."
          ) canonicalExcludes
        ) (lib.filter resticPaths.isLiteralPath restored);

      manifest = lib.mapAttrs (name: app: {
        inherit (app)
          database
          health
          kind
          order
          units
          ;
        paths = manifestPaths name app;
        swaps =
          if app.kind == "sqlite" then
            map (s: s // { owner = app.sqliteOwner; }) sqliteApps.${name}.staged
          else
            [ ];
      }) apps;

      claimants = lib.zipAttrs (
        lib.concatLists (
          lib.mapAttrsToList (name: app: map (ref: { ${refName ref} = name; }) app.stateRefs) apps
        )
      );

      recoveryAssertions =
        # Invariant 0.
        map (l: {
          assertion = false;
          message = "myRecovery: restic exclusion line `${l}` ${resticPaths.lineProblem l}; recovery can only check exclusions restic reads verbatim, so write it as one canonical line of printable ASCII (no `$`, `.` or `..` components, `//`, trailing `/`, surrounding whitespace, control or non-ASCII characters, or comments).";
        }) badExcludeLines
        ++ lib.mapAttrsToList (name: app: {
          assertion =
            let
              databaseKind = app.kind == "postgres" || app.kind == "mariadb";
            in
            databaseKind == (app.database != null)
            && (app.kind != "sqlite" || builtins.hasAttr name sqliteApps);
          message = "myRecovery.apps.${name}: postgres and mariadb entries require `database` and only those entries may set it; sqlite entries require a matching mySqliteQuiesce.apps.${name} declaration.";
        }) apps
        ++ [
          {
            assertion = builtins.length orders == builtins.length (lib.unique orders);
            message = "myRecovery.apps: every app must have a unique catastrophic-restore order.";
          }
        ]
        ++ lib.concatLists (
          lib.mapAttrsToList (
            name: app:
            map (message: {
              assertion = false;
              inherit message;
            }) (appProblems name app)
          ) apps
        )
        ++ lib.mapAttrsToList (ref: users: {
          assertion = false;
          message = "myRecovery.apps: `${ref}` is restored by more than one entry (${lib.concatStringsSep ", " (lib.unique users)}); reference it from one.";
        }) (lib.filterAttrs (_: users: lib.length (lib.unique users) > 1) claimants);
      # Invariant 5: the manifest also refuses while a referenced state's
      # backup policy fails. Those messages are app-state's assertions, so
      # they are not repeated in `assertions` here.
      manifestFailures =
        map (a: lib.trim a.message) (lib.filter (a: !a.assertion) recoveryAssertions)
        ++ lib.unique (
          lib.concatMap (
            app:
            lib.concatMap (ref: (config.myAppState.${ref.name} or { backupProblems = [ ]; }).backupProblems) (
              lib.filter (ref: ref.kind == "native") app.stateRefs
            )
          ) (lib.attrValues apps)
        );
    in
    {
      options.myRecovery = {
        apps = lib.mkOption {
          default = { };
          description = ''
            Recovery metadata contributed by server-app modules. `task
            recovery:app APP=<name>` evaluates the generated manifest and
            passes these values to the existing restore templates.
          '';
          type = lib.types.attrsOf (
            lib.types.submodule {
              options = {
                kind = lib.mkOption {
                  type = lib.types.enum [
                    "volume"
                    "postgres"
                    "mariadb"
                    "sqlite"
                  ];
                  description = "Existing recovery template this app uses.";
                };
                order = lib.mkOption {
                  type = lib.types.int;
                  description = ''
                    Explicit catastrophic-restore ordering. Leave gaps between
                    values so a new dependency can be inserted without
                    renumbering unrelated apps.
                  '';
                };
                units = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  description = "Systemd units stopped and started around the restore.";
                };
                stateRefs = lib.mkOption {
                  type = lib.types.listOf (
                    lib.types.submodule {
                      options = {
                        kind = lib.mkOption {
                          type = lib.types.enum [
                            "native"
                            "container"
                          ];
                          description = "`native` names a `myAppState` entry, `container` a `myContainerApp` one.";
                        };
                        name = lib.mkOption {
                          type = lib.types.str;
                          description = "Name of the referenced state declaration.";
                        };
                      };
                    }
                  );
                  example = lib.literalExpression ''[ { kind = "native"; name = "radarr"; } ]'';
                  description = ''
                    State declarations whose backed-up state this entry
                    restores, in restore order. A native reference restores
                    `myAppState.<name>.stateDir`, or only its
                    `backup.restoreSubset`; a container reference restores
                    the minimal roots of `myContainerApp.<name>.stateDirs`.
                    There is no default, so an entry with no on-disk state
                    (a database-only app) says so with `[ ]`. A reference
                    that names nothing, names state that is not backed up,
                    or is claimed by two entries fails evaluation.
                  '';
                };
                paths = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                  description = ''
                    Extra absolute paths restored after the `stateRefs`
                    ones, for data no state declaration owns. A path that
                    duplicates or overlaps a derived path, any declared
                    state directory, or the SQLite staging root fails
                    evaluation.
                  '';
                };
                database = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Database replayed by the postgres or mariadb template.";
                };
                sqliteOwner = lib.mkOption {
                  type = lib.types.str;
                  default = "@env@";
                  description = ''
                    Owner passed to the SQLite swap template. The default is
                    the target host's server-environment user; services with
                    their own static user override it.
                  '';
                };
                health = lib.mkOption {
                  default = null;
                  description = "Optional loopback HTTP health probe after restoration.";
                  type = lib.types.nullOr (
                    lib.types.submodule {
                      options = {
                        url = lib.mkOption { type = lib.types.str; };
                        expect = lib.mkOption {
                          type = lib.types.str;
                          default = "200";
                        };
                        retries = lib.mkOption {
                          type = lib.types.int;
                          default = 30;
                        };
                        sleep = lib.mkOption {
                          type = lib.types.int;
                          default = 2;
                        };
                      };
                    }
                  );
                };
              };
            }
          );
        };

        deletableExcludes = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = ''
            restic exclusions (as written in
            `services.restic.backups.server.exclude`) that hold rebuildable
            data a restore may remove: below a restored path, restic's
            `--delete` deletes what the snapshot lacks. Declared by the
            exclusion's owner; any other exclusion that reaches below a
            restored path fails evaluation unless the referenced state's
            `backup.restoreDeletesExcluded` covers it.
          '';
        };

        manifest = lib.mkOption {
          readOnly = true;
          type = lib.types.attrsOf lib.types.anything;
          description = ''
            Machine-readable recovery metadata generated from `apps`, the
            state declarations they reference and the SQLite-quiesce
            declarations. It contains no secrets and is intended for
            `nix eval --json` by taskfiles/recovery.yaml. Evaluating it
            fails with the recovery assertions' messages when any fails,
            since that eval does not run the system's assertions.
          '';
        };
      };

      config = {
        myRecovery.manifest =
          if manifestFailures == [ ] then manifest else throw (lib.concatStringsSep "\n" manifestFailures);

        assertions = recoveryAssertions;
      };
    };
}
