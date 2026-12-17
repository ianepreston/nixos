# Consumers of the default Podman network contract
# (`myContainerNetwork.default`, modules/system/oci-containers.nix) render the
# bridge's subnet, interface and host alias, and the contract refuses a
# Podman network override it would no longer describe.
#
# Each case extends tests-server, which imports the consumers observed here
# (actualbudget, bindery, manyfold, postgresql, sonarr and the firewall
# trust), and compares their rendered values and the contract's assertion
# messages with expectations written out independently of the contract.
# Consumers outside the server profiles, such as spierscraper, are not
# covered. Cases:
#   - baseline: Podman's network settings stay `dns_enabled` only, and proxy
#     trust, pg_hba, firewall trust and connection hosts render today's
#     defaults;
#   - subnet-override / interface-override: setting the default network's
#     subnet or interface fails evaluation instead of leaving the contract
#     stale.
# Every case is its own check, `container-network-contract-<case>`.
{ inputs, ... }:
{
  perSystem =
    {
      pkgs,
      lib,
      system,
      ...
    }:
    let
      base = inputs.self.nixosConfigurations.tests-server;
      extend = module: (base.extendModules { modules = [ module ]; }).config;

      # `assertion` first: the messages only evaluate when failing.
      failures =
        cfg:
        lib.sort lib.lessThan (
          lib.filter (lib.hasPrefix "myContainerNetwork.default") (
            map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions)
          )
        );

      observe =
        cfg:
        let
          containers = cfg.virtualisation.oci-containers.containers;
        in
        {
          podmanNetworkSettings = cfg.virtualisation.podman.defaultNetwork.settings;
          actualTrustedProxies = containers.actualbudget.environment.ACTUAL_TRUSTED_PROXIES;
          binderyTrustedProxy = containers.bindery.environment.BINDERY_TRUSTED_PROXY;
          pgHbaBridgeRule = lib.elem "host  all all 10.88.0.0/16   scram-sha-256" (
            lib.splitString "\n" cfg.services.postgresql.authentication
          );
          bridgeTrusted = lib.elem "podman0" cfg.networking.firewall.trustedInterfaces;
          manyfoldDatabaseHost = containers.manyfold.environment.DATABASE_HOST;
          sonarrContainerUrl = cfg.myServiceEndpoints.sonarr.containerUrl;
          failures = failures cfg;
        };

      baseline = {
        podmanNetworkSettings.dns_enabled = true;
        actualTrustedProxies = "10.88.0.0/16,127.0.0.1/32";
        binderyTrustedProxy = "10.88.0.0/16";
        pgHbaBridgeRule = true;
        bridgeTrusted = true;
        manyfoldDatabaseHost = "host.containers.internal";
        sonarrContainerUrl = "http://host.containers.internal:8989";
        failures = [ ];
      };
      overrideMessage = "myContainerNetwork.default: virtualisation.podman.defaultNetwork.settings must not set `subnets` or `network_interface`; this contract publishes the defaults the Podman module renders, so a different network needs the contract changed with it.";

      cases = {
        baseline = {
          module = { };
          want = baseline;
        };

        subnet-override = {
          module.virtualisation.podman.defaultNetwork.settings.subnets = [
            {
              gateway = "10.89.0.1";
              subnet = "10.89.0.0/16";
            }
          ];
          want = {
            failures = [ overrideMessage ];
          };
        };

        interface-override = {
          module.virtualisation.podman.defaultNetwork.settings.network_interface = "podman9";
          want = {
            failures = [ overrideMessage ];
          };
        };
      };

      caseCheck =
        name: c:
        let
          all = observe (extend c.module);
          # Override cases compare only the assertion messages: rendering the
          # rest is moot once evaluation fails.
          got = if c.want ? podmanNetworkSettings then all else { inherit (all) failures; };
          report = lib.optionalString (got != c.want) ''
            ${name}: rendered container-network consumers or assertions differ
              want: ${builtins.toJSON c.want}
              got:  ${builtins.toJSON got}'';
        in
        pkgs.runCommand "container-network-contract-${name}"
          {
            passAsFile = [ "report" ];
            inherit report;
          }
          ''
            ${
              if report == "" then
                ''echo "container-network-contract ${name} passed"''
              else
                ''cat "$reportPath"; exit 1''
            }
            touch "$out"
          '';
    in
    {
      checks = lib.optionalAttrs (system == "x86_64-linux") (
        lib.mapAttrs' (
          name: c: lib.nameValuePair "container-network-contract-${name}" (caseCheck name c)
        ) cases
      );
    };
}
