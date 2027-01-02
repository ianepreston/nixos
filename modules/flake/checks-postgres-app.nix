# Contract checks for `myPostgresApp` (modules/system/postgresql.nix).
#
# `postgres-app-contract` evaluates the module on its own, against fixture
# apps, with only the options it writes stubbed, so it runs on every system.
# It compares the rendered units, secrets, ensure* lists and published
# `connection` records with the expectations written out here, checks that
# `connection` can't be set, and checks every validation message. Collisions
# with the real apps on a host are `registry-conflicts-postgres-*`.
#
# `postgres-app-runtime` (x86_64-linux, where tests-server's scripts run)
# starts a throwaway PostgreSQL in the build directory and runs tests-server's
# rendered BookOrbit extensions and SparkyFitness password and grants
# oneshots against it: extensions are created idempotently, the grants
# oneshot sets CREATEROLE and schema ownership, leaves the backend-created
# role alone before it exists and rotates it afterwards, and both password
# oneshots refuse an empty secret without touching the stored password. They
# also set quote- and injection-shaped values exactly, exit non-zero when the
# ALTER or the secret read fails, and keep every password off psql's and
# cat's argv and out of a server log that records statements on every path.
{ inputs, ... }:
{
  perSystem =
    {
      pkgs,
      lib,
      system,
      ...
    }:
    let
      evaluate =
        apps:
        (lib.evalModules {
          specialArgs = {
            inherit pkgs;
            hostSpec.sopsFile = "/fixture/secrets.yaml";
          };
          modules = [
            inputs.self.modules.nixos.postgresql
            {
              options = {
                assertions = lib.mkOption {
                  type = lib.types.listOf lib.types.unspecified;
                  default = [ ];
                };
                myContainerNetwork = lib.mkOption {
                  type = lib.types.unspecified;
                  default.default = {
                    hostAlias = "host.containers.internal";
                    subnet = "10.88.0.0/16";
                  };
                };
                networking.firewall = lib.mkOption {
                  type = lib.types.attrsOf lib.types.raw;
                  default = { };
                };
                services.postgresql = lib.mkOption { type = lib.types.lazyAttrsOf lib.types.raw; };
                sops.secrets = lib.mkOption {
                  type = lib.types.attrsOf (
                    lib.types.submodule (
                      { name, ... }:
                      {
                        freeformType = lib.types.attrsOf lib.types.raw;
                        options.path = lib.mkOption { default = "/run/secrets/${name}"; };
                      }
                    )
                  );
                };
                systemd.services = lib.mkOption {
                  type = lib.types.attrsOf (lib.types.attrsOf lib.types.raw);
                };
              };
              config = {
                services.postgresql.settings.port = 5432;
                myPostgresApp = apps;
              };
            }
          ];
        }).config;

      # `assertion` first: the messages only evaluate when failing.
      failures =
        cfg: lib.sort lib.lessThan (map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions));

      pg = "postgresql.service";
      setup = "postgresql-setup.service";
      sops = "sops-install-secrets.service";

      fixtureApps = {
        provisioned = {
          consumerService = [ "provisioned.service" ];
          extensions = [
            "uuid-ossp"
            "pg_trgm"
          ];
          roleAttributes.createRole = true;
          schemas.public = { };
          secondaryRoles.provisioned_app = {
            secretName = "provisioned/app_db_password";
            mode = "rotate-if-exists";
          };
        };
        peer = {
          auth = "peer";
          consumerService = [ "peer.service" ];
        };
        plain.consumerService = [ "plain.service" ];
      };
      cfg = evaluate fixtureApps;
      units = cfg.systemd.services;
      conn = n: cfg.myPostgresApp.${n}.connection;
      baseAuth =
        "local all all                peer\n"
        + "host  all all 127.0.0.1/32   scram-sha-256\n"
        + "host  all all ::1/128        scram-sha-256\n"
        + "host  all all 10.88.0.0/16   scram-sha-256\n";
      accept = source: "iptables -A nixos-fw -p tcp -s ${source} --dport 5432 -j nixos-fw-accept\n";
      drop = source: "iptables -D nixos-fw -p tcp -s ${source} --dport 5432 -j nixos-fw-accept || true\n";
      oneSource = evaluate {
        remote.remoteSources = [ "192.168.10.0/24" ];
      };
      hostPrefixSource = evaluate {
        remote.remoteSources = [ "192.168.10.20/32" ];
      };
      sharedSource = evaluate {
        alpha.remoteSources = [ "192.168.10.0/24" ];
        beta.remoteSources = [ "192.168.10.0/24" ];
      };
      sopsOverride = evaluate {
        overridden = {
          sopsFile = "/fixture/shared.yaml";
          secondaryRoles.overridden_app = {
            secretName = "overridden/app_db_password";
            mode = "rotate-if-exists";
          };
        };
        plain = { };
      };
      unitFields = u: {
        inherit (u)
          after
          before
          wantedBy
          wants
          requires
          ;
        condition = u.unitConfig.ConditionPathExists or null;
      };

      # Each check is `{ want; got; }`.
      contract = {
        no-failures = {
          want = [ ];
          got = failures cfg;
        };
        units = {
          want = [
            "plain-db-password"
            "provisioned-db-extensions"
            "provisioned-db-grants"
            "provisioned-db-password"
          ];
          got = lib.attrNames units;
        };
        password-unit = {
          want = {
            after = [
              pg
              setup
              sops
            ];
            before = [
              "provisioned.service"
              "provisioned-db-grants.service"
            ];
            wantedBy = [
              "provisioned.service"
              "provisioned-db-grants.service"
            ];
            wants = [
              setup
              sops
            ];
            requires = [ pg ];
            condition = "/run/secrets/provisioned/db_password";
          };
          got = unitFields units.provisioned-db-password;
        };
        extensions-unit = {
          want = {
            after = [
              pg
              setup
              "provisioned-db-password.service"
            ];
            before = [ "provisioned.service" ];
            wantedBy = [ "provisioned.service" ];
            wants = [ setup ];
            requires = [ pg ];
            condition = null;
          };
          got = unitFields units.provisioned-db-extensions;
        };
        grants-unit = {
          want = {
            after = [
              pg
              setup
              "provisioned-db-password.service"
              sops
            ];
            before = [ "provisioned.service" ];
            wantedBy = [ "provisioned.service" ];
            wants = [
              setup
              sops
            ];
            requires = [ pg ];
            condition = "/run/secrets/provisioned/app_db_password";
          };
          got = unitFields units.provisioned-db-grants;
        };
        extensions-sql = {
          want = [
            ''CREATE EXTENSION IF NOT EXISTS "uuid-ossp";''
            "CREATE EXTENSION IF NOT EXISTS pg_trgm;"
          ];
          got = lib.filter (lib.hasPrefix "CREATE EXTENSION") (
            lib.splitString "\n" units.provisioned-db-extensions.script
          );
        };
        grants-sql = {
          want = [
            "ALTER ROLE provisioned WITH CREATEROLE;"
            "ALTER SCHEMA public OWNER TO provisioned;"
            "ALTER ROLE \"provisioned_app\" WITH PASSWORD :'passwd';"
          ];
          got = lib.filter (l: lib.hasInfix "ALTER " l) (
            lib.splitString "\n" units.provisioned-db-grants.script
          );
        };
        # The backend creates its role; the oneshot only probes for it.
        grants-never-creates = {
          want = false;
          got = lib.hasInfix "CREATE ROLE" units.provisioned-db-grants.script;
        };
        secrets = {
          want = {
            "plain/db_password" = [ "plain-db-password.service" ];
            "provisioned/app_db_password" = [ "provisioned-db-grants.service" ];
            "provisioned/db_password" = [ "provisioned-db-password.service" ];
          };
          got = lib.mapAttrs (_: s: s.restartUnits) cfg.sops.secrets;
        };
        secret-owner = {
          want = [ "postgres" ];
          got = lib.unique (lib.mapAttrsToList (_: s: s.owner) cfg.sops.secrets);
        };
        ensure = {
          want = {
            databases = [
              "peer"
              "plain"
              "provisioned"
            ];
            users = [
              "peer"
              "plain"
              "provisioned"
            ];
          };
          got = {
            databases = cfg.services.postgresql.ensureDatabases;
            users = map (u: u.name) cfg.services.postgresql.ensureUsers;
          };
        };
        extension-packages = {
          want = [ pkgs.postgresql_18.pkgs.pgvector ];
          got =
            (evaluate { vec.extensionPackages = ps: [ ps.pgvector ]; }).services.postgresql.extensions
              pkgs.postgresql_18.pkgs;
        };
        peer-connection = {
          want = {
            database = "peer";
            user = "peer";
            host = "127.0.0.1";
            port = 5432;
            socketDirectory = "/run/postgresql";
            containerHost = "host.containers.internal";
            passwordFile = null;
            readinessUnits = [
              pg
              setup
            ];
          };
          got = conn "peer";
        };
        peer-secret = {
          want = null;
          got = cfg.myPostgresApp.peer.secretName;
        };
        password-connection = {
          want = {
            passwordFile = "/run/secrets/provisioned/db_password";
            readinessUnits = [
              pg
              setup
              "provisioned-db-password.service"
              "provisioned-db-extensions.service"
              "provisioned-db-grants.service"
            ];
          };
          got = {
            inherit (conn "provisioned") passwordFile readinessUnits;
          };
        };
        connection-read-only = {
          want = false;
          got =
            (builtins.tryEval
              (evaluate {
                peer = {
                  auth = "peer";
                  connection.database = "other";
                };
              }).myPostgresApp.peer.connection.database
            ).success;
        };
        authentication-no-remote = {
          want = baseAuth;
          got = cfg.services.postgresql.authentication;
        };
        firewall-no-remote = {
          want = { };
          got = cfg.networking.firewall;
        };
        remote-one-hba = {
          want = baseAuth + "host  remote remote 192.168.10.0/24 scram-sha-256\n";
          got = oneSource.services.postgresql.authentication;
        };
        remote-one-firewall = {
          want = {
            extraCommands = accept "192.168.10.0/24";
            extraStopCommands = drop "192.168.10.0/24";
          };
          got = oneSource.networking.firewall;
        };
        remote-host-prefix-hba = {
          want = baseAuth + "host  remote remote 192.168.10.20/32 scram-sha-256\n";
          got = hostPrefixSource.services.postgresql.authentication;
        };
        remote-host-prefix-firewall = {
          want = {
            extraCommands = accept "192.168.10.20/32";
            extraStopCommands = drop "192.168.10.20/32";
          };
          got = hostPrefixSource.networking.firewall;
        };
        remote-shared-hba = {
          want =
            baseAuth
            + "host  alpha alpha 192.168.10.0/24 scram-sha-256\n"
            + "host  beta beta 192.168.10.0/24 scram-sha-256\n";
          got = sharedSource.services.postgresql.authentication;
        };
        remote-shared-firewall = {
          want = {
            extraCommands = accept "192.168.10.0/24";
            extraStopCommands = drop "192.168.10.0/24";
          };
          got = sharedSource.networking.firewall;
        };
        sops-file-override = {
          want = {
            owner = "/fixture/shared.yaml";
            secondary = "/fixture/shared.yaml";
            default = "/fixture/secrets.yaml";
          };
          got = {
            owner = sopsOverride.sops.secrets."overridden/db_password".sopsFile;
            secondary = sopsOverride.sops.secrets."overridden/app_db_password".sopsFile;
            default = sopsOverride.sops.secrets."plain/db_password".sopsFile;
          };
        };
      };

      # Validation cases: the complete set of messages each must produce.
      at = n: "myPostgresApp.${n}";
      invalid = {
        unsafe-identifiers = {
          apps.bad = {
            extensions = [
              "Upper"
              ''x"y''
              "pg_trgm"
            ];
            schemas."bad-schema" = { };
            secondaryRoles."Bad_Role" = {
              secretName = "bad/app_db_password";
              mode = "rotate-if-exists";
            };
          };
          fail = [
            "${at "bad"}.extensions: `Upper` is not a canonical extension name (lower-case letters, digits, `_` and `-`, starting with a letter, at most 63 bytes); it is interpolated into CREATE EXTENSION."
            "${at "bad"}.extensions: `x\"y` is not a canonical extension name (lower-case letters, digits, `_` and `-`, starting with a letter, at most 63 bytes); it is interpolated into CREATE EXTENSION."
            "${at "bad"}.schemas: `bad-schema` is not a canonical schema name (lower-case letters, digits and `_`, not starting with a digit, at most 63 bytes); it is interpolated into ALTER SCHEMA unquoted."
            "${at "bad"}.secondaryRoles: `Bad_Role` is not a canonical role name (lower-case letters, digits and `_`, not starting with a digit, at most 63 bytes); it is interpolated into the rotation SQL."
          ];
        };
        too-long-identifier = {
          apps.long.extensions = [ (lib.strings.replicate 64 "a") ];
          fail = [
            "${at "long"}.extensions: `${lib.strings.replicate 64 "a"}` is not a canonical extension name (lower-case letters, digits, `_` and `-`, starting with a letter, at most 63 bytes); it is interpolated into CREATE EXTENSION."
          ];
        };
        peer-carries-no-credentials = {
          apps = {
            peered = {
              auth = "peer";
              secretName = "peered/db_password";
            };
            peered2 = {
              auth = "peer";
              secondaryRoles.peered2_app = {
                secretName = "peered2/app_db_password";
                mode = "rotate-if-exists";
              };
            };
          };
          fail = [
            "${at "peered"}.secretName: peer authentication uses no password; leave secretName null."
            "${at "peered2"}.secondaryRoles: peer authentication keeps the app passwordless; secondary-role passwords need `auth = \"password\"`."
          ];
        };
        password-needs-secret = {
          apps.nosecret.secretName = null;
          fail = [
            "${at "nosecret"}.secretName: password authentication needs the owner role's sops secret; leave it at the default or name one."
          ];
        };
        foreign-schema-owner = {
          apps.app.schemas.public.owner = "postgres";
          fail = [
            "${at "app"}.schemas.public.owner: `postgres` is not this entry's owner role `app`; a schema may only be handed to the app's own role."
          ];
        };
        remote-source-needs-prefix = {
          apps.remote.remoteSources = [ "192.168.10.20" ];
          fail = [
            "${at "remote"}.remoteSources: `192.168.10.20` has no CIDR prefix; PostgreSQL rejects a bare address in pg_hba.conf. Write a single host as `192.168.10.20/32` or a network with a /1-/32 prefix."
          ];
        };
        secondary-collisions = {
          apps = {
            first.secondaryRoles = {
              second = {
                secretName = "second/db_password";
                mode = "rotate-if-exists";
              };
              dup_role = {
                secretName = "first/dup";
                mode = "rotate-if-exists";
              };
            };
            second.secondaryRoles.dup_role = {
              secretName = "first/dup";
              mode = "rotate-if-exists";
            };
          };
          fail = [
            "myPostgresApp: role `dup_role` is claimed by ${at "first"}.secondaryRoles.dup_role, ${at "second"}.secondaryRoles.dup_role; a secondary role must be distinct from every owner role and every other secondary role."
            "myPostgresApp: role `second` is claimed by ${at "first"}.secondaryRoles.second, ${at "second"} (dbName `second`); a secondary role must be distinct from every owner role and every other secondary role."
            "myPostgresApp: sops secret `first/dup` is claimed by ${at "first"}.secondaryRoles.dup_role, ${at "second"}.secondaryRoles.dup_role; each role needs its own secretName."
            "myPostgresApp: sops secret `second/db_password` is claimed by ${at "first"}.secondaryRoles.second, ${at "second"}; each role needs its own secretName."
          ];
        };
      };

      show = v: builtins.toJSON v;
      report = lib.concatStrings (
        lib.mapAttrsToList (
          name: c:
          lib.optionalString (c.got != c.want) "${name}:\n  want: ${show c.want}\n  got:  ${show c.got}\n"
        ) contract
        ++ lib.mapAttrsToList (
          name: c:
          let
            got = failures (evaluate c.apps);
            want = lib.sort lib.lessThan c.fail;
          in
          lib.optionalString (
            got != want
          ) "${name}: assertion messages differ\n  want: ${show want}\n  got:  ${show got}\n"
        ) invalid
      );

      # tests-server's rendered provisioning, run against a throwaway server.
      host = inputs.self.nixosConfigurations.tests-server.config;
      script = name: pkgs.writeText "${name}.sh" host.systemd.services.${name}.script;
    in
    {
      checks = {
        postgres-app-contract =
          pkgs.runCommand "postgres-app-contract"
            {
              passAsFile = [ "report" ];
              inherit report;
            }
            ''
              if [ -s "$reportPath" ]; then cat "$reportPath"; exit 1; fi
              echo "${
                toString (lib.length (lib.attrNames contract) + lib.length (lib.attrNames invalid))
              } postgres-app contract cases passed"
              touch "$out"
            '';
      }
      // lib.optionalAttrs (system == "x86_64-linux") {
        postgres-app-runtime = pkgs.runCommand "postgres-app-runtime" {
          nativeBuildInputs = [ host.services.postgresql.finalPackage ];
          extensions = script "bookorbit-db-extensions";
          ownerPassword = script "sparkyfitness-db-password";
          grants = script "sparkyfitness-db-grants";
        } (builtins.readFile ./_postgres-app/runtime.sh);
      };
    };
}
