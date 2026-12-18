# Contract checks for `myServiceEndpoints` (modules/system/service-endpoints.nix)
# that need no host:
#   - `publicUrl` validation and the derived `authority`, against fixture
#     endpoints;
#   - producer gating: each producer module, evaluated on its own, publishes
#     its endpoint while its service is enabled and none once it is disabled;
#   - Vector's VictoriaLogs requirement: disabling VictoriaLogs fails Vector's
#     assertion instead of leaving it shipping logs to an absent service.
# Modules are evaluated without the rest of NixOS (`_module.check = false`,
# with only the options on the endpoint's path declared), so the check runs
# on every system. Container-URL validation and the download consumers are
# covered against tests-server by `checks.download-contracts-*`.
#
# `service-endpoints-contract` fails listing every case whose assertion
# messages, authority or published endpoints differ from the expectation
# written out here.
{ inputs, lib, ... }:
let
  evaluate =
    endpoints:
    (lib.evalModules {
      modules = [
        inputs.self.modules.nixos.service-endpoints
        {
          options = {
            assertions = lib.mkOption {
              type = lib.types.listOf lib.types.unspecified;
              default = [ ];
            };
            myContainerNetwork = lib.mkOption {
              type = lib.types.unspecified;
              default.default.hostAlias = "host.containers.internal";
            };
          };
          config.myServiceEndpoints = endpoints;
        }
      ];
    }).config;

  # `assertion` first: the messages only evaluate when failing.
  failures =
    cfg: lib.sort lib.lessThan (map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions));

  fixture = publicUrl: {
    url = "http://127.0.0.1:1";
    inherit publicUrl;
    unit = "fixture.service";
  };
  # `<prefix>-<index>` endpoints, one per public URL.
  fixtureName = prefix: i: "${prefix}-${toString i}";
  fixtures =
    prefix: urls:
    lib.listToAttrs (lib.imap0 (i: u: lib.nameValuePair (fixtureName prefix i) (fixture u)) urls);
  messages =
    prefix: problem: urls:
    lib.imap0 (i: u: "myServiceEndpoints.${fixtureName prefix i}.publicUrl: `${u}` ${problem}.") urls;

  acceptedUrls = [
    "https://bookorbit.example.net"
    "https://bookorbit.example.net/"
    "HTTPS://Bookorbit.Example.Net:8443/library?to=a@b"
    "https://10.0.0.1"
    "https://[fd00::1]:443/x"
  ];
  schemeUrls = [
    "http://bookorbit.example.net"
    "bookorbit.example.net"
    "//bookorbit.example.net"
    "ftp://bookorbit.example.net"
  ];
  userinfoUrls = [
    "https://user@bookorbit.example.net"
    "https://user:pw@bookorbit.example.net/x"
  ];
  controlUrls = [
    "https://book orbit.example.net"
    "https://bookorbit.example.net\n"
    "\thttps://bookorbit.example.net"
  ];
  loopbackUrls = [
    "https://localhost"
    "https://LocalHost.:8443"
    "https://app.localhost"
    "https://127.0.0.1"
    "https://0.0.0.0"
    "https://[::1]:443"
    "https://[::ffff:127.0.0.1]"
    "https://"
  ];

  wildcardUrls = [
    "https://*.example.net"
    "https://*.Example.Net:8443/x"
    "https://bookorbit.*.example.net"
  ];

  cases = {
    null-public-url-is-unchecked = {
      endpoints.host-only = fixture null;
      want = [ ];
    };
    reachable-https-urls-pass = {
      endpoints = fixtures "accepted" acceptedUrls;
      want = [ ];
    };
    non-https-urls-rejected = {
      endpoints = fixtures "scheme" schemeUrls;
      want = messages "scheme" "must be an absolute https:// URL" schemeUrls;
    };
    userinfo-rejected = {
      endpoints = fixtures "userinfo" userinfoUrls;
      want =
        messages "userinfo"
          "carries userinfo (`user@` before the host); a public URL must not embed credentials"
          userinfoUrls;
    };
    control-characters-rejected = {
      endpoints = fixtures "control" controlUrls;
      want = messages "control" "contains whitespace or a control character" controlUrls;
    };
    wildcard-dns-hosts-rejected = {
      endpoints = fixtures "wildcard" wildcardUrls;
      want =
        messages "wildcard" "names a wildcard DNS host; a public URL names the one host its route serves"
          wildcardUrls;
    };
    loopback-hosts-rejected = {
      endpoints = fixtures "loopback" loopbackUrls;
      want =
        messages "loopback"
          "must name the host's public route; a loopback or wildcard host names the client itself"
          loopbackUrls;
    };
  };

  caseProblems = lib.concatLists (
    lib.mapAttrsToList (
      name: c:
      let
        got = failures (evaluate c.endpoints);
        want = lib.sort lib.lessThan c.want;
      in
      lib.optional (got != want) ''
        ${name}: assertion messages differ
          want: ${builtins.toJSON want}
          got:  ${builtins.toJSON got}''
    ) cases
  );

  # `authority` is the URL's host and port exactly as written.
  authorities = {
    "http://127.0.0.1:8428" = "127.0.0.1:8428";
    "http://localhost:2019/metrics" = "localhost:2019";
    "https://[::1]:9/x?y#z" = "[::1]:9";
    "http://host.containers.internal" = "host.containers.internal";
  };
  derived =
    let
      cfg = evaluate (
        lib.listToAttrs (
          lib.imap0 (
            i: url:
            lib.nameValuePair "authority-${toString i}" {
              inherit url;
              unit = "fixture.service";
            }
          ) (lib.attrNames authorities)
        )
      );
    in
    lib.listToAttrs (
      map (e: lib.nameValuePair e.url e.authority) (lib.attrValues cfg.myServiceEndpoints)
    );
  authorityProblems = lib.optional (derived != authorities) ''
    authority: derived values differ
      want: ${builtins.toJSON authorities}
      got:  ${builtins.toJSON derived}'';

  nixos = inputs.self.modules.nixos;
  enableOption = lib.mkOption {
    type = lib.types.bool;
    default = false;
  };
  settingsOption = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
  };
  # The options a producer reads on the way to its endpoint, and nothing
  # else; every other definition the modules make is ignored.
  stubs = {
    options = {
      assertions = lib.mkOption {
        type = lib.types.listOf lib.types.unspecified;
        default = [ ];
      };
      myContainerNetwork = lib.mkOption {
        type = lib.types.unspecified;
        default.default.hostAlias = "host.containers.internal";
      };
      virtualisation.oci-containers.containers = lib.mkOption {
        type = lib.types.attrsOf lib.types.unspecified;
        default = { };
      };
      services = {
        flaresolverr = {
          enable = enableOption;
          port = lib.mkOption {
            type = lib.types.port;
            default = 8191;
          };
        };
        gatus.enable = enableOption;
        prometheus.alertmanager.enable = enableOption;
        victorialogs.enable = enableOption;
        victoriametrics.enable = enableOption;
        vector.enable = enableOption;
        caddy.enable = enableOption;
        sonarr = {
          enable = enableOption;
          settings = settingsOption;
        };
        lidarr = {
          enable = enableOption;
          settings = settingsOption;
        };
        radarr = {
          enable = enableOption;
          settings = settingsOption;
        };
        prowlarr = {
          enable = enableOption;
          settings = settingsOption;
        };
        sabnzbd = {
          enable = enableOption;
          settings = settingsOption;
        };
      };
    };
    config = {
      _module.check = false;
      _module.args = {
        hostSpec = {
          serverDomain = "example.net";
          hostName = "fixture";
          serverEnvironment = "dev";
          serverUser = "fixture";
          serverGroup = "fixture";
        };
        inputs.nix-secrets = "/fixture/nix-secrets";
        pkgs = throw "checks-service-endpoints: endpoint gating reads no package";
      };
    };
  };
  evaluateModules =
    modules: extra:
    (lib.evalModules {
      modules = [
        nixos.service-endpoints
        stubs
        extra
      ]
      ++ modules;
    }).config;

  # Each producer and the setting that disables it. bookorbit has no enable
  # switch; it publishes while its container is declared.
  producers = {
    flaresolverr = {
      module = nixos.flaresolverr;
      disable.services.flaresolverr.enable = lib.mkForce false;
    };
    bookorbit = {
      module = nixos.bookorbit;
      disable.virtualisation.oci-containers.containers = lib.mkForce { };
    };
    gatus = {
      module = nixos.gatus;
      disable.services.gatus.enable = lib.mkForce false;
    };
    alertmanager = {
      module = nixos.alertmanager;
      disable.services.prometheus.alertmanager.enable = lib.mkForce false;
    };
    victorialogs = {
      module = nixos.victorialogs;
      disable.services.victorialogs.enable = lib.mkForce false;
    };
    victoriametrics = {
      module = nixos.victoriametrics;
      disable.services.victoriametrics.enable = lib.mkForce false;
    };
    vector-metrics = {
      module = nixos.vector;
      disable.services.vector.enable = lib.mkForce false;
    };
    caddy-metrics = {
      module = nixos.caddy;
      disable.services.caddy.enable = lib.mkForce false;
    };
    sonarr = {
      module = nixos.sonarr;
      disable.services.sonarr.enable = lib.mkForce false;
    };
    lidarr = {
      module = nixos.lidarr;
      disable.services.lidarr.enable = lib.mkForce false;
    };
    radarr = {
      module = nixos.radarr;
      disable.services.radarr.enable = lib.mkForce false;
    };
    prowlarr = {
      module = nixos.prowlarr;
      disable.services.prowlarr.enable = lib.mkForce false;
    };
    sabnzbd = {
      module = nixos.sabnzbd;
      disable.services.sabnzbd.enable = lib.mkForce false;
    };
  };
  # Endpoint name to its local URL, which forces each published entry.
  published = cfg: lib.mapAttrs (_: e: e.url) cfg.myServiceEndpoints;
  gatingProblems = lib.concatLists (
    lib.mapAttrsToList (
      name: p:
      let
        enabled = lib.attrNames (published (evaluateModules [ p.module ] { }));
        disabled = lib.attrNames (published (evaluateModules [ p.module ] p.disable));
      in
      lib.optional (
        enabled != [ name ]
      ) "gating ${name}: enabled producer publishes ${builtins.toJSON enabled}, want [\"${name}\"]"
      ++ lib.optional (
        disabled != [ ]
      ) "gating ${name}: disabled producer publishes ${builtins.toJSON disabled}, want []"
    ) producers
  );

  # VictoriaLogs enabled and disabled beside Vector, the consumer whose
  # assertion depends on the endpoint existing.
  vectorFailures =
    extra:
    lib.filter (lib.hasPrefix "modules.nixos.vector") (
      failures (
        evaluateModules [
          nixos.victorialogs
          nixos.vector
        ] extra
      )
    );
  vectorMessage = "modules.nixos.vector needs myServiceEndpoints.victorialogs, published by modules/system/victorialogs.nix while VictoriaLogs is enabled on the same host.";
  vectorCases = {
    victorialogs-enabled = {
      extra = { };
      want = [ ];
    };
    victorialogs-disabled = {
      extra = producers.victorialogs.disable;
      want = [ vectorMessage ];
    };
  };
  vectorProblems = lib.concatLists (
    lib.mapAttrsToList (
      name: c:
      let
        got = vectorFailures c.extra;
      in
      lib.optional (got != c.want) ''
        vector ${name}: assertion messages differ
          want: ${builtins.toJSON c.want}
          got:  ${builtins.toJSON got}''
    ) vectorCases
  );

  problems = caseProblems ++ authorityProblems ++ gatingProblems ++ vectorProblems;
  report = lib.concatMapStrings (p: "${p}\n") problems;
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.service-endpoints-contract =
        pkgs.runCommand "service-endpoints-contract"
          {
            passAsFile = [ "report" ];
            inherit report;
          }
          ''
            ${
              if problems == [ ] then
                ''echo "service-endpoints-contract: ${toString (lib.length (lib.attrNames cases))} publicUrl cases, ${toString (lib.length (lib.attrNames authorities))} authorities, ${toString (lib.length (lib.attrNames producers))} gated producers and ${toString (lib.length (lib.attrNames vectorCases))} Vector compositions passed"''
              else
                ''cat "$reportPath"; exit 1''
            }
            touch "$out"
          '';
    };
}
