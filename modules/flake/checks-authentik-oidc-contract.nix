# OIDC provider endpoint contract and typed blueprint option validation
# (modules/apps/authentik.nix).
#
# Extends tests-server with bambuddy so every registered OIDC app is present.
# Checks:
#   - every entry publishes issuer/discovery/JWKS/logout and shared
#     authorize/token/userinfo URLs from its slug and the host's Authentik
#     domain, with the expected trailing slashes;
#   - a slug override moves all provider URLs together but leaves the
#     launch URL and default icon on the attribute/Caddy host;
#   - a Caddy host override changes the launch URL and leaves the icon;
#   - an entry that sets no grantTypes gets both default grants, and null is
#     rejected;
#   - malformed slug, clientType, grantType, matchingMode or redirect URL
#     values fail option evaluation;
#   - propertyMappings entries with neither or both of managed/keyOf report
#     the focused assertion message;
#   - emailVerified without exactly one managed = "email" entry reports the
#     focused assertion message;
#   - rendered verifies-email blueprints place the mapping after extras and
#     before the provider and reference it by !KeyOf, while default apps keep
#     the stock email mapping;
#   - the blueprint renderer and validator reject unparsable YAML, unknown
#     tags, non-sequence entries, non-mapping entries, non-string or
#     duplicate ids, duplicate mapping keys, dangling/forward/self !KeyOf
#     references and references to state: absent entries, with every problem
#     naming the app and line;
#   - displayName = "No" renders as a YAML string node and an emoji
#     displayName round-trips unchanged;
#   - malformed extraEntries and a dangling propertyMappings.keyOf fail the
#     real module's rendered blueprint build with the validator's message.
{ inputs, hostSpecs, ... }:
{
  perSystem =
    {
      pkgs,
      lib,
      system,
      ...
    }:
    let
      base = inputs.self.nixosConfigurations.tests-server.extendModules {
        modules = [ inputs.self.modules.nixos.bambuddy ];
      };
      extend = module: (base.extendModules { modules = [ module ]; }).config;
      domain = hostSpecs.tests-server.serverDomain;
      apps = base.config.myAuthentik.oidcApps;
      prefix = "myAuthentik.oidcApps.";
      renderedBlueprintFrom =
        cfg: appName:
        lib.findFirst (d: lib.hasSuffix "-${appName}-blueprints-rendered" (toString d))
          (throw "checks-authentik-oidc-contract: no rendered blueprint for ${appName}")
          cfg.myAuthentik.extraBlueprints;
      renderedBlueprint = renderedBlueprintFrom base.config;

      expectedEndpoints =
        slug:
        let
          baseUrl = "https://authentik.${domain}/application/o";
        in
        {
          issuerUrl = "${baseUrl}/${slug}/";
          discoveryUrl = "${baseUrl}/${slug}/.well-known/openid-configuration";
          jwksUrl = "${baseUrl}/${slug}/jwks/";
          logoutUrl = "${baseUrl}/${slug}/end-session/";
          authorizeUrl = "${baseUrl}/authorize/";
          tokenUrl = "${baseUrl}/token/";
          userInfoUrl = "${baseUrl}/userinfo/";
        };
      endpointFailures = lib.concatLists (
        lib.mapAttrsToList (
          name: app:
          let
            want = expectedEndpoints app.slug;
            got = lib.getAttrs (lib.attrNames want) app;
          in
          lib.optional (got != want) "${name}: endpoints ${builtins.toJSON got} != ${builtins.toJSON want}"
        ) apps
      );

      slugOverride = extend {
        myAuthentik.oidcApps.miniflux.slug = "feed-reader";
      };
      slugOverrideGot = lib.getAttrs (lib.attrNames (expectedEndpoints "x")) slugOverride.myAuthentik.oidcApps.miniflux;
      slugOverrideWant = expectedEndpoints "feed-reader";
      minifluxLaunch = "https://miniflux.${domain}";
      minifluxIcon = "https://raw.githubusercontent.com/homarr-labs/dashboard-icons/main/png/miniflux.png";
      slugOverrideLaunch = slugOverride.myAuthentik.oidcApps.miniflux.launchUrl;
      slugOverrideIcon = slugOverride.myAuthentik.oidcApps.miniflux.metaIcon;
      hostOverride = extend {
        myCaddy.apps.miniflux.host = lib.mkForce "feeds.fixture.example";
      };
      hostOverrideLaunch = hostOverride.myAuthentik.oidcApps.miniflux.launchUrl;
      hostOverrideIcon = hostOverride.myAuthentik.oidcApps.miniflux.metaIcon;

      rejects = value: !(builtins.tryEval (builtins.deepSeq value true)).success;
      defaultGrantTypes = extend {
        myAuthentik.oidcApps.grant-fixture.redirectUris = [
          {
            url = "https://grant-fixture.example/callback";
          }
        ];
      };
      defaultGrantTypesGot = defaultGrantTypes.myAuthentik.oidcApps.grant-fixture.grantTypes;
      defaultGrantTypesWant = [
        "authorization_code"
        "refresh_token"
      ];
      invalidSlug = extend {
        myAuthentik.oidcApps.miniflux.slug = "Bad/Slug";
      };
      invalidClientType = extend {
        myAuthentik.oidcApps.miniflux.clientType = "private";
      };
      invalidGrantType = extend {
        myAuthentik.oidcApps.miniflux.grantTypes = [ "password" ];
      };
      nullGrantType = extend {
        myAuthentik.oidcApps.miniflux.grantTypes = null;
      };
      invalidMatchingMode = extend {
        myAuthentik.oidcApps.miniflux.redirectUris = [
          {
            matchingMode = "prefix";
            url = "https://miniflux.example/callback";
          }
        ];
      };
      invalidRedirect = extend {
        myAuthentik.oidcApps.miniflux.redirectUris = [
          {
            url = "https://miniflux.example/callback with space";
          }
        ];
      };

      failures =
        cfg:
        lib.sort lib.lessThan (
          lib.filter (lib.hasPrefix prefix) (map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions))
        );
      badMappings = extend {
        myAuthentik.oidcApps.miniflux.propertyMappings = [
          {
            managed = "openid";
            keyOf = "scope-fixture";
          }
          { }
        ];
      };
      expectedMappingFailures = [
        "myAuthentik.oidcApps.miniflux.propertyMappings[0]: set exactly one of `managed` and `keyOf`."
        "myAuthentik.oidcApps.miniflux.propertyMappings[1]: set exactly one of `managed` and `keyOf`."
      ];
      emailVerifiedWithoutMapping = extend {
        myAuthentik.oidcApps.miniflux.emailVerified = true;
        myAuthentik.oidcApps.miniflux.propertyMappings = [
          { managed = "openid"; }
          { managed = "profile"; }
        ];
      };
      duplicateEmailMapping = extend {
        myAuthentik.oidcApps.miniflux.emailVerified = true;
        myAuthentik.oidcApps.miniflux.propertyMappings = [
          { managed = "email"; }
          { managed = "email"; }
        ];
      };
      expectedEmailVerifiedFailures = [
        "myAuthentik.oidcApps.miniflux.emailVerified: requires exactly one propertyMappings entry with `managed = \"email\"`."
      ];

      fixtureSpec =
        overrides:
        {
          name = "fixture";
          slug = "fixture";
          displayName = "Fixture";
          authentikGroup = "Users";
          clientType = "confidential";
          publicClient = false;
          grantTypes = [
            "authorization_code"
            "refresh_token"
          ];
          emailVerified = false;
          openInNewTab = true;
          metaIcon = null;
          launchUrl = "https://fixture.example";
          propertyMappings = [
            {
              managed = "openid";
              keyOf = null;
            }
            {
              managed = "email";
              keyOf = null;
            }
            {
              managed = "profile";
              keyOf = null;
            }
          ];
          redirectUris = [
            {
              matchingMode = "strict";
              url = "https://fixture.example/callback";
            }
          ];
        }
        // overrides;

      validationFixtures = [
        {
          name = "unparsable-extra";
          spec = fixtureSpec { };
          extras = [
            ''
              - model: authentik_core.group
                identifiers: [unclosed
            ''
          ];
          expect = "failure";
          messages = [ "invalid YAML" ];
        }
        {
          name = "mapping-extra";
          spec = fixtureSpec { };
          extras = [
            ''
              model: authentik_core.group
              identifiers:
                name: fixture-group
            ''
          ];
          expect = "failure";
          messages = [ "invalid YAML" ];
        }
        {
          name = "document-separator";
          spec = fixtureSpec { };
          extras = [
            ''
              ---
              - model: authentik_core.group
            ''
          ];
          expect = "failure";
          messages = [ "invalid YAML" ];
        }
        {
          name = "entries-mapping";
          yaml = ''
            ---
            version: 1
            metadata:
              name: fixture
            entries:
              model: authentik_core.group
          '';
          expect = "failure";
          messages = [ "entries must be a sequence" ];
        }
        {
          name = "unknown-tag";
          spec = fixtureSpec { };
          extras = [
            ''
              - model: authentik_core.group
                identifiers:
                  name: !Keyof fixture-group
            ''
          ];
          expect = "failure";
          messages = [ "unsupported tag !Keyof" ];
        }
        {
          name = "forward-keyof";
          spec = fixtureSpec { };
          extras = [
            ''
              - model: authentik_core.group
                id: first
                identifiers:
                  name: !KeyOf second
              - model: authentik_core.group
                id: second
                identifiers:
                  name: second
            ''
          ];
          expect = "failure";
          messages = [ ''!KeyOf "second" references an entry defined later'' ];
        }
        {
          name = "self-keyof";
          spec = fixtureSpec { };
          extras = [
            ''
              - model: authentik_core.group
                id: self-reference
                identifiers:
                  name: !KeyOf self-reference
            ''
          ];
          expect = "failure";
          messages = [
            ''!KeyOf "self-reference" must reference an entry defined earlier''
          ];
        }
        {
          name = "absent-keyof";
          spec = fixtureSpec { };
          extras = [
            ''
              - model: authentik_core.group
                id: gone
                state: absent
                identifiers:
                  name: gone
              - model: authentik_core.group
                identifiers:
                  name: !KeyOf gone
            ''
          ];
          expect = "failure";
          messages = [ ''!KeyOf "gone" references an entry with state: absent'' ];
        }
        {
          name = "dangling-keyof";
          spec = fixtureSpec {
            propertyMappings = [
              {
                managed = "openid";
                keyOf = null;
              }
              {
                managed = null;
                keyOf = "scope-missing";
              }
            ];
          };
          extras = [ ];
          expect = "failure";
          messages = [ ''!KeyOf "scope-missing" has no matching entry'' ];
        }
        {
          name = "integer-id";
          spec = fixtureSpec { };
          extras = [
            ''
              - model: authentik_core.group
                id: 123
                identifiers:
                  name: numeric
            ''
          ];
          expect = "failure";
          messages = [ "entry id must be a string" ];
        }
        {
          name = "duplicate-id";
          spec = fixtureSpec { };
          extras = [
            ''
              - model: authentik_core.group
                id: duplicate
                identifiers:
                  name: first
              - model: authentik_core.group
                id: duplicate
                identifiers:
                  name: second
            ''
          ];
          expect = "failure";
          messages = [ ''duplicate entry id "duplicate"'' ];
        }
        {
          name = "duplicate-key";
          spec = fixtureSpec { };
          extras = [
            ''
              - model: authentik_core.group
                identifiers:
                  name: first
                  name: second
            ''
          ];
          expect = "failure";
          messages = [ ''duplicate mapping key "name"'' ];
        }
        {
          name = "non-mapping-entry";
          spec = fixtureSpec { };
          extras = [
            ''
              - just-a-scalar
            ''
          ];
          expect = "failure";
          messages = [ "entries[0] must be a mapping" ];
        }
        {
          name = "display-no";
          spec = fixtureSpec {
            name = "display-no";
            slug = "display-no";
            displayName = "No";
          };
          extras = [ ];
          expect = "success";
          stringScalars = [ "No" ];
        }
        {
          name = "emoji";
          spec = fixtureSpec {
            name = "emoji";
            slug = "emoji";
            displayName = "Feed 🌍";
          };
          extras = [ ];
          expect = "success";
          stringScalars = [ "Feed 🌍" ];
        }
      ];

      validationFixtureManifest = pkgs.writeText "oidc-blueprint-validation-fixtures.json" (
        builtins.toJSON validationFixtures
      );
      malformedExtraFixture = pkgs.writeText "oidc-malformed-extra.yaml" ''
        - model: authentik_core.group
          identifiers: [unclosed
      '';
      malformedExtraConfig = extend {
        myAuthentik.oidcApps.miniflux.extraEntries = [ malformedExtraFixture ];
      };
      danglingKeyOfConfig = extend {
        myAuthentik.oidcApps.miniflux.propertyMappings = [
          { managed = "openid"; }
          { keyOf = "scope-missing"; }
        ];
      };
      malformedExtraFailure = pkgs.testers.testBuildFailure (
        renderedBlueprintFrom malformedExtraConfig "miniflux"
      );
      danglingKeyOfFailure = pkgs.testers.testBuildFailure (
        renderedBlueprintFrom danglingKeyOfConfig "miniflux"
      );

      baselineFailures = failures base.config;
      gotMappingFailures = failures badMappings;
      gotEmailVerifiedFailures = failures emailVerifiedWithoutMapping;
      gotDuplicateEmailFailures = failures duplicateEmailMapping;
      problems =
        lib.optional (endpointFailures != [ ]) "endpoint contract: ${builtins.toJSON endpointFailures}"
        ++ lib.optional (
          slugOverrideGot != slugOverrideWant
        ) "slug override: ${builtins.toJSON slugOverrideGot} != ${builtins.toJSON slugOverrideWant}"
        ++
          lib.optional (apps.miniflux.launchUrl != minifluxLaunch)
            "baseline launchUrl: ${builtins.toJSON apps.miniflux.launchUrl} != ${builtins.toJSON minifluxLaunch}"
        ++ lib.optional (
          apps.miniflux.metaIcon != minifluxIcon
        ) "baseline metaIcon: ${builtins.toJSON apps.miniflux.metaIcon} != ${builtins.toJSON minifluxIcon}"
        ++
          lib.optional (slugOverrideLaunch != minifluxLaunch)
            "slug override changed launchUrl: ${builtins.toJSON slugOverrideLaunch} != ${builtins.toJSON minifluxLaunch}"
        ++
          lib.optional (slugOverrideIcon != minifluxIcon)
            "slug override changed metaIcon: ${builtins.toJSON slugOverrideIcon} != ${builtins.toJSON minifluxIcon}"
        ++ lib.optional (
          hostOverrideLaunch != "https://feeds.fixture.example"
        ) "Caddy host override did not change launchUrl: ${builtins.toJSON hostOverrideLaunch}"
        ++
          lib.optional (hostOverrideIcon != minifluxIcon)
            "Caddy host override changed metaIcon: ${builtins.toJSON hostOverrideIcon} != ${builtins.toJSON minifluxIcon}"
        ++
          lib.optional (defaultGrantTypesGot != defaultGrantTypesWant)
            "default grantTypes: ${builtins.toJSON defaultGrantTypesGot} != ${builtins.toJSON defaultGrantTypesWant}"
        ++ lib.optional (
          !(rejects invalidSlug.myAuthentik.oidcApps.miniflux.slug)
        ) "invalid slug was accepted"
        ++ lib.optional (
          !(rejects invalidClientType.myAuthentik.oidcApps.miniflux.clientType)
        ) "invalid clientType was accepted"
        ++ lib.optional (
          !(rejects invalidGrantType.myAuthentik.oidcApps.miniflux.grantTypes)
        ) "invalid grantType was accepted"
        ++ lib.optional (
          !(rejects nullGrantType.myAuthentik.oidcApps.miniflux.grantTypes)
        ) "null grantType was accepted"
        ++ lib.optional (
          !(rejects (builtins.deepSeq invalidMatchingMode.myAuthentik.oidcApps.miniflux.redirectUris true))
        ) "invalid matchingMode was accepted"
        ++ lib.optional (
          !(rejects (builtins.deepSeq invalidRedirect.myAuthentik.oidcApps.miniflux.redirectUris true))
        ) "invalid redirect URL was accepted"
        ++ lib.optional (
          baselineFailures != [ ]
        ) "baseline produced oidcApps assertions: ${builtins.toJSON baselineFailures}"
        ++
          lib.optional (gotMappingFailures != expectedMappingFailures)
            "propertyMappings assertion messages: ${builtins.toJSON gotMappingFailures} != ${builtins.toJSON expectedMappingFailures}"
        ++
          lib.optional (gotEmailVerifiedFailures != expectedEmailVerifiedFailures)
            "emailVerified assertion messages: ${builtins.toJSON gotEmailVerifiedFailures} != ${builtins.toJSON expectedEmailVerifiedFailures}"
        ++
          lib.optional (gotDuplicateEmailFailures != expectedEmailVerifiedFailures)
            "duplicate email mapping assertion messages: ${builtins.toJSON gotDuplicateEmailFailures} != ${builtins.toJSON expectedEmailVerifiedFailures}";
      report = lib.concatStringsSep "\n" problems;
    in
    {
      checks = lib.optionalAttrs (system == "x86_64-linux") {
        authentik-oidc-contract =
          pkgs.runCommand "authentik-oidc-contract"
            {
              passAsFile = [ "report" ];
              inherit
                report
                validationFixtureManifest
                malformedExtraFailure
                danglingKeyOfFailure
                ;
              nativeBuildInputs = [
                (pkgs.python3.withPackages (ps: [ ps.pyyaml ]))
              ];
            }
            ''
              if [ -s "$reportPath" ]; then
                cat "$reportPath"
                exit 1
              fi
              python3 ${../apps/_authentik/oidc-blueprint-validation-test.py} \
                ${../apps/_authentik/render-oidc-blueprint.py} \
                ${../apps/_authentik/validate-oidc-blueprint.py} \
                ${validationFixtureManifest}
              grep -F 'miniflux: line ' "$malformedExtraFailure/testBuildFailure.log"
              grep -F 'invalid YAML' "$malformedExtraFailure/testBuildFailure.log"
              grep -F 'miniflux: line ' "$danglingKeyOfFailure/testBuildFailure.log"
              grep -F '!KeyOf "scope-missing" has no matching entry' \
                "$danglingKeyOfFailure/testBuildFailure.log"
              python3 ${../apps/_authentik/oidc-email-verified-test.py} \
                ${renderedBlueprint "komga"}/komga.yaml \
                ${renderedBlueprint "manyfold"}/manyfold.yaml \
                ${renderedBlueprint "shelfmark"}/shelfmark.yaml \
                ${renderedBlueprint "miniflux"}/miniflux.yaml
              echo "authentik-oidc-contract passed"
              touch "$out"
            '';
      };
    };
}
