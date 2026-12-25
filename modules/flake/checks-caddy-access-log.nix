# Contract and negative-evaluation checks for app-contributed Caddy
# access-log exclusions (`myCaddy.accessLogExclusions`,
# modules/system/caddy.nix).
#
# Evaluates only the caddy module with fixture exclusions and compares:
#   - each accepted exclusion renders a named matcher carrying both
#     `header User-Agent` and `remote_ip` (every listed address), followed
#     by `log_skip`, in key order;
#   - an exclusion with no `userAgent`, an empty/multi-token/control-character
#     UA pattern, an all-`*` UA pattern, empty `remoteIps`, a
#     non-IPv4/network/unsafe source, or an unsafe matcher name fails
#     evaluation.
{ inputs, ... }:
{
  perSystem =
    {
      pkgs,
      lib,
      ...
    }:
    let
      domain = "fixture.example";
      evalCaddy =
        exclusions:
        (lib.evalModules {
          specialArgs = {
            hostSpec = {
              serverDomain = domain;
              serverLanIp = "192.0.2.10";
              email = { };
            };
            inputs.nix-secrets = "/nix-secrets-fixture";
            inherit pkgs;
          };
          modules = [
            inputs.self.modules.nixos.caddy
            {
              options = {
                assertions = lib.mkOption {
                  type = lib.types.listOf lib.types.unspecified;
                  default = [ ];
                };
                services = lib.mkOption {
                  type = lib.types.unspecified;
                  default = { };
                };
              };
              config = {
                _module.check = false;
                myCaddy.accessLogExclusions = exclusions;
              };
            }
          ];
        }).config;
      render = exclusions: (evalCaddy exclusions).services.caddy.virtualHosts."*.${domain}".extraConfig;

      block = name: ua: ips: ''
        @${name}Probe {
          header User-Agent ${ua}
          remote_ip ${lib.concatStringsSep " " ips}
        }
        log_skip @${name}Probe
      '';

      cases = {
        gatus = {
          exclusions.gatus = {
            userAgent = "Gatus/*";
            remoteIps = [ "192.0.2.10" ];
          };
          expected = block "gatus" "Gatus/*" [ "192.0.2.10" ];
        };
        multiple = {
          exclusions = {
            zeta = {
              userAgent = "Zed/*";
              remoteIps = [ "192.0.2.20" ];
            };
            alpha = {
              userAgent = "Alpha/*";
              remoteIps = [
                "192.0.2.11"
                "192.0.2.12"
              ];
            };
          };
          expected =
            block "alpha" "Alpha/*" [
              "192.0.2.11"
              "192.0.2.12"
            ]
            + block "zeta" "Zed/*" [ "192.0.2.20" ];
        };
      };

      negative = {
        missing-user-agent.gatus = {
          remoteIps = [ "192.0.2.10" ];
        };
        empty-user-agent.gatus = {
          userAgent = "";
          remoteIps = [ "192.0.2.10" ];
        };
        spaced-user-agent.gatus = {
          userAgent = "Gatus/* extra";
          remoteIps = [ "192.0.2.10" ];
        };
        newline-user-agent.gatus = {
          userAgent = "Gatus/*\nlog_skip @other";
          remoteIps = [ "192.0.2.10" ];
        };
        bare-star-user-agent.gatus = {
          userAgent = "*";
          remoteIps = [ "192.0.2.10" ];
        };
        double-star-user-agent.gatus = {
          userAgent = "**";
          remoteIps = [ "192.0.2.10" ];
        };
        empty-remote-ips.gatus = {
          userAgent = "Gatus/*";
          remoteIps = [ ];
        };
        network-remote-ip.gatus = {
          userAgent = "Gatus/*";
          remoteIps = [ "192.0.2.0/24" ];
        };
        leading-zero-remote-ip.gatus = {
          userAgent = "Gatus/*";
          remoteIps = [ "192.168.010.10" ];
        };
        spaced-remote-ip.gatus = {
          userAgent = "Gatus/*";
          remoteIps = [ "192.0.2.10 log_skip @other" ];
        };
        wildcard-remote-ip.gatus = {
          userAgent = "Gatus/*";
          remoteIps = [ "*" ];
        };
        placeholder-remote-ip.gatus = {
          userAgent = "Gatus/*";
          remoteIps = [ "{env.SOURCE_IP}" ];
        };
        empty-name = {
          "" = {
            userAgent = "Gatus/*";
            remoteIps = [ "192.0.2.10" ];
          };
        };
        spaced-name = {
          "bad name" = {
            userAgent = "Gatus/*";
            remoteIps = [ "192.0.2.10" ];
          };
        };
        newline-name = {
          "gatus\nlog_skip @other" = {
            userAgent = "Gatus/*";
            remoteIps = [ "192.0.2.10" ];
          };
        };
        at-name = {
          "@gatus" = {
            userAgent = "Gatus/*";
            remoteIps = [ "192.0.2.10" ];
          };
        };
        placeholder-name = {
          "{env.NAME}" = {
            userAgent = "Gatus/*";
            remoteIps = [ "192.0.2.10" ];
          };
        };
      };

      caseReport =
        name: c:
        let
          got = render c.exclusions;
          ok = lib.hasPrefix c.expected got;
        in
        lib.optional (!ok) ''
          ${name}: rendered exclusion differs
            want prefix: ${builtins.toJSON c.expected}
            got:         ${builtins.toJSON got}'';

      negativeReport =
        name: exclusions:
        let
          r = builtins.tryEval (builtins.deepSeq (render exclusions) true);
        in
        lib.optional r.success "negative case ${name}: evaluated without an error";

      report = lib.concatStringsSep "\n" (
        lib.concatLists (lib.mapAttrsToList caseReport cases)
        ++ lib.concatLists (lib.mapAttrsToList negativeReport negative)
      );

      summary = "caddy-access-log-exclusions: ${toString (lib.length (lib.attrNames cases))} rendered cases and ${toString (lib.length (lib.attrNames negative))} rejected cases passed";
    in
    {
      checks.caddy-access-log-exclusions =
        pkgs.runCommand "caddy-access-log-exclusions"
          {
            passAsFile = [ "report" ];
            inherit report;
          }
          ''
            ${if report == "" then "echo ${lib.escapeShellArg summary}" else ''cat "$reportPath"; exit 1''}
            touch "$out"
          '';
    };
}
