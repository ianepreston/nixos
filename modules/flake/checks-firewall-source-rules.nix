# Fixtures for the source-restricted accept helper
# (modules/system/_firewall/source-rules.nix), evaluated without a host:
#   - accept: the rules flaresolverr, omada and vector declare render their
#     exact add and tolerant delete commands, in declaration order, with
#     identical match arguments;
#   - reject: every malformed field fails evaluation instead of reaching a
#     shell command.
# The report is empty when all hold.
_: {
  perSystem =
    { pkgs, lib, ... }:
    let
      inherit (import ../system/_firewall/source-rules.nix { inherit lib; }) render;

      rule = source: protocol: port: {
        inherit protocol source;
        destinationPorts = [ port ];
      };
      flaresolverr = rule "192.168.10.0/24" "tcp" 8191;
      omadaInfra = rule "192.168.15.0/24" "tcp" 8043;
      omadaInfraUpgrade = rule "192.168.15.0/24" "tcp" 8044;
      omadaLan = rule "192.168.10.0/24" "tcp" 8043;
      omadaLanUpgrade = rule "192.168.10.0/24" "tcp" 8044;
      vectorSyslog = rule "192.168.10.1" "udp" 514;

      add = m: "iptables -A nixos-fw ${m} -j nixos-fw-accept\n";
      del = m: "iptables -D nixos-fw ${m} || true\n";
      pair = ms: {
        extraCommands = lib.concatMapStrings add ms;
        extraStopCommands = lib.concatMapStrings (m: del "${m} -j nixos-fw-accept") ms;
      };

      accept = {
        flaresolverr = {
          rules = [ flaresolverr ];
          want = pair [ "-p tcp -s 192.168.10.0/24 --dport 8191" ];
        };
        omada = {
          rules = [
            omadaInfra
            omadaInfraUpgrade
            omadaLan
            omadaLanUpgrade
          ];
          want = pair [
            "-p tcp -s 192.168.15.0/24 --dport 8043"
            "-p tcp -s 192.168.15.0/24 --dport 8044"
            "-p tcp -s 192.168.10.0/24 --dport 8043"
            "-p tcp -s 192.168.10.0/24 --dport 8044"
          ];
        };
        vector = {
          rules = [ vectorSyslog ];
          want = pair [ "-p udp -s 192.168.10.1 --dport 514" ];
        };
        explicit-family-and-ports = {
          rules = [
            (
              omadaLan
              // {
                family = "ipv4";
                destinationPorts = [
                  1
                  65535
                ];
              }
            )
          ];
          want = pair [
            "-p tcp -s 192.168.10.0/24 --dport 1"
            "-p tcp -s 192.168.10.0/24 --dport 65535"
          ];
        };
        host-prefix = {
          rules = [ (rule "192.168.10.1/32" "udp" 514) ];
          want = pair [ "-p udp -s 192.168.10.1/32 --dport 514" ];
        };
      };

      withSource = s: flaresolverr // { source = s; };
      withPorts = ps: flaresolverr // { destinationPorts = ps; };
      reject = {
        source-trailing-space = withSource "192.168.10.0/24 ";
        source-inner-space = withSource "192.168.10.0 /24";
        source-semicolon = withSource "192.168.10.0/24;reboot";
        source-dollar = withSource "$(id)";
        source-newline = withSource "192.168.10.0/24\n-j ACCEPT";
        source-non-ascii = withSource "192.168.10.０/24";
        source-prefix-33 = withSource "192.168.10.0/33";
        source-prefix-0 = withSource "0.0.0.0/0";
        source-empty-prefix = withSource "192.168.10.0/";
        source-leading-zero = withSource "192.168.010.0/24";
        source-octet-256 = withSource "192.168.256.0/24";
        source-host-bits = withSource "192.168.10.5/24";
        source-hostname = withSource "router.lan";
        source-ipv6 = withSource "fe80::/64";
        source-empty = withSource "";
        source-not-string = withSource 3232238080;
        port-0 = withPorts [ 0 ];
        port-65536 = withPorts [ 65536 ];
        port-string = withPorts [ "8191" ];
        port-float = withPorts [ 8191.0 ];
        ports-empty = withPorts [ ];
        ports-not-list = withPorts 8191;
        protocol-icmp = flaresolverr // {
          protocol = "icmp";
        };
        protocol-upper = flaresolverr // {
          protocol = "TCP";
        };
        protocol-injection = flaresolverr // {
          protocol = "tcp -j ACCEPT;";
        };
        family-ipv6 = flaresolverr // {
          family = "ipv6";
        };
        unknown-field = flaresolverr // {
          chain = "INPUT";
        };
        missing-source = removeAttrs flaresolverr [ "source" ];
        not-attrs = "192.168.10.0/24";
      };

      acceptProblems = lib.concatLists (
        lib.mapAttrsToList (
          name: c:
          let
            got = render c.rules;
          in
          lib.optional (got != c.want) ''
            accept ${name}: rendered commands differ
              want: ${builtins.toJSON c.want}
              got:  ${builtins.toJSON got}''
        ) accept
      );
      rejectProblems = lib.concatLists (
        lib.mapAttrsToList (
          name: r:
          lib.optional (builtins.tryEval (builtins.deepSeq (render [ r ]) true)).success
            "reject ${name}: ${builtins.toJSON r} rendered instead of failing evaluation"
        ) reject
      );
      report = lib.concatStringsSep "\n" (acceptProblems ++ rejectProblems);
    in
    {
      checks.firewall-source-rules =
        pkgs.runCommand "firewall-source-rules"
          {
            passAsFile = [ "report" ];
            inherit report;
          }
          ''
            ${if report == "" then ''echo "firewall-source-rules passed"'' else ''cat "$reportPath"; exit 1''}
            touch "$out"
          '';
    };
}
