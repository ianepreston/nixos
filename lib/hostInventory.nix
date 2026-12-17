# The host inventory, published as `flake.lib.hostInventory`
# (modules/flake/lib.nix): the per-host facts Task wrappers read instead of
# keeping their own host or user lists. See
# docs/agents/testing-and-bootstrap.md#host-inventory.
#
# It reads hostSpecs, the names (never the values) of the flake's
# configurations and the typed `myHostInventory.externalSshTargets`
# contributions, so building or querying it evaluates no configuration and
# contacts no host. A host joins a default target list only through its own
# hostSpec order field; nothing is inferred from a configuration existing.
# Any problem throws when the inventory is read, naming the fix.
{ lib }:
{
  hostSpecs,
  # { nixos = <nixosConfigurations>; darwin = ...; home = ...; }
  configurations,
  externalSshTargets,
}:
let
  show = lib.concatStringsSep ", ";
  # Names are split on whitespace by the shell wrappers.
  validName = name: builtins.match "[A-Za-z0-9][A-Za-z0-9._-]*" name != null;

  kindsOf = name: lib.filter (kind: configurations.${kind} ? ${name}) (lib.attrNames configurations);
  kindOf =
    name:
    let
      kinds = kindsOf name;
    in
    if kinds == [ ] then null else lib.head kinds;

  # { name; order; } entries sorted by order; a shared order is a problem.
  ordered = entries: map (entry: entry.name) (lib.sort (a: b: a.order < b.order) entries);
  sharedOrders =
    field: entries:
    lib.concatMap (
      order:
      let
        names = map (entry: entry.name) (lib.filter (entry: entry.order == order) entries);
      in
      lib.optional (lib.length names > 1) "${field} ${toString order} is shared by ${show names}"
    ) (lib.unique (map (entry: entry.order) entries));

  hostEntries =
    field:
    lib.mapAttrsToList (name: spec: {
      inherit name;
      order = spec.${field};
    }) (lib.filterAttrs (_: spec: spec.${field} != null) hostSpecs);

  buildAllEntries = hostEntries "buildAllOrder";
  sshAuditEntries =
    hostEntries "sshAuditOrder"
    ++ lib.mapAttrsToList (name: target: {
      inherit name;
      order = target.sshAuditOrder;
    }) externalSshTargets;

  problems =
    lib.concatMap (
      name:
      lib.optional (
        lib.length (kindsOf name) > 1
      ) "${name} names configurations of kinds ${show (kindsOf name)}"
    ) (lib.attrNames hostSpecs)
    ++ map (
      entry: "hostSpecs.${entry.name}.buildAllOrder is set, but ${entry.name} is not a nixosConfiguration"
    ) (lib.filter (entry: kindOf entry.name != "nixos") buildAllEntries)
    ++ map (
      entry: "hostSpecs.${entry.name}.sshAuditOrder is set, but ${entry.name} has no flake configuration"
    ) (lib.filter (entry: kindOf entry.name == null) (hostEntries "sshAuditOrder"))
    ++ map (
      name:
      "myHostInventory.externalSshTargets.${name} is a hostSpecs host; set hostSpecs.${name}.sshAuditOrder instead"
    ) (lib.attrNames (lib.intersectAttrs hostSpecs externalSshTargets))
    ++ map (entry: "${entry.name} is not a valid inventory target name") (
      lib.filter (entry: !validName entry.name) (buildAllEntries ++ sshAuditEntries)
    )
    ++ sharedOrders "buildAllOrder" buildAllEntries
    ++ sharedOrders "sshAuditOrder" sshAuditEntries;
in
if problems != [ ] then
  throw "hostInventory: ${lib.concatStringsSep "; " problems}"
else
  {
    # Every hostSpecs host. configurationKind is null for a hostSpec without
    # a configuration.
    hosts = lib.mapAttrs (name: spec: {
      configurationKind = kindOf name;
      inherit (spec) username;
      buildAll = spec.buildAllOrder != null;
      sshAudit = spec.sshAuditOrder != null;
    }) hostSpecs;
    # `task build-all` targets, in buildAllOrder.
    buildAll = ordered buildAllEntries;
    # `task ssh:verify-keys` default HOSTS: flake hosts and external targets
    # together, in sshAuditOrder.
    sshAudit = ordered sshAuditEntries;
  }
