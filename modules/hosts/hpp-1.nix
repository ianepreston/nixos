# hpp-1 - Dev server
{
  inputs,
  hostSpecs,
  config,
  ...
}:
{
  flake.nixosConfigurations.hpp-1 = config.flake.lib.mkNixosHost {
    inherit inputs;
    hostSpec = hostSpecs.hpp-1;
    extraModules = [
      ./_hpp-1-hardware.nix
      inputs.disko.nixosModules.disko
      ./_hpp-1-disks.nix
    ]
    ++ (with inputs.self.modules.nixos; [
      intel-quicksync
      server
      server-apps
      # Route-only: fronts terra's Basalt server with TLS + authentik
      # (`myLlmGateway.backends` below). No inference runs here.
      llm-gateway
      # Imported here rather than via a profile so a future move to a
      # dedicated runner box is a one-line change. See #180.
      github-runner
      # Serves this store, CI outputs included, to the other hosts (#936).
      nix-cache-server
    ])
    ++ [
      {
        home-manager.sharedModules = with inputs.self.modules.homeManager; [
          ssh-homelan
        ];
        boot.loader = {
          systemd-boot.enable = true;
          efi.canTouchEfiVariables = true;
        };

        networking = {
          networkmanager.enable = true;
        };

        # Three CI runners so a PR's jobs, and concurrent PRs, stop
        # queueing behind one registration (#1307). Sized against hpp-1's
        # measured memory headroom; see the resource guard in
        # ../system/github-runner.nix before raising it.
        myGithubRunner.instances = 3;

        # Read-only SSH inspection for trusted agent sessions (#1583).
        # `status` still works for every unit; logs and history are withheld
        # for units whose logs carry credentials, client addresses or user
        # content: SSH/proxy/auth, databases/messaging, observability,
        # agent/native apps and app containers.
        myAgentObserve = {
          enable = true;
          withheldUnits = [
            "alertmanager.service"
            "authentik-ldap.service"
            "authentik-worker.service"
            "authentik.service"
            "bazarr.service"
            "bookorbit-follower.service"
            "caddy.service"
            "flaresolverr.service"
            "gatus.service"
            "grafana.service"
            "home-assistant.service"
            "homepage-dashboard.service"
            "jellyfin.service"
            "komga.service"
            "lidarr.service"
            "lubelogger.service"
            "matterjs-server.service"
            "miniflux.service"
            "mosquitto.service"
            "mysql.service"
            "omnigent.service"
            "paperless-consumer.service"
            "paperless-scheduler.service"
            "paperless-task-queue.service"
            "paperless-web.service"
            "pinchflat.service"
            "podman-actualbudget.service"
            "podman-apprise.service"
            "podman-bindery.service"
            "podman-bookorbit.service"
            "podman-decluttarr.service"
            "podman-hortusfox.service"
            "podman-manyfold.service"
            "podman-mylar3.service"
            "podman-omada.service"
            "podman-profilarr.service"
            "podman-seerr.service"
            "podman-shelfmark.service"
            "podman-valheim.service"
            "postgresql.service"
            "prowlarr.service"
            "radarr.service"
            "sabnzbd.service"
            "sonarr.service"
            "sparkyfitness.service"
            "sshd.service"
            "tandoor-recipes.service"
            "valheim-joincode-notify.service"
            "valheim-joincode-watchdog.service"
            "valheim-player-notify.service"
            "vector.service"
            "victorialogs.service"
            "victoriametrics.service"
            "vmalert-logs.service"
            "vmalert-main.service"
            "wealthfolio.service"
          ];
        };

        # `llm-terra`, terra's front door (modules/apps/llm-gateway.nix).
        # amos1 polls terra's metrics; `pollMetrics` stays at its default,
        # which polls only a host's own backend, so hpp-1 runs no LLM poller
        # (what its LLM dashboard still shows: docs/runbooks/local-llm.md,
        # "Metrics polling").
        myLlmGateway.backends = [ "terra" ];

        # Keep a distinct game port from amos1 under the shared public IP,
        # even with crossplay off; see Endpoint exclusivity in ../apps/valheim.nix.
        # Join codes use this host's valheim/discord_webhook secret.
        # playerNotify is off to keep dev join/leave noise out of Discord.
        # Without its roster the join-code watchdog cannot prove the server is
        # empty and will not restart to recover; restart manually if needed.
        myValheim = {
          enable = true;
          crossplay = true;
          gamePort = 2466;
          bepinex = true;
          playerNotify = false;
        };

        # Omnigent server (control plane for agent sessions), behind
        # authentik OIDC. See modules/apps/omnigent.nix.
        myOmnigent.enable = true;

        system.stateVersion = "25.11";
      }

      # Host-specific experiments; removing a plugin cleans its managed files,
      # leaving the world and BepInEx state intact. See Mods and dev experiments
      # in ../apps/_valheim/README.md for plugin constraints.
      (
        { config, ... }:
        {
          myValheim = {
            # A preset is saved into the world, so removing this does
            # not undo it — run one start on `"normal"` first. See the
            # option description and the README.
            worldModifiers.preset = "hard";
            worldModifiers.raids = "none";

            # Match prod's networking plugin. Its crossplay defaults and server
            # auto-tune need no settings; see Packaged plugins in the README.
            bepinexPlugins = [
              config.myValheim.availablePlugins.firesGhettoNetworking
            ];
          };
        }
      )
    ];
  };
}
