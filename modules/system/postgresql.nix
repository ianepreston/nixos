# Single shared native PostgreSQL instance for server apps.
#
# Two surfaces:
#   * The service itself — `services.postgresql` configured below.
#   * `myPostgresApp.<name> = { ... }` — the app contract. It provisions
#     the app's database and owner role (`ensureDatabases` /
#     `ensureUsers`) and, per entry, only what the entry declares:
#       - `auth = "password"` (the default): a sops secret for the owner
#         role and a oneshot `<name>-db-password.service` that runs
#         `ALTER USER … WITH PASSWORD` on every secret rotation. Apps
#         connecting over TCP (containers on the podman bridge, native
#         apps whose upstream module can't use the socket) need this;
#         `ensureUsers` alone gives a passwordless role.
#       - `auth = "peer"`: nothing beyond the role; the app's OS user
#         *is* the role and connects over the Unix socket.
#       - `extensions`: `<name>-db-extensions.service` runs
#         `CREATE EXTENSION` as the superuser, since untrusted
#         extensions can't be created by the owner role.
#       - `roleAttributes`, `schemas`, `secondaryRoles`:
#         `<name>-db-grants.service` applies them and rotates each
#         secondary role's password on its own secret's rotation.
#       - `remoteSources`: IPv4 CIDRs admitted to the entry's database and
#         role over TCP. Each source gets a `host <db> <role> <source>
#         scram-sha-256` line in `pg_hba.conf` and a matching source-
#         restricted firewall accept on the server port.
#     It publishes `connection`, the read-only fields a consumer needs to
#     reach the database, so apps don't restate hosts, ports or names.
#
# Password-mode apps still wire the password into their own env file
# through `config.sops.placeholder.${config.myPostgresApp.<name>.secretName}`:
# the published record never carries a secret value or a
# password-bearing URL, so neither lands in the store.
#
# Identifiers the provisioning SQL interpolates are validated here, by
# allowlist, so no app module quotes or checks them itself.
#
# Major version is pinned: upgrades are a manual operation
# (`nix-shell -p postgresql_<new>` + `upgrade-pg-cluster`) so we never
# get a silent dump/restore on rebuild.
_: {
  flake.modules.nixos.postgresql =
    {
      config,
      hostSpec,
      lib,
      pkgs,
      ...
    }:
    let
      # The submodule below binds its own `config`.
      hostConfig = config;
      apps = config.myPostgresApp;
      passwordApps = lib.filterAttrs (_: app: app.auth == "password") apps;
      psql = "${config.services.postgresql.package}/bin/psql";
      sourceRules = import ./_firewall/source-rules.nix { inherit lib; };

      # One hba line per entry and declared source, in attribute then list
      # order; firewall accepts are per unique source so two databases sharing
      # a CIDR do not add duplicate rules.
      remoteHbaLines = lib.concatLists (
        lib.mapAttrsToList (
          _: app: map (source: "host  ${app.dbName} ${app.dbName} ${source} scram-sha-256") app.remoteSources
        ) apps
      );
      remoteFirewallSources = lib.unique (lib.concatMap (app: app.remoteSources) (lib.attrValues apps));

      # The server's socket directory: the nixpkgs module's
      # RuntimeDirectory, where `unix_socket_directories` is left.
      socketDirectory = "/run/postgresql";

      # Contributors whose `key` collides with another app's: value → the
      # apps claiming it, for every value claimed more than once.
      shared =
        key:
        lib.filterAttrs (_: owners: lib.length owners > 1) (
          lib.groupBy (name: key apps.${name}) (lib.attrNames apps)
        );
      owner = name: "myPostgresApp.${lib.strings.escapeNixIdentifier name}";
      secondaryOwner = name: role: "${owner name}.secondaryRoles.${lib.strings.escapeNixIdentifier role}";
      # `{ key; who; ... }` claims grouped by key, for every key claimed
      # more than once, in attribute order.
      contested = claims: lib.filterAttrs (_: cs: lib.length cs > 1) (lib.groupBy (c: c.key) claims);

      # The rotation oneshot passes dbName to `ALTER USER` unquoted, so it
      # must be a plain identifier, and PostgreSQL resolves it by folding
      # to lower case and truncating to 63 bytes (NAMEDATALEN - 1). Plain
      # identifiers are ASCII, so bytes and characters coincide.
      plainIdentifier = db: builtins.match "[A-Za-z_][A-Za-z0-9_$]*" db != null;
      identifier = app: builtins.substring 0 63 (lib.toLower app.dbName);

      # Other names the provisioning SQL interpolates. Each allowlist is
      # already PostgreSQL's canonical (folded, untruncated) form, so a
      # name means the same quoted or not and nothing in it can close a
      # quote. Extension names may contain `-` (uuid-ossp) and are
      # double-quoted when they do.
      canonical = re: n: builtins.match re n != null && builtins.stringLength n <= 63;
      canonicalName = canonical "[a-z_][a-z0-9_]*";
      extensionName = canonical "[a-z][a-z0-9_-]*";
      quoteExtension = e: if canonicalName e then e else ''"${e}"'';

      unitName = name: kind: "${name}-db-${kind}.service";
      hasGrants = app: app.roleAttributes.createRole || app.schemas != { } || app.secondaryRoles != { };

      # Every claim on a sops secret and on a role name.
      secretClaims = lib.concatLists (
        lib.mapAttrsToList (
          name: app:
          lib.optional (app.auth == "password" && app.secretName != null) {
            key = app.secretName;
            who = owner name;
          }
          ++ lib.mapAttrsToList (role: secondary: {
            key = secondary.secretName;
            who = secondaryOwner name role;
          }) app.secondaryRoles
        ) apps
      );
      roleClaims = lib.concatLists (
        lib.mapAttrsToList (
          name: app:
          [
            {
              key = identifier app;
              who = "${owner name} (dbName `${app.dbName}`)";
              secondary = false;
            }
          ]
          ++ lib.mapAttrsToList (role: _: {
            key = role;
            who = secondaryOwner name role;
            secondary = true;
          }) app.secondaryRoles
        ) apps
      );

      appAssertions =
        name: app:
        let
          at = owner name;
          fail =
            cond: message:
            lib.optional cond {
              assertion = false;
              inherit message;
            };
        in
        fail (app.auth == "password" && app.secretName == null)
          "${at}.secretName: password authentication needs the owner role's sops secret; leave it at the default or name one."
        ++ fail (
          app.auth == "peer" && app.secretName != null
        ) "${at}.secretName: peer authentication uses no password; leave secretName null."
        ++
          fail (app.auth == "peer" && app.secondaryRoles != { })
            "${at}.secondaryRoles: peer authentication keeps the app passwordless; secondary-role passwords need `auth = \"password\"`."
        ++ lib.concatMap (
          e:
          fail (!extensionName e)
            "${at}.extensions: `${e}` is not a canonical extension name (lower-case letters, digits, `_` and `-`, starting with a letter, at most 63 bytes); it is interpolated into CREATE EXTENSION."
        ) app.extensions
        ++ lib.concatLists (
          lib.mapAttrsToList (
            schema: s:
            fail (!canonicalName schema)
              "${at}.schemas: `${schema}` is not a canonical schema name (lower-case letters, digits and `_`, not starting with a digit, at most 63 bytes); it is interpolated into ALTER SCHEMA unquoted."
            ++
              fail (s.owner != app.dbName)
                "${at}.schemas.${schema}.owner: `${s.owner}` is not this entry's owner role `${app.dbName}`; a schema may only be handed to the app's own role."
          ) app.schemas
        )
        ++ lib.concatMap (
          role:
          fail (!canonicalName role)
            "${at}.secondaryRoles: `${role}` is not a canonical role name (lower-case letters, digits and `_`, not starting with a digit, at most 63 bytes); it is interpolated into the rotation SQL."
        ) (lib.attrNames app.secondaryRoles)
        ++ lib.concatMap (
          source:
          fail (!lib.hasInfix "/" source)
            "${at}.remoteSources: `${source}` has no CIDR prefix; PostgreSQL rejects a bare address in pg_hba.conf. Write a single host as `${source}/32` or a network with a /1-/32 prefix."
        ) app.remoteSources;

      # Shell fragments carry a shellcheck directive for linting as
      # standalone files; the rendered unit script has its own header.
      fragment = file: lib.removePrefix "# shellcheck shell=bash\n" (builtins.readFile file);
      sqlBlock =
        app: statements:
        builtins.replaceStrings
          [ "@psql@" "@dbName@" "@statements@" ]
          [ psql app.dbName (lib.concatStringsSep "\n" statements) ]
          (fragment ./_postgresql/db-sql.sh);
      rotateIfExists =
        role: secondary:
        builtins.replaceStrings
          [ "@psql@" "@secretPath@" "@role@" ]
          [
            psql
            config.sops.secrets.${secondary.secretName}.path
            role
          ]
          (fragment ./_postgresql/db-rotate-if-exists.sh);

      grantStatements =
        app:
        lib.optional app.roleAttributes.createRole "ALTER ROLE ${app.dbName} WITH CREATEROLE;"
        ++ lib.mapAttrsToList (schema: s: "ALTER SCHEMA ${schema} OWNER TO ${s.owner};") app.schemas;
      grantsScript =
        app:
        let
          statements = grantStatements app;
        in
        lib.concatStrings (
          [ "# shellcheck shell=bash\nset -euo pipefail\n" ]
          ++ lib.optionals (statements != [ ]) [
            "\n"
            (sqlBlock app statements)
          ]
          ++ lib.mapAttrsToList (role: secondary: "\n" + rotateIfExists role secondary) app.secondaryRoles
        );
      extensionsScript =
        app:
        "set -euo pipefail\n"
        + sqlBlock app (map (e: "CREATE EXTENSION IF NOT EXISTS ${quoteExtension e};") app.extensions);

      # Ordering every provisioning oneshot shares: the server, the setup
      # unit whose ensure* creates the database and role, then the owner
      # password.
      provisionAfter =
        name: app:
        [
          "postgresql.service"
          "postgresql-setup.service"
        ]
        ++ lib.optional (app.auth == "password") (unitName name "password");
      provisionBase = {
        requires = [ "postgresql.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "postgres";
          Group = "postgres";
        };
      };
    in
    {
      options.myPostgresApp = lib.mkOption {
        default = { };
        description = ''
          Apps that consume the shared native postgres instance. Each entry
          gets its database and owner role, then whatever it declares:
          password or peer authentication, extensions, role attributes,
          schema ownership and secondary-role password rotation. Consumers
          read `connection` for the database, role, host, port, socket and
          readiness units, and list their units in `consumerService` so the
          provisioning oneshots run first.
        '';
        type = lib.types.attrsOf (
          lib.types.submodule (
            { name, config, ... }:
            let
              app = config;
              field =
                type: default: defaultText: description:
                lib.mkOption {
                  inherit type default description;
                  readOnly = true;
                  defaultText = lib.literalMD defaultText;
                };
            in
            {
              options = {
                auth = lib.mkOption {
                  type = lib.types.enum [
                    "password"
                    "peer"
                  ];
                  default = "password";
                  description = ''
                    How the app authenticates. `password`: a sops-managed
                    password on the owner role, rotated by
                    `<name>-db-password.service`, for apps that connect over
                    TCP (`connection.host` natively, `connection.containerHost`
                    from a container). `peer`: no password, secret or
                    rotation unit; the app connects over the Unix socket
                    (`connection.socketDirectory`) as the OS user named
                    `dbName`, which peer authentication maps to the role of
                    the same name, so the service must run as that user.
                  '';
                };
                dbName = lib.mkOption {
                  type = lib.types.str;
                  default = lib.replaceStrings [ "-" ] [ "_" ] name;
                  description = ''
                    Postgres database (and role) name. Defaults to the
                    attribute name with hyphens replaced by underscores
                    (paperless-ngx → paperless_ngx) so the role name is
                    a valid SQL identifier.

                    Must be a plain identifier (letters, digits, `_`
                    and `$`), since the password rotation passes it to
                    `ALTER USER` unquoted. Each app owns its database
                    and role exclusively, compared as PostgreSQL
                    resolves the name: folded to lower case and
                    truncated to 63 bytes. Two entries resolving to one
                    name (`foo-bar` and `foo_bar`, `Foo` and `foo`, or
                    two names sharing their first 63 bytes) fail
                    evaluation. No app shares one. Known limits: the
                    reserved role names `current_user` and `session_user`,
                    and names containing `$`, are not rejected; don't
                    use them.
                  '';
                };
                remoteSources = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                  example = [ "192.0.2.0/24" ];
                  description = ''
                    IPv4 CIDRs (dotted-quad with an explicit `/prefix`,
                    prefix 1-32; write a single host as `/32`, no bare
                    addresses) allowed to connect to this entry's database
                    and role over TCP. Each source renders a
                    `host <db> <role> <source> scram-sha-256` line in
                    `pg_hba.conf` and one source-restricted firewall
                    accept on the server port, shared across entries
                    naming the same source. The database and role are
                    always the entry's `dbName`; a source can never grant
                    another app's database.
                  '';
                };
                consumerService = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                  description = ''
                    Systemd units that consume this role and must wait
                    for the entry's provisioning oneshots (password
                    rotation, extensions, grants) to complete. Each
                    oneshot is wired with `before` and `wantedBy` on
                    every listed unit, so no consumer ever starts with a
                    stale password or a missing extension or grant. Pass
                    every unit that opens a connection (e.g.
                    paperless-ngx with
                    paperless-{web,scheduler,task-queue,consumer})
                    rather than trusting transitive ordering through a
                    single representative unit. Ordering on the server
                    itself stays with the consumer; see
                    `connection.readinessUnits`.
                  '';
                };
                secretName = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = if app.auth == "password" then "${name}/db_password" else null;
                  defaultText = lib.literalMD ''`"<name>/db_password"` with `auth = "password"`, `null` with `"peer"`'';
                  description = ''
                    sops secret name for the owner role's password, in
                    password mode; peer entries leave it `null`. Override
                    only if the secret already exists under a
                    non-standard name. Must be unique across entries and
                    their secondary roles: a shared secret would restart
                    only one rotation oneshot, so a collision fails
                    evaluation. Consumers put the password into a sops
                    template as `config.sops.placeholder.''${secretName}`.
                  '';
                };
                sopsFile = lib.mkOption {
                  type = lib.types.path;
                  default = hostSpec.sopsFile;
                  defaultText = lib.literalMD "`hostSpec.sopsFile`";
                  description = ''
                    sops file holding this entry's secrets (the owner
                    password and any secondary-role passwords). Defaults
                    to the host's own sops file; override for a shared
                    file read by several hosts.
                  '';
                };
                extensions = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                  example = [
                    "uuid-ossp"
                    "vector"
                  ];
                  description = ''
                    Extensions `<name>-db-extensions.service` creates in
                    the database as the superuser before the consumers
                    start (`CREATE EXTENSION IF NOT EXISTS`, in list
                    order), for extensions the owner role can't create
                    itself. Names are lower-case letters, digits, `_` and
                    `-`, starting with a letter, at most 63 bytes. One not
                    bundled with the server package also needs
                    `extensionPackages`.
                  '';
                };
                extensionPackages = lib.mkOption {
                  type = lib.types.functionTo (lib.types.listOf lib.types.package);
                  default = _: [ ];
                  defaultText = lib.literalExpression "_: [ ]";
                  example = lib.literalExpression "ps: [ ps.pgvector ]";
                  description = ''
                    Extension packages this app contributes to the shared
                    server's `services.postgresql.extensions`, as a
                    function of the server's package set. Extensions
                    bundled with the server (uuid-ossp, pg_trgm) need
                    none.
                  '';
                };
                roleAttributes.createRole = lib.mkOption {
                  type = lib.types.bool;
                  default = false;
                  description = ''
                    Grant `CREATEROLE` to the owner role, for apps that
                    create their own limited roles at startup.
                  '';
                };
                schemas = lib.mkOption {
                  default = { };
                  example = lib.literalExpression "{ public = { }; }";
                  description = ''
                    Schemas in the app's database whose owner
                    `<name>-db-grants.service` sets
                    (`ALTER SCHEMA … OWNER TO`). PostgreSQL 15+ owns
                    `public` by `pg_database_owner`, whose implicit
                    member is the database owner, so the owner role can
                    create objects there (such as
                    `public.global_states_id_seq`) without this. Declare
                    a schema only for older clusters or manual ownership
                    cases. Names are lower-case letters, digits and `_`,
                    not starting with a digit, at most 63 bytes.
                  '';
                  type = lib.types.attrsOf (
                    lib.types.submodule {
                      options.owner = lib.mkOption {
                        type = lib.types.str;
                        default = app.dbName;
                        defaultText = lib.literalMD "the entry's `dbName`";
                        description = ''
                          Role that owns the schema. Only the entry's own
                          owner role is accepted: a schema handed to any
                          other role would widen that role's privileges.
                        '';
                      };
                    }
                  );
                };
                secondaryRoles = lib.mkOption {
                  default = { };
                  example = lib.literalExpression ''
                    {
                      myapp_app = {
                        secretName = "myapp/app_db_password";
                        mode = "rotate-if-exists";
                      };
                    }
                  '';
                  description = ''
                    Roles the app creates itself, from passwords it reads
                    in its own env file, whose password this contract
                    keeps in step with a sops secret. The helper declares
                    the secret (owned by postgres, restarting
                    `<name>-db-grants.service`) and never creates the
                    role. Password mode only. Names are lower-case
                    letters, digits and `_`, not starting with a digit,
                    at most 63 bytes, and distinct from every entry's
                    owner role and every other secondary role.
                  '';
                  type = lib.types.attrsOf (
                    lib.types.submodule {
                      options = {
                        secretName = lib.mkOption {
                          type = lib.types.str;
                          description = ''
                            sops secret holding the role's password. Must
                            be unique across every `myPostgresApp` secret.
                          '';
                        };
                        mode = lib.mkOption {
                          type = lib.types.enum [ "rotate-if-exists" ];
                          description = ''
                            `rotate-if-exists`: set the role's password
                            from the secret when the role exists, and do
                            nothing before the app has created it, so the
                            app's own first-boot `CREATE ROLE` still
                            succeeds. An empty secret fails the unit
                            instead of clearing the password.
                          '';
                        };
                      };
                    }
                  );
                };
                connection = lib.mkOption {
                  readOnly = true;
                  default = { };
                  description = ''
                    Published connection metadata for this app's
                    database. Carries no secret value: password-mode
                    consumers put the password into their env through
                    `secretName`'s sops placeholder, never a URL built
                    from this record in the store.
                  '';
                  type = lib.types.submodule {
                    options = {
                      database = field lib.types.str app.dbName "the entry's `dbName`" "Database name.";
                      user =
                        field lib.types.str app.dbName "the entry's `dbName`"
                          "Role the app connects as: its owner role, and in peer mode also its OS user.";
                      host =
                        field lib.types.str "127.0.0.1" ''`"127.0.0.1"`''
                          "TCP host native password-mode services connect to.";
                      port =
                        field lib.types.port hostConfig.services.postgresql.settings.port
                          "`services.postgresql.settings.port`"
                          "Server TCP port.";
                      socketDirectory =
                        field lib.types.str socketDirectory ''`"/run/postgresql"`''
                          "Directory holding the server's Unix socket, which peer-mode services connect through.";
                      containerHost =
                        field lib.types.str hostConfig.myContainerNetwork.default.hostAlias
                          "`myContainerNetwork.default.hostAlias`"
                          "Host a container on the default Podman network reaches the server at.";
                      passwordFile =
                        field (lib.types.nullOr lib.types.str)
                          (if app.auth == "password" then hostConfig.sops.secrets.${app.secretName}.path else null)
                          "the decrypted `secretName` path with `auth = \"password\"`, `null` with `\"peer\"`"
                          "Runtime path of the decrypted owner password, for a consumer that reads a password file. Only the path is published, never the value.";
                      readinessUnits =
                        field (lib.types.listOf lib.types.str)
                          (
                            [
                              "postgresql.service"
                              "postgresql-setup.service"
                            ]
                            ++ lib.optional (app.auth == "password") (unitName name "password")
                            ++ lib.optional (app.extensions != [ ]) (unitName name "extensions")
                            ++ lib.optional (hasGrants app) (unitName name "grants")
                          )
                          "the server and setup units, then the entry's password, extensions and grants oneshots"
                          "Units that must have started before a connection succeeds: the server, the setup unit that creates the database and role, and whichever of the entry's provisioning oneshots it declares.";
                    };
                  };
                };
              };
            }
          )
        );
      };

      config = lib.mkMerge [
        {
          services.postgresql = {
            enable = true;
            package = pkgs.postgresql_18;
            enableTCPIP = true;

            # Peer auth for native services on the Unix socket; scram for TCP.
            # Container apps connect from the default podman bridge; entries
            # declare remote IPv4 sources below as database- and role-scoped
            # host lines.
            authentication = lib.mkOverride 10 (
              ''
                local all all                peer
                host  all all 127.0.0.1/32   scram-sha-256
                host  all all ::1/128        scram-sha-256
                host  all all ${config.myContainerNetwork.default.subnet}   scram-sha-256
              ''
              + lib.concatMapStrings (line: "${line}\n") remoteHbaLines
            );
          };
        }

        (lib.mkIf (remoteFirewallSources != [ ]) {
          networking.firewall = sourceRules.render (
            map (source: {
              protocol = "tcp";
              inherit source;
              destinationPorts = [ config.services.postgresql.settings.port ];
            }) remoteFirewallSources
          );
        })

        (lib.mkIf (apps != { }) {
          sops.secrets =
            lib.mapAttrs' (
              name: app:
              lib.nameValuePair app.secretName {
                inherit (app) sopsFile;
                owner = "postgres";
                restartUnits = [ (unitName name "password") ];
              }
            ) passwordApps
            // lib.foldl' lib.mergeAttrs { } (
              lib.mapAttrsToList (
                name: app:
                lib.mapAttrs' (
                  _: secondary:
                  lib.nameValuePair secondary.secretName {
                    inherit (app) sopsFile;
                    owner = "postgres";
                    restartUnits = [ (unitName name "grants") ];
                  }
                ) app.secondaryRoles
              ) apps
            );

          services.postgresql = {
            ensureDatabases = lib.mapAttrsToList (_: app: app.dbName) apps;
            ensureUsers = lib.mapAttrsToList (_: app: {
              name = app.dbName;
              ensureDBOwnership = true;
            }) apps;
            extensions = ps: lib.concatMap (app: app.extensionPackages ps) (lib.attrValues apps);
          };

          systemd.services =
            lib.mapAttrs' (
              name: app:
              let
                secretPath = config.sops.secrets.${app.secretName}.path;
                # The grants oneshot alters this role, so it waits for the
                # password like any other consumer.
                consumers = app.consumerService ++ lib.optional (hasGrants app) (unitName name "grants");
              in
              lib.nameValuePair "${name}-db-password" {
                description = "Set ${name} postgres role password from sops secret";
                after = [
                  "postgresql.service"
                  "postgresql-setup.service"
                  # Order after the sops decryption unit
                  # (sops.useSystemdActivation in modules/system/sops.nix) so
                  # the secret file exists when the script below cats it.
                  # ConditionPathExists below covers sops finishing while
                  # this particular secret failed to decrypt.
                  "sops-install-secrets.service"
                ];
                requires = [ "postgresql.service" ];
                wants = [
                  "postgresql-setup.service"
                  "sops-install-secrets.service"
                ];
                wantedBy = consumers;
                before = consumers;
                # Skip the unit if sops hasn't decrypted *this specific*
                # secret yet (sops-install-secrets.service may report
                # success overall while a single entry failed — wrong age
                # key on file, blob shape changed upstream, etc.). Without
                # this guard the script below would cat a missing file,
                # send an empty password to ALTER USER, and silently lock
                # the app out of its DB (#123).
                unitConfig.ConditionPathExists = secretPath;
                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  User = "postgres";
                  Group = "postgres";
                };
                script =
                  builtins.replaceStrings
                    [
                      "@secretPath@"
                      "@dbName@"
                      "@postgresql@"
                    ]
                    [
                      secretPath
                      app.dbName
                      (toString config.services.postgresql.package)
                    ]
                    (builtins.readFile ./_postgresql/db-password.sh);
              }
            ) passwordApps
            // lib.mapAttrs' (
              name: app:
              lib.nameValuePair "${name}-db-extensions" (
                provisionBase
                // {
                  description = "Create required postgres extensions in the ${app.dbName} database";
                  after = provisionAfter name app;
                  wants = [ "postgresql-setup.service" ];
                  wantedBy = app.consumerService;
                  before = app.consumerService;
                  script = extensionsScript app;
                }
              )
            ) (lib.filterAttrs (_: app: app.extensions != [ ]) apps)
            // lib.mapAttrs' (
              name: app:
              let
                secretPaths = lib.mapAttrsToList (
                  _: secondary: config.sops.secrets.${secondary.secretName}.path
                ) app.secondaryRoles;
                rotates = secretPaths != [ ];
              in
              lib.nameValuePair "${name}-db-grants" (
                provisionBase
                // {
                  description = "Provision ${name}'s postgres roles beyond myPostgresApp's defaults";
                  # A secondary role's secret is read straight off disk, so
                  # the password oneshot's sops ordering and per-secret
                  # guard apply here too.
                  after = provisionAfter name app ++ lib.optional rotates "sops-install-secrets.service";
                  wants = [ "postgresql-setup.service" ] ++ lib.optional rotates "sops-install-secrets.service";
                  wantedBy = app.consumerService;
                  before = app.consumerService;
                  unitConfig = lib.optionalAttrs rotates {
                    ConditionPathExists = if lib.length secretPaths == 1 then lib.head secretPaths else secretPaths;
                  };
                  script = grantsScript app;
                }
              )
            ) (lib.filterAttrs (_: hasGrants) apps);

          assertions =
            lib.mapAttrsToList (name: app: {
              assertion = plainIdentifier app.dbName;
              message = "${owner name}.dbName: `${app.dbName}` is not a plain SQL identifier (letters, digits, `_` and `$`, not starting with a digit or `$`); the password rotation passes it to ALTER USER unquoted.";
            }) apps
            ++ lib.mapAttrsToList (db: names: {
              assertion = false;
              message = "myPostgresApp: database and role `${db}` is claimed by ${
                lib.concatMapStringsSep ", " (name: "${owner name} (dbName `${apps.${name}.dbName}`)") names
              }; PostgreSQL folds unquoted names to lower case and truncates them to 63 bytes, so each app needs a dbName that stays distinct after that (the default replaces hyphens in the attribute name with underscores).";
            }) (shared identifier)
            ++ lib.mapAttrsToList (secret: claims: {
              assertion = false;
              message = "myPostgresApp: sops secret `${secret}` is claimed by ${
                lib.concatMapStringsSep ", " (c: c.who) claims
              }; each role needs its own secretName.";
            }) (contested secretClaims)
            # Owner-against-owner collisions are reported above.
            ++ lib.mapAttrsToList (role: claims: {
              assertion = false;
              message = "myPostgresApp: role `${role}` is claimed by ${
                lib.concatMapStringsSep ", " (c: c.who) claims
              }; a secondary role must be distinct from every owner role and every other secondary role.";
            }) (lib.filterAttrs (_: lib.any (c: c.secondary)) (contested roleClaims))
            ++ lib.concatLists (lib.mapAttrsToList appAssertions apps);
        })
      ];
    };
}
