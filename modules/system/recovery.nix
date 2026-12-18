# Recovery manifest - app-owned metadata for the operator recovery dispatcher.
#
# scripts/recovery.sh (behind `task recovery:*`) and its target side
# scripts/_recovery/remote.sh own the restore mechanics: stopping units,
# restic, postgres replay, SQLite replacement, and health polling. App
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

      within = a: b: a == b || lib.hasPrefix "${b}/" a;
      overlaps = a: b: within a b || within b a;
      isGlob = p: builtins.match ".*[*?[].*" p != null;
      isAbsolute =
        p:
        builtins.match "(/[^/]+)+" p != null && !lib.any (c: c == "." || c == "..") (lib.splitString "/" p);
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
      literalExcludes = lib.filter (e: !isGlob e) (config.services.restic.backups.server.exclude or [ ]);

      appProblems =
        name: app:
        let
          at = "myRecovery.apps.${name}";
          derived = derivedPaths app;
          refNames = map refName app.stateRefs;
          acknowledged = lib.concatMap (r: r.deletesExcluded) (resolved app);
          restored = derived ++ app.paths;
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
        ++ map (
          p: "${at}.paths: `${p}` must be an absolute, normalized path (no trailing `/`, `.` or `..`)."
        ) (lib.filter (p: !isAbsolute p) app.paths)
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
        ++ lib.concatMap (
          e:
          map (
            p:
            "${at}: restic excludes `${e}`, under restored path `${p}`, so restic's `--delete` would remove that live data on restore. Declare the exclusion in the owner's `myAppState.<name>.backup` policy, with `restoreSubset` or `restoreDeletesExcluded`."
          ) (lib.filter (within e) restored)
        ) (lib.subtractLists acknowledged literalExcludes);

      manifest = lib.mapAttrs (name: app: {
        inherit (app)
          database
          health
          kind
          order
          units
          ;
        paths =
          derivedPaths app ++ app.paths ++ lib.optional (app.kind == "sqlite") sqliteApps.${name}.stagingDir;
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
        lib.mapAttrsToList (name: app: {
          assertion =
            (app.kind == "postgres") == (app.database != null)
            && (app.kind != "sqlite" || builtins.hasAttr name sqliteApps);
          message = ''
            myRecovery.apps.${name}: postgres entries require `database` and
            only postgres entries may set it; sqlite entries require a
            matching mySqliteQuiesce.apps.${name} declaration.
          '';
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
      failed = lib.filter (a: !a.assertion) recoveryAssertions;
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
                  description = "Postgres database replayed by the postgres template.";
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
          if failed == [ ] then
            manifest
          else
            throw (lib.concatMapStringsSep "\n" (a: lib.trim a.message) failed);

        assertions = recoveryAssertions;
      };
    };
}
