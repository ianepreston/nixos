# Shared fleet login-key policy for base.nix and the recovery ISO.
# Only *.pub files are keys; installing a README as authorized_keys is invalid.
# Trust scope and exception rationale: modules/profiles/_ssh-keys/README.md.
dir:
let
  # Reject software keys at evaluation time, including unattended upgrades.
  # Exceptions must be named here and justified in the keys README.
  # penguin is the break-glass path: Crostini cannot access FIDO2 tokens.
  softwareKeyExceptions = [ "id_penguin.pub" ];

  names = builtins.filter (name: builtins.match ".*\\.pub" name != null) (
    builtins.attrNames (builtins.readDir dir)
  );

  isHardwareBacked = name: builtins.substring 0 3 (builtins.readFile (dir + "/${name}")) == "sk-";

  offenders = builtins.filter (
    name: !(isHardwareBacked name || builtins.elem name softwareKeyExceptions)
  ) names;
in
# Check the list before mapping: a throw inside a lazy element can escape
# evaluation checks until authorized_keys is built.
if offenders != [ ] then
  throw ''
    Not hardware-backed: ${builtins.concatStringsSep ", " offenders} in ${toString dir}

    Every *.pub in this directory is an authorized key for the primary
    user on every host — and for root on the recovery ISO — with
    passwordless sudo, so it must be an `sk-ssh-ed25519@openssh.com` /
    `sk-ecdsa-sha2-nistp256@openssh.com` key held on a token you carry.
    Never a machine identity: a host's key lives in nix-secrets and its
    only consumer is GitHub, as a read-only nix-secrets deploy key.

    If this really is a deliberate exception, add it to
    `softwareKeyExceptions` in lib/fleetSshKeys.nix and document why in
    modules/profiles/_ssh-keys/README.md. Do not widen the check.
  ''
else
  map (name: builtins.readFile (dir + "/${name}")) names
