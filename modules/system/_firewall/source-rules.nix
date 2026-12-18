# Source-restricted accepts in the NixOS iptables firewall: one rule
# declaration renders both its `extraCommands` add and its tolerant
# `extraStopCommands` delete from the same match arguments, so the pair
# cannot drift apart.
#
# A private helper rather than a `my*` option: each caller assigns the
# result to its own `networking.firewall`, so the rules land in the
# firewall programs exactly where that module's definition sits. A central
# renderer would emit them as one block at its own module position, which
# reorders the start/stop programs on every host.
#
# A rule is `{ protocol; source; destinationPorts; family ? "ipv4"; }` and
# appends one `nixos-fw -> nixos-fw-accept` rule per port, in list order.
# Every field reaches a shell command, so each is checked against an
# allowlist of canonical forms: `protocol` "tcp" or "udp"; `source` a
# dotted-quad IPv4 address or network (no leading zeros, prefix 1-32, host
# bits clear); ports integers 1-65535; `family` "ipv4" only. Anything else
# fails evaluation.
#
# This only appends to `nixos-fw`. Precedence over other chains (the IoT
# deny jump that iot-network.nix inserts at position 1) and rules in other
# chains stay with their owners. checks.firewall-source-rules holds the
# fixtures.
{ lib }:
let
  octet = "(0|[1-9][0-9]?|1[0-9][0-9]|2[0-4][0-9]|25[0-5])";
  ipv4 = builtins.match "${octet}\\.${octet}\\.${octet}\\.${octet}(/([1-9]|[12][0-9]|3[0-2]))?";
  keys = [
    "destinationPorts"
    "family"
    "protocol"
    "source"
  ];
  required = [
    "destinationPorts"
    "protocol"
    "source"
  ];

  fail = msg: throw "firewall source rule: ${msg}";
  show = builtins.toJSON;

  # 192.168.10.5/24 names a host inside a network; require the network
  # address so the rule reads as exactly the range it admits.
  hostBitsClear =
    m:
    let
      address = lib.foldl' (acc: o: acc * 256 + builtins.fromJSON o) 0 (lib.sublist 0 4 m);
      prefix = lib.elemAt m 5;
      hostSize = lib.foldl' (acc: _: acc * 2) 1 (lib.range 1 (32 - builtins.fromJSON prefix));
    in
    prefix == null || lib.mod address hostSize == 0;

  checkSource =
    s:
    let
      m = if builtins.isString s then ipv4 s else null;
    in
    if m == null then
      fail "source ${show s} is not an IPv4 address or network in dotted-quad/prefix form"
    else if !hostBitsClear m then
      fail "source ${s} has host bits set; use its network address"
    else
      s;

  checkPort =
    p:
    if builtins.isInt p && p >= 1 && p <= 65535 then
      p
    else
      fail "destination port ${show p} is not an integer 1-65535";

  check =
    rule:
    if !builtins.isAttrs rule then
      fail "${show rule} is not an attribute set"
    else
      let
        unknown = lib.subtractLists keys (lib.attrNames rule);
        missing = lib.subtractLists (lib.attrNames rule) required;
        family = rule.family or "ipv4";
        ports = rule.destinationPorts;
      in
      if unknown != [ ] then
        fail "unknown field(s) ${lib.concatStringsSep ", " unknown}"
      else if missing != [ ] then
        fail "missing field(s) ${lib.concatStringsSep ", " missing}"
      else if family != "ipv4" then
        fail "family ${show family} is not \"ipv4\""
      else if
        !(lib.elem rule.protocol [
          "tcp"
          "udp"
        ])
      then
        fail "protocol ${show rule.protocol} is not \"tcp\" or \"udp\""
      else if !(builtins.isList ports) || ports == [ ] then
        fail "destinationPorts ${show ports} is not a non-empty list"
      else
        {
          inherit (rule) protocol;
          source = checkSource rule.source;
          destinationPorts = map checkPort ports;
        };

  matches =
    rules:
    lib.concatMap (
      r:
      map (port: "nixos-fw -p ${r.protocol} -s ${r.source} --dport ${toString port}") r.destinationPorts
    ) (map check rules);
  lines = f: rules: lib.concatMapStrings (m: f m + "\n") (matches rules);
in
{
  # A list keeps the caller's order, which is the order the rules are
  # appended in.
  render = rules: {
    extraCommands = lines (m: "iptables -A ${m} -j nixos-fw-accept") rules;
    extraStopCommands = lines (m: "iptables -D ${m} -j nixos-fw-accept || true") rules;
  };
}
