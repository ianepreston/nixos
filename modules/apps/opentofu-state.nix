# OpenTofu state backend (`pg`) on the shared native Postgres.
#
# No service is deployed here: `tofu` runs on an operator workstation and
# connects to its project's database over the LAN subnet. Each entry in
# `myTofuState.projects` expands to a `myPostgresApp.tofu-<project>` entry
# (database and role `tofu_<project>`, passwords shared from nix-secrets'
# `sops/server-shared.yaml`, remote access from `192.168.10.0/24`) and a
# matching `myRecovery.apps.tofu-<project>` entry.
#
# List order defines catastrophic-restore order (`310 + index`). Adding a
# project is one list entry; see docs/runbooks/backup-restore.md for
# restoring one database.
{ inputs, ... }:
{
  flake.modules.nixos.opentofu-state =
    {
      config,
      lib,
      ...
    }:
    let
      cfg = config.myTofuState;
      projectName = "[A-Za-z0-9_-]+";
    in
    {
      options.myTofuState.projects = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [
          "authentik"
          "k8s"
          "lakehouse-storage"
        ];
        description = ''
          OpenTofu projects that get a state database and owner role
          `tofu_<project>` on the shared PostgreSQL instance, a
          database- and role-scoped `pg_hba` line plus firewall accept for
          the LAN subnet, and a recovery entry. Order defines
          catastrophic-restore order (`310 + index`). Names must match
          `[A-Za-z0-9_-]+` and be unique.
        '';
      };

      config = {
        assertions =
          lib.concatMap (
            project:
            lib.optional (builtins.match projectName project == null) {
              assertion = false;
              message = "myTofuState.projects: `${project}` is not a valid project name (letters, digits, `_` and `-` only); it becomes part of a sops key, database/role name and attribute name.";
            }
          ) cfg.projects
          ++
            lib.mapAttrsToList
              (project: _: {
                assertion = false;
                message = "myTofuState.projects: `${project}` is listed more than once; each project needs its own database and recovery entry.";
              })
              (
                lib.filterAttrs (_: entries: lib.length entries > 1) (lib.groupBy (project: project) cfg.projects)
              );

        myPostgresApp = lib.listToAttrs (
          lib.imap0 (
            _: project:
            lib.nameValuePair "tofu-${project}" {
              consumerService = [ "multi-user.target" ];
              remoteSources = [ "192.168.10.0/24" ];
              sopsFile = "${inputs.nix-secrets}/sops/server-shared.yaml";
            }
          ) cfg.projects
        );

        myRecovery.apps = lib.listToAttrs (
          lib.imap0 (
            i: project:
            lib.nameValuePair "tofu-${project}" {
              kind = "postgres";
              order = 310 + i;
              units = [ ];
              stateRefs = [ ];
              database = config.myPostgresApp."tofu-${project}".connection.database;
            }
          ) cfg.projects
        );
      };
    };
}
