# Valheim dedicated server (ghcr.io/community-valheim-tools/valheim-server
# container). Gameplay is UDP and there is no web UI to put behind
# Caddy/Authentik.
#
# This file is the module contract: the `myValheim` option surface, the per-app
# secrets, the container declaration, the host firewall rule, and the module
# registration. The three implementation components live beside it in
# `_valheim/` and are merged back in below:
#
#   _valheim/paths.nix          /run + /var/lib paths and join-code timing
#                               constants shared between the components.
#   _valheim/metrics.nix        node_exporter textfile collector, the per-unit
#                               journald rate cap, the vmalert rule group, the
#                               relay-counter app-state. Always merged.
#   _valheim/joincode.nix       crossplay join-code notifier + watchdog. Merged
#                               only when `crossplay` is set.
#   _valheim/player-notify.nix  player-presence notifier + roster. Merged only
#                               when `playerNotify` is set.
#
# The operational runbook — crossplay mechanics, PlayFab join-code failure
# modes, peer-relay stalls, the memory/RESTART_CRON evidence, the GetPublicIP
# log runaway, mods, and a table of every environment variable the image
# accepts — is `_valheim/README.md`. Option descriptions that say "at the top
# of this file" mean the sections summarised below.
#
# ## Two instances
#
# `myValheim` is what makes the two servers differ. Both run crossplay: each
# reaches PlayFab outbound and players arrive over that relay, so there is no
# inbound listening surface and the game UDP ports stay shut. What keeps them
# apart is `gamePort` — amos1 on the image's default 2456, hpp-1 on 2466.
# Both post join codes to a players'-visible channel (`joincodeWebhookSecret`,
# a per-host sops key); a host can be dropped to a dev-only alerts channel the
# same way if its codes shouldn't reach players. Either host can drop to the
# Steam backend (`crossplay = false`) without moving its port.
#
# ## Crossplay
#
# `CROSSPLAY=true` swaps the networking backend from Steam matchmaking to
# PlayFab Party: non-Steam clients (console, Microsoft Store) can join, and
# traffic is relayed so a client outside the LAN needs no port-forward — at the
# cost of losing connect-by-address entirely (everyone joins by the 6-digit
# join code, which rotates on every restart). Full tradeoff, and the
# player-facing peer-relay cost, in `_valheim/README.md`.
#
# ## Endpoint exclusivity: one game port per server per public IP
#
# A PlayFab join code resolves to a network endpoint, not a server identity,
# and this container runs `--network=host`. Two hosts behind one NAT on the
# same game port register the identical `<public-ip>:<port>` and silently
# answer each other's codes. That holds whichever backend each runs — a
# Steam-backend server registers a PlayFab lobby too — so every concurrently
# running host behind a public IP needs its own `gamePort`. Full account in
# `_valheim/README.md`.
#
# ## Mods and dev experiments (BepInEx, server arguments)
#
# `myValheim.bepinex = true` has the image install BepInEx; `bepinexPlugins`
# selects pinned plugin packages from `availablePlugins`, which
# `_valheim/bepinex-materialize.sh` installs into a Nix-managed subtree of
# /config/bepinex before every container start. `worldModifiers` sets the
# difficulty preset and modifiers, validated at eval time; `serverArgs`
# passes any other verified game argument. hpp-1 declares its experiments
# in its host file. Dev runs the same crossplay backend as prod, so a mod
# that misbehaves on PlayFab shows it there — but under a handful of peers,
# not prod's load. See "Mods and dev experiments" in `_valheim/README.md`.
#
#   _valheim/bepinex-plugins.nix     pinned plugin packages + their layout.
#   _valheim/bepinex-materialize.sh  the pre-start installer.
_: {
  flake.modules.nixos.valheim =
    {
      config,
      lib,
      pkgs,
      hostSpec,
      ...
    }:
    let
      cfg = config.myValheim;

      # Bump to reseed. WORLD_NAME is the basename of the world's .db/.fwl in
      # /config/worlds_local; the image generates a fresh map whenever that
      # basename has no save behind it. So incrementing this starts a brand
      # new world on next container start — the intended mechanism for
      # wiping and re-rolling. New biomes from a game update only generate in
      # terrain a world has never streamed in, which is the usual reason to
      # bump.
      #
      # Deliberately one value rather than a hostSpec option: a reseed is a
      # "start over" decision, so a bump reseeds both hosts' worlds. The
      # hostName prefix keeps them distinct saves and dev's is scratch; what
      # keeps players out of the dev copy is "Endpoint exclusivity" in the
      # header, not separate generations.
      #
      # The old world's files are *not* deleted — they stay in
      # /var/lib/containers/valheim/config/worlds_local (and in restic) under
      # the previous name, so a bump is reversible by reverting this number.
      # Delete them by hand once you're sure you don't want them back.
      worldGeneration = 2;
      worldName = "${hostSpec.hostName}-g${toString worldGeneration}";

      paths = import ./_valheim/paths.nix;
      metrics = import ./_valheim/metrics.nix {
        inherit
          lib
          pkgs
          config
          cfg
          paths
          ;
      };
      joincode = import ./_valheim/joincode.nix { inherit pkgs config paths; };
      player = import ./_valheim/player-notify.nix { inherit pkgs config paths; };

      # `-modifier` names (as spelled in the dedicated server manual) and
      # their accepted values, per `worldModifiers` field. The game parses
      # both halves case-insensitively, but it accepts any
      # WorldModifierOption for any modifier and only logs when the slider
      # has no such step — so the per-modifier lists are the real check.
      worldModifierValues = {
        combat = {
          name = "Combat";
          values = [
            "veryeasy"
            "easy"
            "hard"
            "veryhard"
          ];
        };
        deathPenalty = {
          name = "DeathPenalty";
          values = [
            "casual"
            "veryeasy"
            "easy"
            "hard"
            "hardcore"
          ];
        };
        resources = {
          name = "Resources";
          values = [
            "muchless"
            "less"
            "more"
            "muchmore"
            "most"
          ];
        };
        raids = {
          name = "Raids";
          values = [
            "none"
            "muchless"
            "less"
            "more"
            "muchmore"
          ];
        };
        portals = {
          name = "Portals";
          values = [
            "casual"
            "hard"
            "veryhard"
          ];
        };
      };

      # Preset first: it clears every world modifier before applying its
      # own, so a `-modifier` or `-setkey` placed ahead of it would be
      # wiped on the same start.
      worldModifierArgs =
        let
          wm = cfg.worldModifiers;
        in
        lib.optionals (wm.preset != null) [
          "-preset"
          wm.preset
        ]
        ++ lib.concatLists (
          lib.mapAttrsToList (
            field: m:
            lib.optionals (wm.${field} != null) [
              "-modifier"
              m.name
              wm.${field}
            ]
          ) worldModifierValues
        )
        ++ lib.concatMap (k: [
          "-setkey"
          k
        ]) (lib.unique wm.setKeys);
      serverArgv = worldModifierArgs ++ cfg.serverArgs;

      # Flags valheim-server (in the image) always passes itself, plus the
      # ones a typed option owns: -crossplay (`crossplay`) and the world
      # modifier flags (`worldModifiers`, which -resetmodifiers would
      # silently undo). Rejected in `serverArgs`, compared lowercased
      # because the game lowercases each flag before matching it.
      imageOwnedArgs = [
        "-nographics"
        "-batchmode"
        "-name"
        "-port"
        "-world"
        "-public"
        "-password"
        "-crossplay"
        "-preset"
        "-modifier"
        "-setkey"
        "-resetmodifiers"
      ];
      # Nonempty, and nothing the image's unquoted `$SERVER_ARGS` would split
      # or glob-expand.
      badServerArgs = lib.filter (
        t: builtins.match "[^[:space:]*?[]+" t == null || lib.elem (lib.toLower t) imageOwnedArgs
      ) cfg.serverArgs;

      networkingPluginGuids = with cfg.availablePlugins; [
        betterNetworking10.guid
        firesGhettoNetworking.guid
      ];
      selectedNetworkingPlugins = lib.filter (
        p: lib.elem (p.guid or null) networkingPluginGuids
      ) cfg.bepinexPlugins;

      # One tree for the materializer. buildEnv fails the build when two
      # plugins ship the same path, rather than letting one silently win.
      bepinexPluginTree = pkgs.buildEnv {
        name = "valheim-bepinex-plugins";
        paths = cfg.bepinexPlugins;
      };
      bepinexMaterialize = pkgs.writeShellApplication {
        name = "valheim-bepinex-materialize";
        runtimeInputs = with pkgs; [
          coreutils
          findutils
          gnused
        ];
        text = builtins.readFile ./_valheim/bepinex-materialize.sh;
      };
    in
    {
      options.myValheim = {
        enable = lib.mkEnableOption ''
          the Valheim dedicated server container.

          Gated on an option rather than on the import site because this
          module ships via `commonApps` in ../profiles/server-apps.nix,
          which also covers tests-server — and making the quarterly
          recovery-drill VM download 1.5 GB of steamcmd and run a game
          server is pure cost. The two real servers opt in from their host
          files, which also puts "does this host run Valheim, and with
          crossplay?" in one place instead of split across the profile and
          a host module.
        '';

        crossplay = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Run on Microsoft's PlayFab Party relay (`CROSSPLAY=true`)
            instead of the Steam backend. See "Crossplay" and "Endpoint
            exclusivity" at the top of this file for the full tradeoff.

            Selects the backend only — the firewall rule and the join-code
            notifier/watchdog follow it, the game port does not. Two hosts
            behind one NAT are kept apart by `gamePort`, whichever backend
            each runs.

            `true` gets non-Steam clients (console, Microsoft Store) and
            needs no inbound port-forward, at the cost of losing
            connect-by-address entirely. `false` opens the game UDP ports
            on the host firewall and players join by typing
            `<host-lan-ip>:<gamePort>`, Steam clients only. Defaults to
            `false`, the image's own default.
          '';
        };

        joincodeWebhookSecret = lib.mkOption {
          type = lib.types.str;
          default = "valheim/discord_webhook";
          example = "discord/alerts_webhook";
          description = ''
            Key in this host's sops file holding the Discord webhook that
            valheim-joincode-notify and valheim-joincode-watchdog post to.
            Only read when `crossplay` is set.

            A key name rather than a toggle so that a second crossplay
            host can keep its join codes out of the players' channel
            without losing the notifier: the watchdog's re-registration
            loop refuses to run unless the notifier is active, so dropping
            the unit would take detection and recovery with it. Point this
            at a dev-only channel by naming a key here and setting it in
            that host's sops file (`task secrets:edit:<host>`; a Discord
            webhook URL is pasted in, not generated, so this is not a
            `task secrets:secret` case).

            A key another module also declares (e.g. alertmanager's
            `discord/alerts_webhook`) is fine — sops-nix merges the two
            declarations and each module's `restartUnits` accumulate.
          '';
        };

        gamePort = lib.mkOption {
          type = lib.types.port;
          default = 2456;
          description = ''
            UDP game port (`SERVER_PORT`). The query port is always this
            + 1 — the image derives `SERVER_QUERY_PORT=$((SERVER_PORT + 1))`
            and offers no separate knob. 2456 is the image's default.

            **Every concurrently running Valheim host behind the same
            public IP needs a distinct value, regardless of `crossplay`.**
            What a PlayFab lobby advertises is `<public-ip>:<gamePort>`,
            a join code resolves to that endpoint, and a Steam-backend
            server registers a lobby too — so two hosts on one port
            answer each other's codes (2026-09-11 with both on crossplay,
            2026-09-21 with one on Steam). This module cannot check that
            across separate host evaluations; the host files carry the
            assignments side by side for that reason. See "Endpoint
            exclusivity" at the top of this file.
          '';
        };

        worldModifiers =
          let
            stickyNote = ''
              Saved into the world (its starting keys, in the world
              metadata file), so unsetting this does not undo it on its
              own. With `preset`
              set the next start re-applies the whole declaration, since
              a preset clears every modifier first; without one, roll
              back with a single start on `preset = "normal"`, then
              unset that too.
            '';
          in
          {
            preset = lib.mkOption {
              type = lib.types.nullOr (
                lib.types.enum [
                  "normal"
                  "casual"
                  "easy"
                  "hard"
                  "hardcore"
                  "immersive"
                  "hammer"
                ]
              );
              default = null;
              example = "hard";
              description = ''
                World difficulty preset (`-preset`). Clears every other
                world modifier before applying its own, so the module
                renders it ahead of the `-modifier`/`-setkey` tokens and
                those refine it.

                ${stickyNote}
              '';
            };

            setKeys = lib.mkOption {
              type = lib.types.listOf (
                lib.types.enum [
                  "nobuildcost"
                  "playerevents"
                  "passivemobs"
                  "nomap"
                ]
              );
              default = [ ];
              example = [ "nomap" ];
              description = ''
                Checkbox world modifiers, one `-setkey <key>` each. The
                game adds any string here as a world key without a log
                line or an error, so this list is the only check.

                ${stickyNote}
              '';
            };
          }
          // lib.mapAttrs (
            _: m:
            lib.mkOption {
              type = lib.types.nullOr (lib.types.enum m.values);
              default = null;
              description = ''
                `-modifier ${m.name} <value>`, applied after
                `preset`.${lib.optionalString (m.name == "Resources") " This is the drop-rate knob."}

                ${stickyNote}
              '';
            }
          ) worldModifierValues;

        serverArgs = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [
            "-saveinterval"
            "900"
          ];
          description = ''
            Extra valheim_server argv tokens, appended after the ones the
            image builds itself and after `worldModifiers`. Rendered,
            together with `worldModifiers`, as the image's `SERVER_ARGS`
            only when nonempty, so a host that sets nothing keeps an
            unchanged unit (an empty `SERVER_ARGS` would still rewrite it
            and restart the server, rotating the join code).

            One list element is one argv token. The image expands
            `$SERVER_ARGS` unquoted, so a token holding whitespace or a
            glob character would be split or expanded; an assertion
            rejects those instead of letting the argv differ from the
            declaration. It also rejects the flags the image already
            passes (`-name`, `-port`, `-world`, `-public`, `-password`,
            `-crossplay`, …) and the world modifier flags (`-preset`,
            `-modifier`, `-setkey`, `-resetmodifiers`) — those have
            typed options or come from the module, and a second copy
            would leave which one wins up to the game's parser.

            Only for arguments the server binary is verified to accept;
            see "Mods and dev experiments" in `_valheim/README.md`.
          '';
        };

        bepinex = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Have the image install BepInEx (the framework, from its own
            Thunderstore lookup) and load plugins from /config/bepinex on
            next container start. Required by `bepinexPlugins`; on its
            own it also allows unmanaged local exploration by dropping a
            DLL straight into
            /var/lib/containers/valheim/config/bepinex/plugins/. See the
            "Mods" section at the top of this file, including why a mod
            that works on dev is not thereby cleared for prod's player
            load.
          '';
        };

        bepinexPlugins = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ ];
          example = lib.literalExpression ''
            [
              (config.myValheim.availablePlugins.betterNetworking10.override {
                settings."02 - Networking"."Queue Size" = "KB64";
              })
            ]
          '';
          description = ''
            Nix-built plugin trees installed into the container before it
            starts — the reviewable alternative to hand-dropped DLLs.
            Each package uses the layout documented in
            `_valheim/bepinex-plugins.nix`; `availablePlugins` holds the
            pinned ones. Removing an entry removes its files and its
            declared config on the next start, and nothing outside the
            managed subtree is touched (see
            `_valheim/bepinex-materialize.sh` for exactly what is owned).

            Requires `bepinex`. At most one networking plugin
            (BetterNetworking10, FiresGhettoNetworking) at a time — both
            patch ZDO send pacing, and a combined result would say
            nothing about either.
          '';
        };

        availablePlugins = lib.mkOption {
          type = lib.types.attrsOf lib.types.package;
          readOnly = true;
          default = import ./_valheim/bepinex-plugins.nix { inherit lib pkgs; };
          defaultText = lib.literalMD "the pinned packages in `_valheim/bepinex-plugins.nix`";
          description = ''
            Pinned BepInEx plugin packages for `bepinexPlugins`. Each is
            overridable: `.override { settings = { <section>.<key> = …; }; }`
            renders that plugin's BepInEx config. Published as an option
            so a host can select from it and so `task hashes` can reach
            each `src` by flake attribute.
          '';
        };

        playerNotify = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Post player join/leave to the `valheim/player_webhook`
            Discord channel.

            Unlike `valheim-joincode-notify`, this is a channel-noise
            choice and not a backend requirement — the journal lines it
            keys off (`Got character ZDOID`, `Destroying abandoned non
            persistent zdo`) are emitted identically on the Steam
            backend. Turned off on the dev instance because the audience
            for a mod-test server is whoever is at the terminal, and its
            join/leave traffic in the players' channel is noise. If dev
            traffic is ever wanted, point `valheim/player_webhook` in
            that host's sops file at a different channel
            (`task secrets:edit:<host>`) and flip this back on.
          '';
        };
      };

      config = lib.mkIf cfg.enable (
        lib.mkMerge [
          {
            assertions = [
              {
                assertion = badServerArgs == [ ];
                message = "myValheim.serverArgs: ${
                  lib.concatMapStringsSep ", " builtins.toJSON badServerArgs
                } — each entry must be one nonempty argv token with no whitespace or glob characters, and not a flag the image already passes or a typed option owns (${lib.concatStringsSep " " imageOwnedArgs}).";
              }
              {
                assertion = cfg.bepinexPlugins == [ ] || cfg.bepinex;
                message = "myValheim.bepinexPlugins is set but myValheim.bepinex is false — the image would not load BepInEx, so the plugins would sit on disk doing nothing.";
              }
              {
                assertion = lib.length selectedNetworkingPlugins <= 1;
                message = "myValheim.bepinexPlugins: select at most one networking plugin (BetterNetworking10 or FiresGhettoNetworking); both patch ZDO send pacing.";
              }
            ];

            myObservability.monitoredSystemdUnits = [
              "podman-valheim"
              "valheim-joincode-(notify|watchdog)"
            ];

            myRecovery.apps.valheim = {
              kind = "volume";
              order = 300;
              units = [ "podman-valheim.service" ];
              stateRefs = [
                {
                  kind = "container";
                  name = "valheim";
                }
              ];
            };

            sops = {
              # `optionalAttrs` rather than declaring all three unconditionally.
              # A secret with no consumer is still decrypted to /run on every
              # activation, and its `restartUnits` would name a unit that does
              # not exist on that host.
              #
              # Both webhook keys are present in every host's sops file
              # regardless of the toggles, so flipping one back on needs no
              # `task secrets:*` run.
              secrets = {
                "valheim/server_password" = {
                  inherit (hostSpec) sopsFile;
                };
              }
              // lib.optionalAttrs cfg.crossplay {
                # Named by `joincodeWebhookSecret`, so on a host that points
                # it at a key another module also declares (e.g.
                # alertmanager's `discord/alerts_webhook`) this merges with
                # that key's other declaration.
                #
                # Read by path in the notifier's script, not through a
                # template, so `restartUnits` lives on the secret (the
                # direct-consumption exception in docs/agents/app-state.md).
                ${cfg.joincodeWebhookSecret} = {
                  inherit (hostSpec) sopsFile;
                  # Only the follower, deliberately. valheim-joincode-watchdog
                  # reads this same secret, but it is a oneshot fired by a 1m
                  # timer — it re-reads the file on every tick, so there is no
                  # long-lived process holding a stale value and nothing for a
                  # restart to fix. Adding it here would bounce a unit that is
                  # not running.
                  restartUnits = [ "valheim-joincode-notify.service" ];
                };
              }
              // lib.optionalAttrs cfg.playerNotify {
                # A second key rather than reusing `discord_webhook`, even if
                # both hold the same URL: join codes and player join/leave are
                # different feeds, so each can be repointed with
                # `task secrets:edit:<host>` alone. Same direct-consumption
                # exception as above.
                "valheim/player_webhook" = {
                  inherit (hostSpec) sopsFile;
                  restartUnits = [ "valheim-player-notify.service" ];
                };
              };

              # restartUnits on the template, not the secret — see
              # docs/agents/app-state.md.
              templates."valheim.env" = {
                content = ''
                  SERVER_PASS=${config.sops.placeholder."valheim/server_password"}
                '';
                restartUnits = [ "podman-valheim.service" ];
              };
            };

            # No `port` — valheim uses `--network=host`, so nothing is published
            # on 127.0.0.1 and there is no caddy route; inbound reachability is
            # the host firewall block below, on a Steam-backend host only.
            # linuxServer drives the in-image PUID/PGID drop.
            myContainerApp.valheim = {
              linuxServer = true;
              stateDirs = [
                "/var/lib/containers/valheim"
                "/var/lib/containers/valheim/config"
                "/var/lib/containers/valheim/cache"
              ];
            };

            # Inbound game ports — only on a Steam-backend host.
            #
            # Under crossplay the client cannot connect by LAN or loopback
            # address at all, and outbound relay traffic to PlayFab needs no
            # inbound rule, so opening these ports would be exposure that buys
            # nothing.
            #
            # `gamePort` is the game port and `gamePort + 1` its query port.
            # Upstream documents a third port and its compose files open it,
            # but that one is PlayFab's and a Steam-backend server never binds
            # it (checked with `ss -ulnp`), so only the bound pair is opened.
            #
            # Deliberately not interface-scoped. The audience is LAN clients
            # and tailnet clients, and the latter arrive over behemoth's subnet
            # route as ordinary LAN traffic (see the tailnet DNS/routing
            # topology notes) — so one rule covers both, and the NAT is still
            # the boundary against the internet. Nothing is port-forwarded.
            networking.firewall.allowedUDPPortRanges = lib.optionals (!cfg.crossplay) [
              {
                from = cfg.gamePort;
                to = cfg.gamePort + 1;
              }
            ];

            virtualisation.oci-containers.containers.valheim = {
              # The GHCR image is canonical; Docker Hub `lloesche/valheim-server`
              # is only a legacy mirror with no semver tags, so don't switch to it.
              #
              # Tolerable that updates land as soon as Renovate sees them: the
              # container self-updates the game on its own UPDATE_CRON anyway, so
              # the image tag is only the wrapper.
              # renovate: datasource=docker depName=ghcr.io/community-valheim-tools/valheim-server
              image = "ghcr.io/community-valheim-tools/valheim-server:1.4.1@sha256:f34d67ba8023e343b10ffda0144759a8c8d986f276510460315a01051bed8a6d";
              volumes = [
                "/var/lib/containers/valheim/config:/config"
                "/var/lib/containers/valheim/cache:/opt/valheim"
              ];
              environment = {
                # Both derive from hostSpec.hostName + worldGeneration (see the
                # `let` at the top of the module) so hpp-1 and amos1 don't share a
                # server identity or a world save name. SERVER_NAME is what the
                # join-code notifier puts in the Discord message, so it wants to
                # say which host it is.
                SERVER_NAME = "${worldName}-valheim";
                WORLD_NAME = worldName;
                # SERVER_PUBLIC=false keeps the server out of the public
                # community browser. Joining is by 6-digit join code (see
                # the crossplay notes at the top of this file) — the code is
                # a PlayFab session lookup and is independent of the browser
                # listing, so unlisted + join-code is the minimum-exposure
                # combination that still lets a console player in.
                #
                # It does *not* suppress the game's public-IP lookup, so it is
                # not a mitigation for the GetPublicIP logging loop (README
                # "GetPublicIP log-rate runaway").
                SERVER_PUBLIC = "false";
                # Switch the networking backend from Steam to PlayFab so
                # non-Steam clients can join and traffic is relayed rather
                # than requiring an inbound port-forward. See the crossplay
                # block at the top of this file for the LAN-join tradeoff.
                CROSSPLAY = lib.boolToString cfg.crossplay;
                # Per host, independent of the backend, so the hosts' PlayFab
                # lobbies carry different endpoints. See `myValheim.gamePort`.
                SERVER_PORT = toString cfg.gamePort;

                # Weekly rather than upstream's daily default — every restart
                # rotates the join code, and the metrics say the daily clean
                # slate was insurance against a leak that isn't there. Evidence
                # in README "Restart cadence vs. the join code".
                #
                # This is the container's own crontab, not a systemd calendar
                # spec, and it runs in host local time: the oci-containers
                # wrapper in modules/system/oci-containers.nix sets
                # `TZ = config.time.timeZone` on every container. So Mondays
                # 05:10 America/Edmonton.
                #
                # `RESTART_IF_IDLE` (default true) skips rather than defers,
                # so a restart that lands on a populated server is lost until
                # the next occurrence, 14 days after the last restart. That is
                # acceptable because the RSS data says nothing depends on the
                # bounce happening.
                RESTART_CRON = "10 5 * * 1";

                # Drop the three stack-frame lines of the GetPublicIP wedge (README
                # "GetPublicIP log-rate runaway"). The loop emits five lines
                # per iteration; these three are pure noise, carrying no
                # incremental information after the first occurrence, so this cuts
                # the flood by 60% without losing a single diagnostic.
                #
                # The two informative lines are kept on purpose, because the flood
                # is also the detector: `JournalLogRateHigh` fires on journald
                # event rate, so filtering all five would make the wedge silent and
                # nothing else would notice it. The ~160/s that survives still clears the 50/s
                # threshold comfortably, so detection is unchanged while the burn
                # rate drops 2.5x. Filtering the remaining
                # "Could not extract valid IP address" line would take this to 80%
                # and is a one-line addition — but it trades away that detection,
                # so make it deliberately, not as a drive-by.
                #
                # Matching is case-sensitive substring (valheim-logfilter is Go,
                # `strings.Contains`). The suffix after the prefix is just a unique
                # name. Do NOT reach for the `ON_VALHEIM_LOG_FILTER_*` hook
                # variants here: runHook does exec.Command("/bin/bash", "-c", ...)
                # per matching line, so at this rate the mitigation would cost far
                # more than the logging it replaces.
                VALHEIM_LOG_FILTER_CONTAINS_GetPublicIPCheckDisposed = "at System.Net.Http.HttpClient.CheckDisposedOrStarted";
                VALHEIM_LOG_FILTER_CONTAINS_GetPublicIPSetTimeout = "at System.Net.Http.HttpClient.set_Timeout";
                VALHEIM_LOG_FILTER_CONTAINS_GetPublicIPFrame = "at ZNet.<GetPublicIP>g__DownloadStringAsync";
              }
              // lib.optionalAttrs cfg.bepinex {
                # Install BepInEx on next start so plugins under
                # /config/bepinex/plugins load — the Nix-managed subtree from
                # `bepinexPlugins` and anything dropped by hand. See the
                # "Mods" section at the top of this file.
                #
                # Set only when true, rather than always emitting
                # `BEPINEX = "false"` (the image's default). The var is part of
                # the generated unit, so emitting it unconditionally would
                # rewrite podman-valheim.service on a host without BepInEx and
                # bounce it for no behavioural reason — rotating the join code
                # out from under every player holding one.
                BEPINEX = "true";
              }
              // lib.optionalAttrs (serverArgv != [ ]) {
                # Same reasoning as BEPINEX: absent rather than empty when
                # unset, so a host that sets nothing keeps its unit. The assertion
                # above and the `worldModifiers` enums guarantee the
                # space-join round-trips through the image's unquoted
                # expansion token for token.
                SERVER_ARGS = lib.concatStringsSep " " serverArgv;
              };
              environmentFiles = [ config.sops.templates."valheim.env".path ];
              extraOptions = [ "--network=host" ];
            };

            # Install `bepinexPlugins` into /config/bepinex ahead of every
            # container start; the image then syncs it into the BepInEx
            # install. Gated on `bepinex` rather than on a nonempty list so
            # that removing the last plugin still runs one more pass and
            # cleans up after it. A changed plugin set changes this line,
            # so a deploy restarts the server with the new tree.
            systemd.services.podman-valheim.serviceConfig.ExecStartPre = lib.mkIf cfg.bepinex [
              (lib.escapeShellArgs [
                (lib.getExe bepinexMaterialize)
                bepinexPluginTree
                "/var/lib/containers/valheim/config/bepinex"
                (toString hostSpec.serverUid)
                (toString hostSpec.serverGid)
              ])
            ];
          }
          metrics
          (lib.mkIf cfg.crossplay joincode)
          (lib.mkIf cfg.playerNotify player)
        ]
      );
    };
}
