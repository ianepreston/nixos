# Spier & Mackay clearance scraper (https://github.com/ianepreston/spierscraper).
# Container is a oneshot run on a nightly timer that scrapes the
# clearance/odds-and-ends collections and posts Discord embeds for new
# matches. No web UI, so no caddy / authentik wiring.
_: {
  flake.modules.nixos.spierscraper =
    {
      config,
      lib,
      pkgs,
      hostSpec,
      ...
    }:
    let
      # Reached from the container, so through the bridge-side URL. The
      # empty fallback leaves the diagnostic to the assertion below.
      flaresolverr =
        let
          endpoint = config.myServiceEndpoints.flaresolverr or { };
        in
        {
          unit = endpoint.unit or "";
          containerUrl = lib.defaultTo "" (endpoint.containerUrl or null);
        };
      # renovate: datasource=docker depName=ghcr.io/ianepreston/spierscraper
      image = "ghcr.io/ianepreston/spierscraper:2026.07.17.1";

      configFile = pkgs.writeText "spierscraper-config.yaml" ''
        filters:
          chinos:
            fits:
              - "Contemporary"
            sizes:
              - "33"
              - "34"
          sport_coats:
            fits:
              - "Contemporary"
            sizes:
              - "34R"
          shirts:
            fits:
              - "Contemporary"
            sizes:
              - "15.5/34"
          outerwear:
            sizes:
              - "M"
              - "L"
          knitwear:
            sizes:
              - "M"
        rate_limit_seconds: 1.5
        cache_ttl_hours: 24
        cache_path: "/data/cache"
      '';
    in
    {
      assertions = [
        {
          assertion = flaresolverr.containerUrl != "";
          message = "modules/apps/spierscraper.nix runs in a container and needs myServiceEndpoints.flaresolverr.containerUrl, published by modules/apps/flaresolverr.nix while FlareSolverr is enabled.";
        }
      ];

      myObservability.monitoredSystemdUnits = [ "spierscraper" ];

      sops.secrets."discord/spierscraper_webhook" = {
        inherit (hostSpec) sopsFile;
      };

      sops.templates."spierscraper.env" = {
        content = ''
          DISCORD_WEBHOOK_URL=${config.sops.placeholder."discord/spierscraper_webhook"}
        '';
      };

      # The scraper is a nightly `podman run --rm` oneshot, so between
      # runs no container object references its image and podman's own
      # liveness view sees it as garbage. The age window is no help
      # either: this image is nix-built with SOURCE_DATE_EPOCH=0, so its
      # manifest timestamp is 1970 and every `until=` filter matches it.
      # Declare it to the image prune
      # (modules/system/oci-containers.nix) so it is not deleted and
      # re-pulled on every run.
      myPodmanPrune.keepImages = [ image ];

      systemd = {
        tmpfiles.rules = [
          "d /var/lib/containers/spierscraper 0755 root root -"
          "d /var/lib/containers/spierscraper/cache 0755 root root -"
        ];

        services.spierscraper = {
          description = "Spier & Mackay clearance scraper";
          after = [
            "network-online.target"
            "podman.service"
            flaresolverr.unit
          ];
          wants = [
            "network-online.target"
            # S&M sit behind Cloudflare, which 403s plain HTTP clients.
            # The scraper primes its session (cookies + UA) through
            # FlareSolverr's headless browser; want it up first.
            flaresolverr.unit
          ];
          serviceConfig = {
            Type = "oneshot";
            EnvironmentFile = config.sops.templates."spierscraper.env".path;
            ExecStart = pkgs.writeShellScript "spierscraper-run" ''
              exec ${pkgs.podman}/bin/podman run --rm \
                --env DISCORD_WEBHOOK_URL \
                --env FLARESOLVERR_URL=${flaresolverr.containerUrl}/v1 \
                -v ${configFile}:/config/config.yaml:ro \
                -v /var/lib/containers/spierscraper/cache:/data/cache \
                ${image} \
                -c /config/config.yaml
            '';
          };
        };

        timers.spierscraper = {
          description = "Run spierscraper nightly";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "*-*-* 04:05:00";
            Persistent = true;
            RandomizedDelaySec = "15m";
          };
        };
      };
    };
}
