# User-facing services layered on the server profile.
# Promote dev apps by moving them into commonApps; prodOnlyApps is for
# services tied to production resources.
{ inputs, ... }:
{
  flake.modules.nixos.server-apps =
    {
      config,
      lib,
      hostSpec,
      ...
    }:
    let
      commonApps = with inputs.self.modules.nixos; [
        actualbudget
        acb
        # bambuddy — code kept but dormant; proxy-mode printing is blocked on
        # an upstream bambuddy<->OrcaSlicer bind bug (#298). Re-add when fixed,
        # together with amos1's myBambuddy.virtualPrinter settings.
        bazarr
        bookorbit
        claude-usage-server
        decluttarr
        flaresolverr
        homeassistant
        hortusfox
        jellyfin
        komga
        lidarr
        lubelogger
        matter-server
        manyfold
        miniflux
        mylar3
        # Imported everywhere but off until a host sets `myOmnigent.enable`
        # (hpp-1 as dev, amos1 as prod); see modules/apps/omnigent.nix.
        omnigent
        opencode-go-metrics
        opentofu-state
        paperless-ngx
        pinchflat
        profilarr
        prowlarr
        radarr
        sabnzbd
        seerr
        shelfmark
        sonarr
        sparkyfitness
        tandoor
        wealthfolio
        # Host opt-in avoids downloading steamcmd for recovery drill VMs.
        # Backend and game port are host-specific; see modules/apps/valheim.nix.
        valheim
      ];

      devOnlyApps = with inputs.self.modules.nixos; [ ];

      # Only amos1 manages the physical network. Two controllers on the same
      # broadcast domain both answer discovery and risk wrong-host adoption.
      # omada-metrics needs that controller and its adopted devices.
      prodOnlyApps = with inputs.self.modules.nixos; [
        omada
        omada-metrics
      ];

      # Catch overrides that discard declared state from preservation.
      # Undeclared StateDirectory paths are checked separately by myAppStateAudit;
      # neither guard sees undeclared state written elsewhere.
      # State ownership and guard contracts: docs/agents/app-state.md.
      expectedPreservedDirs = map (a: a.stateDir) (
        lib.filter (a: a.enable) (lib.attrValues config.myAppState)
      );

      preservedDirs = map (d: d.directory) (config.preservation.preserveAt."/persist".directories or [ ]);

      missing = lib.subtractLists preservedDirs expectedPreservedDirs;
    in
    {
      imports =
        commonApps
        ++ lib.optionals (hostSpec.serverEnvironment == "dev") devOnlyApps
        ++ lib.optionals (hostSpec.serverEnvironment == "prod") prodOnlyApps;

      assertions = [
        {
          assertion = !config.preservation.enable || missing == [ ];
          message = ''
            server-apps: the following app state directories are
            missing a `preservation.preserveAt."/persist".directories`
            entry, and would be wiped on the next reboot under
            impermanence:

              ${lib.concatStringsSep "\n  " missing}

            Declare `myAppState.<app>` in the owning app module (see
            e.g. modules/apps/bazarr.nix for the pattern) — that single
            source emits the preservation entry, the restic path (unless
            `backup = false`), and the derived guard here. No profile
            edit needed.
          '';
        }
      ];
    };
}
