# Grafana — dashboards + provisioned datasources, OIDC against
# Authentik via myAuthentik.oidcApps.
#
# Auth model. Every UI exposed by the observability stack is gated on
# Authentik group `Infrastructure`. Grafana speaks OIDC natively; the
# generated Authentik application pins the launcher tile to the
# Infrastructure group and Grafana itself accepts anyone who completes OIDC,
# then maps roles from the `groups` claim.
#
# OIDC plumbing is dogfooded through `myAuthentik.oidcApps.grafana`:
# sops secrets land at grafana/oidc_client_{id,secret} and the platform
# module renders both a per-app env file (consumed by grafana via
# EnvironmentFile + GF_AUTH_GENERIC_OAUTH_CLIENT_*) and a worker env
# entry (GRAFANA_OIDC_CLIENT_* — referenced by !Env in the blueprint).
_: {
  flake.modules.nixos.grafana =
    {
      config,
      hostSpec,
      lib,
      pkgs,
      ...
    }:
    let
      grafanaHost = "grafana.${hostSpec.serverDomain}";

      grafanaPort = 3000;
      # VictoriaMetrics speaks the Prometheus query API natively at its
      # root, so the Prometheus datasource takes its published base URL.
      # VictoriaLogs needs the dedicated `victoriametrics-logs-datasource`
      # plugin (installed declaratively below).
      # Producers in other modules, through their published endpoints. An
      # endpoint exists only while its producer is enabled; the empty
      # fallback leaves the diagnostic to the assertions below.
      requiredEndpoints = [
        "victoriametrics"
        "victorialogs"
        "alertmanager"
      ];
      endpoints = lib.genAttrs requiredEndpoints (
        name:
        config.myServiceEndpoints.${name} or {
          url = "";
          authority = "";
        }
      );

      dashboardsDir = pkgs.runCommandLocal "grafana-dashboards" { } ''
        mkdir -p $out
        cp -r ${./_grafana-dashboards}/. $out/
      '';
    in
    {
      assertions = map (name: {
        assertion = config.myServiceEndpoints ? ${name};
        message = "modules/system/grafana.nix needs myServiceEndpoints.${name}, published only while its producer is enabled on the same host.";
      }) requiredEndpoints;

      # OIDC client_id/_secret via the platform aggregator, which owns the
      # sops secrets (see the header).
      myAuthentik.oidcApps.grafana = {
        authentikGroup = "Infrastructure";
        # Deliberately leaves grantTypes unset: the generated blueprint keeps
        # the existing provider without `grant_types`; setting it is a
        # separately decidable compatibility concern for Grafana.
        redirectUris = [
          {
            matchingMode = "strict";
            url = "https://grafana.@serverDomain@/login/generic_oauth";
          }
        ];
        clientCredsInAppEnv = true;
        appRestartUnit = [ "grafana.service" ];
        clientIdVar = "GF_AUTH_GENERIC_OAUTH_CLIENT_ID";
        clientSecretVar = "GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET";
        homepage = {
          group = "Infrastructure";
          icon = "grafana";
          description = "dashboards";
        };
        displayName = "Grafana";
      };

      # Bootstrap password is separate from OIDC: it's the local admin
      # account password, read via $__file{} (no env). Owned by
      # grafana so the unit can read it.
      sops.secrets."grafana/bootstrap_password" = {
        inherit (hostSpec) sopsFile;
        owner = "grafana";
        restartUnits = [ "grafana.service" ];
      };

      # The platform module wires the per-app env file's path into
      # sops.templates."grafana.env"; stack it onto grafana.service so
      # GF_AUTH_GENERIC_OAUTH_CLIENT_{ID,SECRET} are in scope at start.
      systemd.services.grafana.serviceConfig.EnvironmentFile = [
        config.sops.templates."grafana.env".path
      ];

      services.grafana = {
        enable = true;
        # A declarative list replaces Grafana's whole plugin path and
        # disables plugin preinstall, so every provisioned datasource
        # type that isn't compiled into Grafana has to be listed here.
        # Since Grafana 13.3 that includes `prometheus` (the
        # VictoriaMetrics datasource below); VictoriaLogs has never had
        # a built-in type.
        declarativePlugins = with pkgs.grafanaPlugins; [
          prometheus
          victoriametrics-logs-datasource
        ];
        settings = {
          server = {
            http_addr = "127.0.0.1";
            http_port = grafanaPort;
            domain = grafanaHost;
            root_url = "https://${grafanaHost}/";
          };
          analytics.reporting_enabled = false;
          security = {
            # `$__file{}` reads the secret out of the sops-decrypted
            # path at runtime, so the password never lands in the
            # rendered grafana.ini in /nix/store.
            admin_password = "$__file{${config.sops.secrets."grafana/bootstrap_password".path}}";
            # nixpkgs sets no default for `secret_key`; this is Grafana's
            # historical default, which keeps DB-encrypted material in
            # /var/lib/grafana/grafana.db readable. Datasources/dashboards here are file-provisioned, so the
            # only material protected by this key is incidental — no
            # special protection needed, no rotation required.
            secret_key = "SW2YcwTIb9zpOOhoPsMm"; # pragma: allowlist secret
          };
          # OIDC against Authentik. `role_attribute_path` is JMESPath
          # over the id_token claims — `Infrastructure` group → Admin,
          # everyone else who somehow makes it past the Authentik app
          # binding → Viewer. client_id / client_secret come from the
          # platform-managed env file (GF_AUTH_GENERIC_OAUTH_CLIENT_*
          # — grafana auto-merges GF_-prefixed env vars into settings).
          "auth.generic_oauth" = {
            enabled = true;
            name = "Authentik";
            scopes = "openid email profile";
            auth_url = config.myAuthentik.oidcApps.grafana.authorizeUrl;
            token_url = config.myAuthentik.oidcApps.grafana.tokenUrl;
            api_url = config.myAuthentik.oidcApps.grafana.userInfoUrl;
            login_attribute_path = "preferred_username";
            email_attribute_path = "email";
            name_attribute_path = "name";
            groups_attribute_path = "groups";
            role_attribute_path = "contains(groups[*], 'Infrastructure') && 'Admin' || 'Viewer'";
            allow_assign_grafana_admin = false;
            auto_login = false;
            # We restrict access at the Authentik app/policy binding,
            # not here, so users coming through OIDC are already
            # vetted; allow auto-signup so first login provisions the
            # local Grafana account.
            allow_sign_up = true;
            use_pkce = true;
          };
          users = {
            auto_assign_org = true;
            auto_assign_org_role = "Viewer";
          };
        };

        provision = {
          enable = true;
          # UIDs are pinned (rather than letting Grafana
          # auto-generate) so provisioned dashboards can reference
          # them by literal `"uid": "prometheus"` instead of
          # `${DS_PROMETHEUS}` placeholders that need import-time
          # resolution.
          datasources.settings.datasources = [
            {
              # VictoriaMetrics behind the built-in Prometheus type; the
              # dashboards under ./_grafana-dashboards/ reference this uid.
              name = "VictoriaMetrics";
              uid = "prometheus";
              type = "prometheus";
              access = "proxy";
              url = endpoints.victoriametrics.url;
              isDefault = true;
              # Tell Grafana the scrape interval so $__rate_interval
              # stays >= 4 * 30s = 2m (always wide enough for rate()).
              jsonData.timeInterval = "30s";
            }
            {
              name = "VictoriaLogs";
              uid = "victorialogs";
              type = "victoriametrics-logs-datasource";
              access = "proxy";
              url = endpoints.victorialogs.url;
            }
            {
              name = "Alertmanager";
              uid = "alertmanager";
              type = "alertmanager";
              access = "proxy";
              url = endpoints.alertmanager.url;
              jsonData.implementation = "prometheus";
            }
          ];
          dashboards.settings.providers = [
            {
              name = "homelab";
              type = "file";
              folder = "Homelab";
              updateIntervalSeconds = 30;
              allowUiUpdates = false;
              options.path = "${dashboardsDir}";
              options.foldersFromFilesStructure = true;
            }
          ];
        };
      };

      # ========== Caddy route ==========
      # Grafana speaks OIDC natively, so no forward_auth here. The
      # generated Authentik application binding still pins the launcher tile
      # to the Infrastructure group; this route is the destination of the
      # OIDC redirect.
      myCaddy.apps.grafana = {
        host = grafanaHost;
        upstream.port = grafanaPort;
      };
    };
}
