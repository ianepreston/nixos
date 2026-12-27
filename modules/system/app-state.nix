# App state - single source of truth for server-owned on-disk state
# and its backup policy.
#
# Persistent server-app state needs a preservation entry (to survive the
# impermanence rollback), a restic path, and coverage by the
# `expectedPreservedDirs` guard in modules/profiles/server-apps.nix.
# `myAppState.<app>` is the one declaration all three derive from: this
# module renders the preservation entry and, unless opted out, the restic
# path; the profile derives its guard from `config.myAppState`. Adding
# owned state is one `myAppState.<name>` block in its module and no
# profile edit. Don't hand-write those paths separately: a missed
# preservation entry silently wipes state on the next reboot (#136).
# Its `backup` policy also renders the per-app restic excludes and owns the
# restore subset that `myRecovery.apps.<app>.stateRefs` reads
# (modules/system/recovery.nix).
#
# That guard can only see state somebody declared. `myAppStateAudit`
# (below) is the independent check (#1024): on a preservation host it
# reads every enabled unit's systemd `StateDirectory=` and fails eval when
# one is not under a preserved directory, unless the owner declared an
# exemption beside the service. The path rules live in
# _app-state/state-directory-audit.nix.
_: {
  flake.modules.nixos.app-state =
    { config, lib, ... }:
    let
      apps = lib.attrValues config.myAppState;
      # Test `backup.enable` first: the restic module reads these paths to
      # define systemd.services, so forcing an `enable` gate that itself
      # reads systemd.services recurses. The short-circuit is what lets
      # `backup = false` entries use such a gate.
      enabledApps = lib.filter (a: a.enable) apps;
      backupApps = lib.filter (a: a.backup.enable && a.enable) apps;

      resticPaths = import ./_app-state/restic-paths.nix { inherit lib; };
      overlaps = a: b: resticPaths.within a b || resticPaths.within b a;
      subpath = lib.types.addCheck lib.types.str resticPaths.isLiteralSubpath // {
        description = "relative literal subpath (no leading or trailing `/`, `.`, `..`, leading `!`, whitespace or restic pattern syntax)";
      };

      backupPolicy = lib.types.submodule {
        options = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Whether to include this state in the server's restic backup.
              Set false for data that must survive a reboot but is
              intentionally not restorable, such as incomplete downloads,
              derived metrics, or re-downloadable caches. Recovery refuses
              to reference state that is not backed up.
            '';
          };
          exclude = lib.mkOption {
            type = lib.types.listOf subpath;
            default = [ ];
            description = ''
              Subpaths of `stateDir` left out of the restic backup, rendered
              into `services.restic.backups.server.exclude`. Recovery
              restores with restic's `--delete`, which removes live files
              under a restored path that the snapshot lacks, so a non-empty
              list must also say how recovery treats the excluded live data:
              either `restoreSubset` (restore around it) or
              `restoreDeletesExcluded` (a whole restore removes it).
              Restore safety is never inferred from the exclusions alone.
            '';
          };
          restoreSubset = lib.mkOption {
            type = lib.types.nullOr (lib.types.nonEmptyListOf subpath);
            default = null;
            description = ''
              Subpaths of `stateDir` recovery restores instead of the whole
              directory, in restore order. None may overlap an `exclude`
              entry, since `--delete` under it would remove the excluded
              live data.
            '';
          };
          restoreDeletesExcluded = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Acknowledge that recovery restores the whole `stateDir` and
              so removes the live `exclude`d subpaths, for data the app
              rebuilds after a restore (paperless' re-embedded index).
            '';
          };
        };
      };
      # Every way a policy can be malformed or ambiguous, as messages.
      # Published per entry as `backupProblems`, so recovery refuses to
      # render a manifest from state whose policy fails.
      policyProblems =
        name: a:
        let
          b = a.backup;
          at = "myAppState.${name}.backup";
        in
        lib.optional
          (!b.enable && (b.exclude != [ ] || b.restoreSubset != null || b.restoreDeletesExcluded))
          "${at}: `exclude`, `restoreSubset` and `restoreDeletesExcluded` describe backed-up state; drop them or set `enable = true`."
        ++
          lib.optional
            (b.enable && b.exclude != [ ] && (b.restoreSubset == null) == !b.restoreDeletesExcluded)
            "${at}: `exclude` needs exactly one of `restoreSubset` (restore around the excluded data) or `restoreDeletesExcluded = true` (a whole restore removes it)."
        ++ lib.optional (
          b.exclude == [ ] && b.restoreDeletesExcluded
        ) "${at}: `restoreDeletesExcluded` acknowledges `exclude` entries, and there are none."
        ++ lib.optional (
          lib.length b.exclude != lib.length (lib.unique b.exclude)
        ) "${at}.exclude: entries must be distinct."
        ++ lib.optional (
          b.restoreSubset != null && lib.length b.restoreSubset != lib.length (lib.unique b.restoreSubset)
        ) "${at}.restoreSubset: entries must be distinct."
        ++ lib.concatMap (
          s:
          map (
            e:
            "${at}.restoreSubset: `${s}` overlaps excluded `${e}`; restic's `--delete` would remove the live excluded data."
          ) (lib.filter (overlaps s) b.exclude)
        ) (if b.restoreSubset == null then [ ] else b.restoreSubset);

      stateDirectoryAudit = import ./_app-state/state-directory-audit.nix { inherit lib; };
      audit = stateDirectoryAudit.audit {
        inherit (config.systemd) services;
        inherit (config.myAppStateAudit) exemptions;
        # What preservation actually preserves, gathered the way its own
        # getAllDirectories does (top-level plus per-user directories).
        # `_intermediate` entries only create a parent on both volumes and
        # preserve nothing, so they cover nothing.
        preservedDirs = lib.concatMap (
          root:
          map (d: d.directory) (
            lib.filter (d: d.how != "_intermediate") (
              (root.directories or [ ]) ++ lib.concatMap (u: u.directories) (lib.attrValues (root.users or { }))
            )
          )
        ) (lib.attrValues config.preservation.preserveAt);
      };
      # Every audit failure is one `  <unit>: ...` line, so a message names
      # each offending unit and directory or value exactly.
      lines = f: ds: lib.concatMapStringsSep "\n" (d: "  ${f d}") ds;
      blankReasons = lib.attrNames (
        lib.filterAttrs (_: e: lib.trim e.reason == "") config.myAppStateAudit.exemptions
      );
      pendingWithoutIssue = lib.attrNames (
        lib.filterAttrs (
          _: e: e.disposition == "pending" && e.issue == null
        ) config.myAppStateAudit.exemptions
      );
      owned = owners: lib.concatMapStringsSep ", " (o: "exemptions.${o}") owners;
      issueRef = e: if e.issue == null then "no linked issue" else "issue #${toString e.issue}";
    in
    {
      options.myAppState = lib.mkOption {
        default = { };
        description = ''
          Server-owned on-disk state. Keyed by owner name; each entry is
          the single source of truth for that owner's persisted state
          directory, deriving the impermanence preservation entry and,
          by default, the restic backup path.
        '';
        type = lib.types.attrsOf (
          lib.types.submodule (
            { config, name, ... }:
            {
              options = {
                enable = lib.mkOption {
                  type = lib.types.bool;
                  default = true;
                  description = ''
                    Whether this state declaration is active on this host.
                    Set false from the owning module when the module can
                    remain imported while its unit is disabled, so the
                    preservation entry and restic path drop with the unit.

                    Backed-up state (the default) must gate on a value that
                    does not read `systemd.services`, for example
                    `config.services.<app>.enable`: the restic units are
                    defined from this option, so reading any unit here is
                    infinite recursion. Only state with `backup = false` may
                    gate on the evaluated unit,
                    `config.systemd.services.<unit>.enable or false`.
                  '';
                };
                dynamicUser = lib.mkOption {
                  type = lib.types.bool;
                  default = false;
                  description = ''
                    The owning service uses systemd `DynamicUser=` with a
                    `StateDirectory=` under /var/lib/private. systemd keeps
                    such a directory on disk as nobody:nogroup, with the
                    unit's `StateDirectoryMode=` (default 0755), and id-maps
                    it to the service's transient UID at start, so the
                    preservation entry must assert that same owner and
                    mode. Leaving the preservation default (root) in place
                    means every `systemd-tmpfiles-resetup` run on a switch
                    hands the top-level directory back to root under the
                    running service, which then cannot write to it (or,
                    at 0700, even traverse it) until restarted (#949).

                    Setting this changes the `user`/`group` defaults to
                    nobody/nogroup (overriding either is an eval error)
                    and the `mode` default to 0755. Set `mode` to match
                    the unit's `StateDirectoryMode=` when upstream
                    changes it, or the two fight over the mode instead.
                  '';
                };
                stateDir = lib.mkOption {
                  type = lib.types.str;
                  description = ''
                    The app's persisted state directory (e.g.
                    "/var/lib/radarr"). For DynamicUser services whose
                    real storage lives under /var/lib/private/<app>, use
                    that private path — it is what actually needs
                    preserving and backing up.
                  '';
                };
                user = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = if config.dynamicUser then "nobody" else null;
                  defaultText = lib.literalExpression ''if dynamicUser then "nobody" else null'';
                  description = ''
                    Owner of the preserved directory. Null omits the field
                    from the preservation entry, so preservation's default
                    (root) applies. Not suitable for DynamicUser services:
                    preservation renders that default into a tmpfiles `d`
                    rule, which re-asserts it on an existing directory. Use
                    `dynamicUser` for those.
                  '';
                };
                group = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = if config.dynamicUser then "nogroup" else "servers";
                  defaultText = lib.literalExpression ''if dynamicUser then "nogroup" else "servers"'';
                  description = ''
                    Group of the preserved directory. Defaults to the
                    shared `servers` group used by NFS-aligned apps; set to
                    the app's own group for apps that run as a per-package
                    user, or null to omit (root).
                  '';
                };
                mode = lib.mkOption {
                  type = lib.types.str;
                  default = if config.dynamicUser then "0755" else "0700";
                  defaultText = lib.literalExpression ''if dynamicUser then "0755" else "0700"'';
                  description = "Mode of the preserved directory.";
                };
                backup = lib.mkOption {
                  type = lib.types.coercedTo lib.types.bool (enable: { inherit enable; }) backupPolicy;
                  default = { };
                  example = lib.literalExpression ''
                    {
                      exclude = [ "metadata" ];
                      restoreSubset = [ "data" "config" ];
                    }
                  '';
                  description = ''
                    Backup and restore policy for this state. The one owner
                    of what restic leaves out of `stateDir` and of what
                    recovery restores from it. A boolean sets `enable` alone,
                    so `backup = false` keeps preserve-only state out of
                    restic and out of recovery.
                  '';
                };
                backupProblems = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = policyProblems name config;
                  readOnly = true;
                  internal = true;
                  description = "Assertion messages for a malformed or ambiguous `backup` policy; empty when valid.";
                };
              };
            }
          )
        );
      };

      options.myAppStateAudit.exemptions = lib.mkOption {
        default = { };
        description = ''
          Owner-local exemptions from the `StateDirectory=` coverage audit,
          keyed by owner name and declared beside the service they cover.
          The audit runs on every host with preservation enabled; a unit's
          state directory that no preserved directory covers fails eval
          unless an entry here names that unit and directory. A `pending`
          entry is time-boxed audit debt: its owner key names the accountable
          module beside the service (no personal data), `issue` links the
          decision, and `reason` states the review deadline or exit condition.
        '';
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              unit = lib.mkOption {
                type = lib.types.str;
                example = "homepage-dashboard.service";
                description = "The systemd unit, with its `.service` suffix.";
              };
              directories = lib.mkOption {
                type = lib.types.nonEmptyListOf lib.types.str;
                example = [ "/var/lib/private/homepage-dashboard" ];
                description = ''
                  Normalized absolute state directories of `unit`, as the
                  audit names them: /var/lib/<dir>, or
                  /var/lib/private/<dir> for a DynamicUser unit.
                '';
              };
              disposition = lib.mkOption {
                type = lib.types.enum [
                  "disposable"
                  "pending"
                ];
                description = ''
                  `disposable`: the owner decided the state may be lost on
                  every reboot; `reason` says why. `pending`: time-boxed audit
                  debt for a known uncovered directory whose preserve-or-discard
                  decision is open. It requires a linked `issue`, passes eval
                  only with one, and emits a warning on every build naming the
                  issue and reason. Never use `pending` as an enduring
                  exemption.
                '';
              };
              issue = lib.mkOption {
                type = lib.types.nullOr lib.types.ints.positive;
                default = null;
                description = ''
                  GitHub issue number tracking a `pending` exemption's
                  preserve-or-discard decision. Required when
                  `disposition = "pending"`; optional for `disposable`, whose
                  `reason` is the durable decision.
                '';
              };
              reason = lib.mkOption {
                type = lib.types.str;
                description = ''
                  Why the state may be lost (`disposable`), or the review
                  deadline and exit condition for the pending decision. Must
                  not be empty.
                '';
              };
            };
          }
        );
      };

      config = lib.mkMerge [
        {
          # A DynamicUser entry must render the owner systemd leaves on disk,
          # or tmpfiles and systemd fight over the top-level directory (see
          # the `dynamicUser` description).
          assertions =
            lib.concatLists (
              lib.mapAttrsToList (
                _: a:
                map (message: {
                  assertion = false;
                  inherit message;
                }) a.backupProblems
              ) config.myAppState
            )
            ++ lib.mapAttrsToList (name: a: {
              assertion = !a.dynamicUser || (a.user == "nobody" && a.group == "nogroup");
              message = ''
                myAppState.${name}: dynamicUser = true requires user/group to
                stay at nobody/nogroup (got ${toString a.user}/${toString a.group}).
              '';
            }) config.myAppState
            # Catch the same mistake from any preservation entry, not only
            # myAppState ones: everything under /var/lib/private is a
            # DynamicUser StateDirectory, and preservation's root default
            # breaks it the same way (#949).
            ++
              map
                (d: {
                  assertion = d.user == "nobody" && d.group == "nogroup";
                  message = ''
                    preservation entry ${d.directory} is a DynamicUser state
                    directory but renders ${d.user}:${d.group}; declare it via
                    `myAppState.<app>.dynamicUser = true` (#949).
                  '';
                })
                (
                  lib.filter (d: lib.hasPrefix "/var/lib/private/" d.directory) (
                    config.preservation.preserveAt."/persist".directories or [ ]
                  )
                );

          # Preservation entry per app. user/group are omitted when null so
          # the effective attrs match a hand-written entry that leaves them
          # to preservation's defaults (root).
          preservation.preserveAt."/persist".directories = map (
            a:
            {
              directory = a.stateDir;
              inherit (a) mode;
            }
            // lib.optionalAttrs (a.user != null) { inherit (a) user; }
            // lib.optionalAttrs (a.group != null) { inherit (a) group; }
          ) enabledApps;

          # Backup and preservation share the same state directory;
          # preserve-only entries stay out of restic.
          services.restic.backups.server = {
            paths = map (a: a.stateDir) backupApps;
            # After the default-priority definitions so server-backups.nix's
            # cross-app container globs keep their place at the head of the
            # rendered exclude file.
            exclude = lib.mkAfter (
              lib.concatMap (a: map (e: "${a.stateDir}/${e}") a.backup.exclude) backupApps
            );
          };
        }

        {
          # StateDirectory coverage audit (#1024). Validation only: nothing
          # here adds a preservation entry or a restic path.
          assertions = lib.optionals config.preservation.enable [
            {
              assertion = audit.uncovered == [ ];
              message = ''
                myAppStateAudit: these systemd StateDirectory paths are not
                under any preserved directory, so impermanence wipes them on
                every reboot:

                ${lines (d: "${d.unit}: ${d.directory}") audit.uncovered}

                Declare `myAppState.<app>` in the owning module to preserve
                (and by default back up) the state, or, beside the service,
                a `myAppStateAudit.exemptions.<owner>` entry with a reason
                (and a linked `issue` when `disposition = "pending"`).
                See docs/agents/app-state.md.
              '';
            }
            {
              assertion = audit.invalid == [ ];
              message = ''
                myAppStateAudit: these unit settings cannot be audited, so
                their state cannot be shown to be preserved; write them in
                the plain form systemd documents:

                ${lines (d: "${d.unit}: ${d.option} value `${d.value}` (${d.why})") audit.invalid}
              '';
            }
            {
              assertion = audit.stale == [ ];
              message = ''
                myAppStateAudit: these exemptions name a unit/directory that
                is not an uncovered StateDirectory on this host (renamed,
                removed, already preserved, or not normalized); drop or fix
                them:

                ${lines (d: "${d.unit}: ${d.directory} (${owned [ d.owner ]})") audit.stale}
              '';
            }
            {
              assertion = audit.conflicts == [ ];
              message = ''
                myAppStateAudit: more than one exemption claims the same
                unit and directory; keep one, beside the service's owner:

                ${lines (d: "${d.unit}: ${d.directory} (${owned d.owners})") audit.conflicts}
              '';
            }
            {
              assertion = blankReasons == [ ];
              message = ''
                myAppStateAudit: these exemptions have an empty `reason`;
                say why the state may be lost, or for pending the review
                deadline and exit condition:

                ${lines (o: owned [ o ]) blankReasons}
              '';
            }
            {
              assertion = pendingWithoutIssue == [ ];
              message = ''
                myAppStateAudit: these `pending` exemptions have no linked
                `issue`; pending is time-boxed audit debt and needs the
                GitHub issue number tracking its preserve-or-discard decision:

                ${lines (o: "${owned [ o ]}: pending requires `issue`") pendingWithoutIssue}
              '';
            }
          ];

          warnings = lib.optionals config.preservation.enable (
            map (
              d:
              "myAppStateAudit: ${d.unit} state ${d.directory} is not preserved and awaits an owner decision (${owned [ d.owner ]}, ${issueRef d.exemption}): ${d.exemption.reason}"
            ) (lib.filter (d: d.exemption.disposition == "pending") audit.exempted)
          );
        }
      ];
    };
}
