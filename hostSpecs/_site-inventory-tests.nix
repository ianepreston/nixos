# Evaluation fixtures for checks.<system>.site-inventory: the home site's
# published views, the hostSpec selection, and every validation failure of
# ./_site-inventory.nix. No host configuration, secret or device is needed.
{ lib }:
let
  inputs.nix-secrets = "/fixture-secrets";
  evaluate =
    modules:
    (lib.evalModules {
      specialArgs = { inherit inputs; };
      modules = [
        ./_host-spec.nix
        ./_site-inventory.nix
      ]
      ++ modules;
    }).config;

  home = evaluate [ ./_site-home.nix ];
  # A one-site inventory holding only `devices`, merged into a valid base.
  fixtureSite =
    devices:
    (evaluate [
      {
        sites.fixture.devices = {
          router = {
            role = "router";
            address = "192.0.2.1";
            ipv4 = "192.0.2.1";
            logHost = "router.fixture.example";
          };
          nas = {
            role = "nas";
            address = "nas.fixture.example";
            smbHost = "nas";
          };
        }
        // devices;
      }
    ]).sites.fixture;
  host =
    overrides:
    (evaluate [
      ./_site-home.nix
      # A second, test-only site beside home, for hosts that select it.
      {
        sites.annex.devices = {
          annex-router = {
            role = "router";
            address = "192.0.2.1";
            ipv4 = "192.0.2.1";
            logHost = "router.annex.example";
            webUrl = "https://router.annex.example:8443";
          };
          annex-nas = {
            role = "nas";
            address = "nas.annex.example";
            smbHost = "annexnas";
            photosUrl = "https://photos.annex.example";
          };
          annex-ap = {
            role = "ap";
            address = "ap.annex.example";
            snmp = {
              enable = true;
              modules = [ "system" ];
              authProfile = "annex_v3";
            };
          };
        };
      }
      {
        hostSpecs.fixture = {
          hostName = "fixture";
          email = { };
        }
        // overrides;
      }
    ]).hostSpecs.fixture;

  fails = value: !(builtins.tryEval (builtins.deepSeq value true)).success;
  snmp = modules: authProfile: {
    enable = true;
    inherit modules authProfile;
  };

  tests = {
    # The current literals, so a site edit that changes a rendered value
    # fails here before it reaches a host.
    testHomeRouter = {
      expr = {
        inherit (home.sites.home.router)
          role
          address
          ipv4
          logHost
          webUrl
          ;
      };
      expected = {
        role = "router";
        address = "192.168.10.1";
        ipv4 = "192.168.10.1";
        logHost = "behemoth.ipreston.net";
        webUrl = "https://behemoth.ipreston.net:10443";
      };
    };
    testHomeNas = {
      expr = {
        inherit (home.sites.home.nas)
          role
          address
          smbHost
          photosUrl
          ;
      };
      expected = {
        role = "nas";
        address = "laconia.ipreston.net";
        smbHost = "laconia";
        photosUrl = "http://photos.laconia.ipreston.net";
      };
    };
    testHomeSnmpTargets = {
      expr = home.sites.home.snmpTargets;
      expected = {
        router = {
          modules = [
            "if_mib"
            "system"
          ];
          authProfile = "public_v2";
          targets = [ "192.168.10.1" ];
        };
        nas = {
          modules = [
            "synology"
            "if_mib"
            "system"
            "ucd_la_table"
            "ucd_memory"
            "ucd_system_stats"
          ];
          authProfile = "public_v2";
          targets = [ "laconia.ipreston.net" ];
        };
        switch = {
          modules = [
            "if_mib"
            "system"
          ];
          authProfile = "omada_v3";
          targets = [
            "192.168.15.2"
            "192.168.15.3"
          ];
        };
        ap = {
          modules = [
            "eap"
            "system"
            "if_mib"
          ];
          authProfile = "omada_v3";
          targets = [
            "omada-ap-basement.ipreston.net"
            "omada-ap-upstairs.ipreston.net"
          ];
        };
      };
    };
    testHomeHasNoProblems = {
      expr = home.sites.home.problems;
      expected = [ ];
    };
    testHostSelectsHome = {
      expr = (host { }).siteInventory.router.address;
      expected = "192.168.10.1";
    };
    # Selecting another site yields that site's views, not home's.
    testHostSelectsOtherSite = {
      expr =
        let
          inherit (host { site = "annex"; }) site siteInventory;
        in
        {
          inherit site;
          router = {
            inherit (siteInventory.router)
              address
              ipv4
              logHost
              webUrl
              ;
          };
          nas = { inherit (siteInventory.nas) address smbHost photosUrl; };
          inherit (siteInventory) snmpTargets;
        };
      expected = {
        site = "annex";
        router = {
          address = "192.0.2.1";
          ipv4 = "192.0.2.1";
          logHost = "router.annex.example";
          webUrl = "https://router.annex.example:8443";
        };
        nas = {
          address = "nas.annex.example";
          smbHost = "annexnas";
          photosUrl = "https://photos.annex.example";
        };
        snmpTargets = {
          router = null;
          nas = null;
          switch = null;
          ap = {
            modules = [ "system" ];
            authProfile = "annex_v3";
            targets = [ "ap.annex.example" ];
          };
        };
      };
    };
    testUnknownSiteRejected = {
      expr = fails (host { site = "elsewhere"; }).site;
      expected = true;
    };
    testWebUrlsDefaultToNull = {
      expr =
        let
          site = fixtureSite { };
        in
        {
          router = { inherit (site.router) webUrl photosUrl; };
          nas = { inherit (site.nas) webUrl photosUrl; };
        };
      expected = {
        router = {
          webUrl = null;
          photosUrl = null;
        };
        nas = {
          webUrl = null;
          photosUrl = null;
        };
      };
    };
    testInvalidWebUrlsRejected = {
      expr =
        map
          (
            value:
            fails
              (fixtureSite {
                router = {
                  role = "router";
                  address = "192.0.2.1";
                  ipv4 = "192.0.2.1";
                  logHost = "router.fixture.example";
                  webUrl = value;
                };
              }).router.webUrl
          )
          [
            ""
            "router.fixture.example"
            "ftp://router.fixture.example"
            "https://router.fixture.example/ with-space"
            443
          ];
      expected = lib.replicate 5 true;
    };
    testInvalidPhotosUrlsRejected = {
      expr =
        map
          (
            value:
            fails
              (fixtureSite {
                nas = {
                  role = "nas";
                  address = "nas.fixture.example";
                  smbHost = "nas";
                  photosUrl = value;
                };
              }).nas.photosUrl
          )
          [
            ""
            "photos.fixture.example"
            "ftp://photos.fixture.example"
            "https://photos.fixture.example/ with-space"
            80
          ];
      expected = lib.replicate 5 true;
    };
    # A role without SNMP-enabled devices renders no job.
    testNoSnmpDevicesIsNull = {
      expr = (fixtureSite { }).snmpTargets;
      expected = {
        router = null;
        nas = null;
        switch = null;
        ap = null;
      };
    };
    # Adding a device of an existing role is one inventory entry.
    testAddedSwitchJoinsItsRole = {
      expr =
        (fixtureSite {
          sw-b = {
            role = "switch";
            address = "192.0.2.3";
            snmp = snmp [ "if_mib" ] "v3";
          };
          sw-a = {
            role = "switch";
            address = "192.0.2.2";
            snmp = snmp [ "if_mib" ] "v3";
          };
        }).snmpTargets.switch;
      expected = {
        modules = [ "if_mib" ];
        authProfile = "v3";
        targets = [
          "192.0.2.2"
          "192.0.2.3"
        ];
      };
    };
    testMissingRouter = {
      expr =
        (fixtureSite {
          router = {
            role = "switch";
            address = "192.0.2.1";
          };
        }).problems;
      expected = [ "sites.fixture: exactly one device needs role = \"router\"; found 0." ];
    };
    testTwoNases = {
      expr =
        (fixtureSite {
          nas2 = {
            role = "nas";
            address = "nas2.fixture.example";
            smbHost = "nas2";
          };
        }).problems;
      expected = [
        "sites.fixture: exactly one device needs role = \"nas\"; found 2 (nas, nas2)."
      ];
    };
    testRouterIdentityRequired = {
      expr =
        (fixtureSite {
          router = {
            role = "router";
            address = "192.0.2.1";
          };
        }).problems;
      expected = [
        "sites.fixture.devices.router.ipv4: required for role = \"router\"."
        "sites.fixture.devices.router.logHost: required for role = \"router\"."
      ];
    };
    testNasSmbHostRequired = {
      expr =
        (fixtureSite {
          nas = {
            role = "nas";
            address = "nas.fixture.example";
          };
        }).problems;
      expected = [ "sites.fixture.devices.nas.smbHost: required for role = \"nas\"." ];
    };
    testSnmpSelectionRequired = {
      expr =
        (fixtureSite {
          ap = {
            role = "ap";
            address = "ap.fixture.example";
            snmp.enable = true;
          };
        }).problems;
      expected = [
        "sites.fixture.devices.ap.snmp.modules: required when snmp.enable is true."
        "sites.fixture.devices.ap.snmp.authProfile: required when snmp.enable is true."
      ];
    };
    testSnmpRoleMismatch = {
      expr =
        (fixtureSite {
          ap-a = {
            role = "ap";
            address = "ap-a.fixture.example";
            snmp = snmp [ "eap" ] "v3";
          };
          ap-b = {
            role = "ap";
            address = "ap-b.fixture.example";
            snmp = snmp [ "system" ] "v3";
          };
        }).problems;
      expected = [
        "sites.fixture: SNMP-enabled devices with role = \"ap\" (ap-a, ap-b) share one scrape job, so they need identical snmp.modules and snmp.authProfile."
      ];
    };
    # A problem blocks every view, not just the one it concerns.
    testProblemBlocksViews = {
      expr =
        let
          site = fixtureSite {
            nas = {
              role = "nas";
              address = "nas.fixture.example";
            };
          };
        in
        map fails [
          site.router
          site.nas
          site.snmpTargets
        ];
      expected = [
        true
        true
        true
      ];
    };
    testUnknownRoleRejected = {
      expr = fails (fixtureSite { gw.role = "gateway"; }).devices.gw.role;
      expected = true;
    };
    testMissingAddressRejected = {
      expr = fails (fixtureSite { sw.role = "switch"; }).devices.sw.address;
      expected = true;
    };
    testMalformedIpv4Rejected = {
      expr =
        fails
          (fixtureSite {
            router = {
              role = "router";
              address = "192.0.2.1";
              ipv4 = "router.fixture.example";
              logHost = "router.fixture.example";
            };
          }).devices.router.ipv4;
      expected = true;
    };
  };
  failures = lib.runTests tests;
in
if failures == [ ] then
  { passed = builtins.attrNames tests; }
else
  throw "Site inventory fixtures failed: ${builtins.toJSON failures}"
