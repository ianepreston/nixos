# HortusFox - collaborative plant management (PHP + MariaDB).
#
# Container: upstream has no nixpkgs package or downstream module, and its
# entrypoint rewrites .env and chowns the writable webroot dirs on every
# start. It starts as root, so myContainerApp's user override is off; the
# default podman capability set carries the CHOWN/FOWNER/SETUID it needs.
# The bind mounts below are the state dirs HortusFox writes that must outlive
# a container: photos, attachments, themes, backup exports and migration
# history. Logs are ephemeral and custom notification sounds under
# public/snd are deliberately not persisted (unused).
#
# Database: the shared MariaDB instance. ensureDatabases creates the schema
# and hortusfox-db-password.service creates the password role from sops for
# the podman bridge. The nightly mysqlBackup dump covers it, and
# myRecovery.apps.hortusfox uses the mariadb restore kind. The entrypoint
# runs migrate:fresh unless it finds exactly one of the plants/PlantsModel
# tables, so a restore must stop the container, import the full dump, then
# start it; the recovery template does that in that order.
#
# Auth: upstream has no OIDC. Authentik forward-auth gates the route and
# Caddy copies X-authentik-email/username. HortusFox proxy auth is enabled
# with auto-sign-up for the Home group and a source whitelist of the podman
# gateway: the published loopback port arrives inside the container from the
# gateway address, and the whitelist is an exact REMOTE_ADDR match. The
# admin email is the operator's Authentik address from sops, so the
# bootstrap admin and the SSO login are the same account; auto-signed-up
# users are not admins. PROXY_OVERWRITE_VALUES=true keeps env changes
# applied to the AppModel row. With proxy auth on, a request without the
# headers gets 401 (no local-login fallback); break glass is PROXY_ENABLE=false
# and a restart.
#
# Notifications: no SMTP is configured and the cronjobs only email. The
# daily timer posts tasks that newly enter due-tomorrow, due-today or
# overdue to the Discord webhook, deduping on the last posted tier and due
# date with a state file in its own myAppState directory, since it runs as
# the server user and cannot enter the www-data-owned container state. It
# runs before calling the recurring reset because that moves a past-due
# recurring task's due_date forward. The recurring job emails users whose
# notify_tasks_recurring is set and aborts when SMTP throws, so the
# notifier clears that flag for every user first and the timer checks the
# response body's code too.
#
# First boot needs no UI step: the entrypoint creates the admin from the
# sops email/password, and hortusfox-seed installs the non-admin API token
# and the AppModel cronjob token from sops once the app answers
# /manifest.json. The seed reruns on token rotation and container restarts,
# and deactivates the previously seeded API token.
_: {
  flake.modules.nixos.hortusfox =
    {
      config,
      hostSpec,
      lib,
      pkgs,
      ...
    }:
    let
      hortusfoxHost = "hortusfox.${hostSpec.serverDomain}";
      port = 3020;
      stateRoot = "/var/lib/containers/hortusfox";
      notifyStateDir = "/var/lib/hortusfox-notify";
      dbName = "hortusfox";
      dbUser = "hortusfox";
      mysqlPort = toString config.services.mysql.settings.mysqld.port;

      # doCheck = false: ruff (git-hooks.nix) is the single Python authority;
      # writePython3's flake8 pass conflicts with ruff-format's W503 style.
      # See modules/apps/llm-metrics.nix for the full rationale.
      taskNotify = pkgs.writers.writePython3 "hortusfox-task-notify" {
        doCheck = false;
      } (builtins.readFile ./_hortusfox/task-notify.py);

      seeder = pkgs.writeShellApplication {
        name = "hortusfox-seed";
        runtimeInputs = [
          pkgs.curl
          config.services.mysql.package
        ];
        text = builtins.readFile ./_hortusfox/seed.sh;
      };
    in
    {
      myObservability.monitoredSystemdUnits = [
        "podman-hortusfox"
        "hortusfox-task-notify"
      ];

      myRecovery.apps.hortusfox = {
        kind = "mariadb";
        order = 155;
        units = [ "podman-hortusfox.service" ];
        stateRefs = [
          {
            kind = "container";
            name = "hortusfox";
          }
          # Restored with the database so dedupe matches its due dates.
          {
            kind = "native";
            name = "hortusfox-notify";
          }
        ];
        database = dbName;
        # Static manifest; proves Apache is up after a restore. `/` needs
        # proxy headers, so it cannot serve as a loopback health probe.
        health.url = "http://127.0.0.1:${toString port}/manifest.json";
      };

      myAuthentik.forwardAuthApps.hortusfox = {
        upstream = { inherit port; };
        displayName = "HortusFox";
        authentikGroup = "Home";
        # No bypassAuthPaths: the API and cronjob endpoints are reached only
        # over loopback by host units and carry their own tokens, so the
        # browser edge stays wholly behind forward-auth.
        homepage = {
          group = "Home";
          icon = "hortusfox";
          description = "Plant management";
        };
      };

      services = {
        mysql.ensureDatabases = [ dbName ];
        mysqlBackup.databases = [ dbName ];
      };

      myContainerApp.hortusfox = {
        inherit port;
        containerPort = 80;
        manageUser = false;
        # Apache runs as www-data (33:33) and the image entrypoint chowns the
        # mounted dirs to it on every start. Match that here so a tmpfiles
        # resetup cannot lock Apache out.
        stateDirOwner = "33";
        stateDirGroup = "33";
        # List every intermediate directory: tmpfiles creates an unlisted
        # parent as root and then refuses to descend from a www-data-owned
        # directory into it, leaving the bind-mount sources missing.
        stateDirs = [
          stateRoot
          "${stateRoot}/public"
          "${stateRoot}/public/img"
          "${stateRoot}/public/attachments"
          "${stateRoot}/public/themes"
          "${stateRoot}/public/backup"
          "${stateRoot}/app"
          "${stateRoot}/app/migrations"
        ];
      };

      myAppState.hortusfox-notify = {
        stateDir = notifyStateDir;
        user = hostSpec.serverUser;
        group = hostSpec.serverGroup;
      };

      sops = {
        secrets = {
          # Read directly by the mysql-user role oneshot.
          "hortusfox/db_password" = {
            inherit (hostSpec) sopsFile;
            owner = "mysql";
          };
          "hortusfox/admin_password".sopsFile = hostSpec.sopsFile;
          "hortusfox/admin_email".sopsFile = hostSpec.sopsFile;
          "hortusfox/api_token" = {
            inherit (hostSpec) sopsFile;
            restartUnits = [ "hortusfox-seed.service" ];
          };
          "hortusfox/cronjob_token" = {
            inherit (hostSpec) sopsFile;
            restartUnits = [ "hortusfox-seed.service" ];
          };
          # Read fresh by hortusfox-task-notify through LoadCredential on
          # each timer run; nothing to restart on rotation.
          "discord/hortusfox_webhook".sopsFile = hostSpec.sopsFile;
        };

        # restartUnits lives on the template only. Rotating any value in it
        # must rerun the role password update before the container restarts
        # with the new DB_PASSWORD.
        templates."hortusfox.env" = {
          content = ''
            DB_PASSWORD=${config.sops.placeholder."hortusfox/db_password"}
            APP_ADMIN_EMAIL=${config.sops.placeholder."hortusfox/admin_email"}
            APP_ADMIN_PASSWORD=${config.sops.placeholder."hortusfox/admin_password"}
            APP_CRON_PW=${config.sops.placeholder."hortusfox/cronjob_token"}
          '';
          restartUnits = [
            "hortusfox-db-password.service"
            "podman-hortusfox.service"
          ];
        };
      };

      virtualisation.oci-containers.containers.hortusfox = {
        # renovate: datasource=docker depName=ghcr.io/danielbrendel/hortusfox-web
        image = "ghcr.io/danielbrendel/hortusfox-web:v6.6";
        volumes = [
          "${stateRoot}/public/img:/var/www/html/public/img"
          "${stateRoot}/public/attachments:/var/www/html/public/attachments"
          "${stateRoot}/public/themes:/var/www/html/public/themes"
          "${stateRoot}/public/backup:/var/www/html/public/backup"
          "${stateRoot}/app/migrations:/var/www/html/app/migrations"
        ];
        environment = {
          DB_HOST = config.myContainerNetwork.default.hostAlias;
          DB_PORT = mysqlPort;
          DB_DATABASE = dbName;
          DB_USERNAME = dbUser;
          DB_CHARSET = "utf8mb4";
          APP_TIMEZONE = config.time.timeZone;
          APP_DEBUG = "false";
          # The entrypoint writes these into .env without defaults.
          PHOTO_RESIZE_FACTOR_DEFAULT = "1.0";
          PHOTO_RESIZE_FACTOR_1 = "0.5";
          PHOTO_RESIZE_FACTOR_2 = "0.4";
          PHOTO_RESIZE_FACTOR_3 = "0.4";
          PHOTO_RESIZE_FACTOR_4 = "0.3";
          PHOTO_RESIZE_FACTOR_5 = "0.2";
          PROXY_ENABLE = "true";
          PROXY_HEADER_EMAIL = "X-authentik-email";
          PROXY_HEADER_USERNAME = "X-authentik-username";
          PROXY_AUTO_SIGNUP = "true";
          PROXY_HIDE_LOGOUT = "true";
          PROXY_OVERWRITE_VALUES = "true";
          PROXY_WHITELIST = config.myContainerNetwork.default.gateway;
        };
        environmentFiles = [ config.sops.templates."hortusfox.env".path ];
      };

      systemd = {
        services = {
          # Role and grants for the podman bridge. ensureUsers cannot supply
          # password auth, so this mirrors the shared-mariadb app pattern.
          hortusfox-db-password = {
            description = "Provision the HortusFox MariaDB role and grants";
            after = [
              "mysql.service"
              "sops-install-secrets.service"
            ];
            requires = [ "mysql.service" ];
            wants = [ "sops-install-secrets.service" ];
            wantedBy = [ "podman-hortusfox.service" ];
            before = [ "podman-hortusfox.service" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              User = "mysql";
              Group = "mysql";
            };
            script = ''
              pw=$(cat ${config.sops.secrets."hortusfox/db_password".path})
              pw_sql=''${pw//\'/\'\'}
              ${config.services.mysql.package}/bin/mariadb -u mysql <<SQL
              CREATE DATABASE IF NOT EXISTS \`${dbName}\`;
              CREATE USER IF NOT EXISTS '${dbUser}'@'%' IDENTIFIED BY '$pw_sql';
              ALTER USER '${dbUser}'@'%' IDENTIFIED BY '$pw_sql';
              GRANT ALL PRIVILEGES ON \`${dbName}\`.* TO '${dbUser}'@'%';
              CREATE USER IF NOT EXISTS '${dbUser}'@'localhost' IDENTIFIED BY '$pw_sql';
              ALTER USER '${dbUser}'@'localhost' IDENTIFIED BY '$pw_sql';
              GRANT ALL PRIVILEGES ON \`${dbName}\`.* TO '${dbUser}'@'localhost';
              FLUSH PRIVILEGES;
              SQL
            '';
          };

          podman-hortusfox = {
            after = [
              "mysql.service"
              "sops-install-secrets.service"
              "hortusfox-db-password.service"
            ];
            wants = [ "sops-install-secrets.service" ];
            requires = [ "hortusfox-db-password.service" ];
          };

          hortusfox-seed = {
            description = "Seed HortusFox API and cronjob tokens from sops";
            after = [
              "podman-hortusfox.service"
              "mysql.service"
              "sops-install-secrets.service"
            ];
            wants = [
              "podman-hortusfox.service"
              "sops-install-secrets.service"
            ];
            requires = [ "mysql.service" ];
            # Re-seed after a container restart/restore, and when either
            # token secret rotates; the seed retires the previous API token.
            partOf = [ "podman-hortusfox.service" ];
            wantedBy = [
              "multi-user.target"
              "podman-hortusfox.service"
            ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              User = "mysql";
              Group = "mysql";
              ExecStart = lib.getExe seeder;
              LoadCredential = [
                "api_token:${config.sops.secrets."hortusfox/api_token".path}"
                "cronjob_token:${config.sops.secrets."hortusfox/cronjob_token".path}"
              ];
              Environment = [
                "HORTUSFOX_URL=http://127.0.0.1:${toString port}"
                "DB_NAME=${dbName}"
              ];
              TimeoutStartSec = "10min";
            };
          };

          hortusfox-task-notify = {
            description = "Post HortusFox due tasks to Discord and reset recurring tasks";
            after = [
              "podman-hortusfox.service"
              "hortusfox-seed.service"
              "mysql.service"
              "sops-install-secrets.service"
            ];
            wants = [
              "podman-hortusfox.service"
              "hortusfox-seed.service"
              "sops-install-secrets.service"
            ];
            serviceConfig = {
              Type = "oneshot";
              User = hostSpec.serverUser;
              Group = hostSpec.serverGroup;
              ExecStart = taskNotify;
              StateDirectory = baseNameOf notifyStateDir;
              # Matches the myAppState mode, so tmpfiles and systemd agree.
              StateDirectoryMode = config.myAppState.hortusfox-notify.mode;
              LoadCredential = [
                "db_password:${config.sops.secrets."hortusfox/db_password".path}"
                "api_token:${config.sops.secrets."hortusfox/api_token".path}"
                "cronjob_token:${config.sops.secrets."hortusfox/cronjob_token".path}"
                "webhook:${config.sops.secrets."discord/hortusfox_webhook".path}"
              ];
              Environment = [
                "HORTUSFOX_URL=http://127.0.0.1:${toString port}"
                "HORTUSFOX_PUBLIC_URL=https://${hortusfoxHost}"
                "DB_HOST=127.0.0.1"
                "DB_PORT=${mysqlPort}"
                "DB_NAME=${dbName}"
                "DB_USERNAME=${dbUser}"
                "STATE_FILE=${notifyStateDir}/state.json"
                "MYSQL_BIN=${config.services.mysql.package}/bin/mariadb"
              ];
            };
          };
        };

        timers.hortusfox-task-notify = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "*-*-* 08:00:00";
            # Catch up after a host was down at 08:00.
            Persistent = true;
            Unit = "hortusfox-task-notify.service";
          };
        };
      };
    };
}
