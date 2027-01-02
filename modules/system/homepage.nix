# Homepage - dashboard / launcher (https://gethomepage.dev)
# Native services.homepage-dashboard from nixpkgs (DynamicUser systemd
# unit), not a container.
#
# App entries are *distributed*: each app module sets one
# `myHomepage.tiles.<name> = { group; href; icon; description; ... }`
# entry. The option is declared inline below; this module groups the
# accumulated tiles by `group`, sorts each group by (weight,
# displayName), and feeds the result into the upstream
# `services.homepage-dashboard.services` list-of-single-key shape.
#
# No auth in front of homepage — a deliberate, accepted risk, re-confirmed
# in the 2026-08-26 service-exposure audit. Per-app links go to apps that
# gate their own access (Authentik OIDC or forward_auth).
#
# This page is not link metadata only. Unauthenticated, it renders:
#   - host CPU / memory / disk for this server (the `widgets` block below)
#   - live queue + library activity for jellyfin, lidarr, prowlarr, radarr,
#     sabnzbd, seerr, sonarr (tiles that declare a `widget`)
#   - the internal hostname map, including behemoth's admin URL
#
# Anything added here is readable by anyone who can reach Caddy on this
# host — which includes recipients of a tailnet node share, not just the
# home network. Weigh new tiles and widgets accordingly.
_: {
  flake.modules.nixos.homepage =
    {
      config,
      hostSpec,
      lib,
      ...
    }:
    let
      homepageHost = "homepage.${hostSpec.serverDomain}";
      homepagePort = 8082;
      inherit (hostSpec.siteInventory) router nas;
      # Every declared reader; homepage renders the lot, since each one
      # exists precisely because some widget on this dashboard wants it.
      credentialNames = lib.attrNames config.myRuntimeCredentials.readers;
      hasCredentials = credentialNames != [ ];
    in
    {
      options.myHomepage = {
        tiles = lib.mkOption {
          default = { };
          description = ''
            Flat per-tile attrset. Each entry becomes one tile under the
            named `group`. Sort within a group is by `weight` (low to
            high), then alphabetical by `displayName`. Group display
            order is controlled by services.homepage-dashboard.settings.layout
            below.
          '';
          type = lib.types.attrsOf (
            lib.types.submodule (
              { name, ... }:
              {
                options = {
                  group = lib.mkOption {
                    type = lib.types.str;
                    description = ''
                      Layout group this tile appears under (e.g.
                      "Consumption", "Acquisition", "Infrastructure").
                      Required: no implicit default.
                    '';
                  };
                  displayName = lib.mkOption {
                    type = lib.types.str;
                    default = name;
                    description = "Label shown on the tile. Defaults to the attribute name.";
                  };
                  href = lib.mkOption {
                    type = lib.types.str;
                    description = "URL the tile links to.";
                  };
                  icon = lib.mkOption {
                    type = lib.types.str;
                    description = ''
                      Icon — either a dashboard-icons slug (e.g. `sonarr`)
                      or a full URL to an image.
                    '';
                  };
                  description = lib.mkOption {
                    type = lib.types.str;
                    description = "Short blurb shown beneath the tile label.";
                  };
                  weight = lib.mkOption {
                    type = lib.types.int;
                    default = 0;
                    description = ''
                      Sort weight within the group. Lower values render
                      first. Ties break alphabetically by displayName.
                    '';
                  };
                  widget = lib.mkOption {
                    type = lib.types.nullOr (
                      lib.types.submodule {
                        options = {
                          type = lib.mkOption {
                            type = lib.types.str;
                            example = "sonarr";
                            description = "Homepage widget type, e.g. `sonarr` or `jellyseerr`.";
                          };
                          url = lib.mkOption {
                            type = lib.types.str;
                            example = "http://localhost:8989";
                            description = ''
                              Base URL homepage's server queries for the
                              widget data; resolved on this host, so
                              `localhost` reaches a local listener.
                            '';
                          };
                          version = lib.mkOption {
                            type = lib.types.nullOr lib.types.int;
                            default = null;
                            example = 2;
                            description = ''
                              Widget API version passed as `version` in the
                              rendered services.yaml; `null` omits it and
                              keeps the widget type's default.
                            '';
                          };
                          key = lib.mkOption {
                            type = lib.types.nullOr lib.types.str;
                            default = null;
                            example = "{{HOMEPAGE_VAR_SONARR_API_KEY}}";
                            description = ''
                              API key for the widget's backend. Set a
                              `{{HOMEPAGE_VAR_<NAME>}}` reference and
                              register the matching reader under
                              `myRuntimeCredentials.readers`, never a
                              literal key: this value lands in the
                              world-readable Nix store.
                            '';
                          };
                          fields = lib.mkOption {
                            type = lib.types.nullOr (lib.types.listOf lib.types.str);
                            default = null;
                            example = [
                              "movies"
                              "series"
                            ];
                            description = ''
                              Subset of the widget type's fields to show,
                              in order. `null` shows the type's defaults.
                            '';
                          };
                          enableBlocks = lib.mkOption {
                            type = lib.types.nullOr lib.types.bool;
                            default = null;
                            description = "`jellyfin` widget: show the library count blocks.";
                          };
                          enableNowPlaying = lib.mkOption {
                            type = lib.types.nullOr lib.types.bool;
                            default = null;
                            description = "`jellyfin` widget: show active playback sessions.";
                          };
                          enableMediaControl = lib.mkOption {
                            type = lib.types.nullOr lib.types.bool;
                            default = null;
                            description = ''
                              `jellyfin` widget: show playback controls on
                              sessions. Any viewer of this unauthenticated
                              page can use them.
                            '';
                          };
                        };
                      }
                    );
                    default = null;
                    description = ''
                      Optional homepage widget block emitted on this tile.
                      Unset (`null`) keys are omitted from the rendered
                      services.yaml. The key set is closed so a misspelt
                      or mistyped key fails evaluation; a widget type that
                      needs another key gets it declared here. See
                      https://gethomepage.dev/widgets/.
                    '';
                  };
                };
              }
            )
          );
        };
      };

      config = {
        # DynamicUser: its StateDirectory holds no user-authored state — all
        # configuration is generated from Nix into /etc/homepage-dashboard
        # and cache lives elsewhere — so it is disposable. See myAppStateAudit
        # in modules/system/app-state.nix.
        myAppStateAudit.exemptions.homepage-dashboard = {
          unit = "homepage-dashboard.service";
          directories = [ "/var/lib/private/homepage-dashboard" ];
          disposition = "disposable";
          reason = "Configuration is generated from Nix into /etc/homepage-dashboard and cache lives elsewhere; the StateDirectory holds no user-authored state.";
        };

        services.homepage-dashboard = {
          enable = true;
          listenPort = homepagePort;
          allowedHosts = homepageHost;

          settings = {
            title = "Ian's homelab";
            theme = "dark";
            color = "slate";
            background = {
              image = "https://cdnb.artstation.com/p/assets/images/images/006/897/659/large/mikael-gustafsson-wallpaper-mikael-gustafsson.jpg";
              blur = "sm";
              saturate = 50;
              brightness = 50;
              opacity = 50;
            };
            useEqualHeights = true;
            # Pin group order; groups present in services but missing
            # from layout still render, just appended after.
            layout = [
              {
                Consumption = {
                  header = true;
                  style = "row";
                  columns = 4;
                };
              }
              {
                Requests = {
                  header = true;
                  style = "row";
                  columns = 4;
                };
              }
              {
                Home = {
                  header = true;
                  style = "row";
                  columns = 4;
                };
              }
              {
                Acquisition = {
                  header = true;
                  style = "row";
                  columns = 4;
                };
              }
              {
                Infrastructure = {
                  header = true;
                  style = "row";
                  columns = 4;
                };
              }
            ];
          };

          widgets = [
            {
              resources = {
                cpu = true;
                memory = true;
                disk = "/";
              };
            }
            {
              datetime = {
                text_size = "xl";
                format.timeStyle = "short";
              };
            }
            {
              # Calgary
              openmeteo = {
                latitude = 50.97;
                longitude = -114.01;
                timezone = "America/Edmonton";
                units = "metric";
                cache = 5;
              };
            }
          ];

          services =
            # Group tiles by `group`, sort within each group by (weight,
            # displayName), then collapse to the list-of-single-key-map
            # shape the upstream module expects. mapAttrsToList yields
            # groups in alphabetical order; settings.layout above pins
            # display order.
            let
              tiles = lib.attrValues (
                lib.mapAttrs (name: tile: tile // { _name = name; }) config.myHomepage.tiles
              );
              byGroup = builtins.groupBy (t: t.group) tiles;
              sortedGroup =
                items:
                lib.sort (
                  a: b: if a.weight != b.weight then a.weight < b.weight else a.displayName < b.displayName
                ) items;
              tileToEntry = t: {
                ${t.displayName} = {
                  inherit (t) href icon description;
                }
                // lib.optionalAttrs (t.widget != null) {
                  widget = lib.filterAttrs (_: v: v != null) t.widget;
                };
              };
            in
            lib.mapAttrsToList (group: items: {
              ${group} = map tileToEntry (sortedGroup items);
            }) byGroup;

        };

        # cpu widget needs ProcSubset=all and the upstream module already
        # flips that based on widgets[].resources.cpu, so nothing to do
        # here. Logging goes to journal -> vector -> victorialogs via
        # the default "LOG_TARGETS=stdout" the upstream module sets.

        # Widget credentials. Homepage needs the API keys the *arrs,
        # sabnzbd and jellyfin generate for themselves, and those live in
        # each app's own config file rather than sops. The reader
        # machinery is shared (modules/system/runtime-credentials.nix)
        # because shelfmark pulls from the same registry; homepage just
        # subscribes to every declared reader, since each one exists for
        # a widget on this dashboard. `HOMEPAGE_VAR_` is homepage's
        # required prefix on anything substituted into widget config,
        # which is why the readers are registered under the bare name
        # and prefixed here.
        myRuntimeCredentials.consumers.homepage = lib.mkIf hasCredentials {
          vars = credentialNames;
          envVarPrefix = "HOMEPAGE_VAR_";
          units = [ "homepage-dashboard.service" ];
        };

        services.homepage-dashboard.environmentFiles = lib.mkIf hasCredentials [
          config.myRuntimeCredentials.consumers.homepage.envFile
        ];

        myCaddy.apps.homepage = {
          host = homepageHost;
          upstream.port = homepagePort;
        };

        # Hard-wired network gear tiles. These aren't deployed by this
        # flake (they're appliances on the LAN) but live on the homepage
        # for convenience. Same option surface as every other tile.
        myHomepage.tiles = {
          pfsense = {
            group = "Infrastructure";
            displayName = "pfSense";
            href = router.webUrl;
            icon = "pfsense";
            description = "router";
          };
          laconia = {
            group = "Infrastructure";
            displayName = "Laconia";
            href = "http://${nas.address}";
            icon = "synology";
            description = "NAS";
          };
          blikvm = {
            group = "Infrastructure";
            displayName = "BliKVM";
            href = "http://blikvm.ipreston.net";
            icon = "pikvm";
            description = "KVM over IP";
          };
          # Same NAS as the Infrastructure tile above, surfaced again in
          # Home next to its photo app for day-to-day file access.
          laconia-home = {
            group = "Home";
            displayName = "Laconia";
            href = "http://${nas.address}";
            icon = "synology";
            description = "NAS";
          };
          synology-photos = {
            group = "Home";
            displayName = "Photos";
            href = nas.photosUrl;
            icon = "synology-photos";
            description = "Photo library";
          };
        };
      };
    };
}
