# YubiKey - Multi Context Aspect
# FIDO2/U2F device access for hardware-backed SSH keys (sk-ssh-ed25519),
# plus the client-side wiring that makes the enrolled keys usable.
#
# NixOS half: without these udev rules a normal user can't open the
# /dev/hidraw* node, so `ssh-keygen -t ed25519-sk` fails on a plugged-in
# key even though OpenSSH's sk helper links against libfido2 correctly —
# the "device not found" you get with nothing plugged in is not evidence
# that enrolment will work. libfido2 ships etc/udev/rules.d/70-u2f.rules,
# which services.udev.packages picks up.
#
# FIDO2 talks to the key over hidraw directly and needs no daemon. The
# PIV applet is different: age-plugin-yubikey (the hardware-backed sops
# operator identity, #503) reaches it over PC/SC, so pcscd has to run or
# `age-plugin-yubikey --list` finds nothing even with the token plugged
# in. The libfido2 udev rules do not cover that path.
#
# pcscd runs as the unprivileged `pcscd` user and reaches the token through
# ccid's udev rule, which sets GROUP="pcscd" on `add` events only. A token
# already plugged in when pcscd is first switched on keeps its root-owned
# node, so pcscd logs `LIBUSB_ERROR_ACCESS` and ykman reports "Failed to
# connect". Replug it once (or `udevadm trigger --action=add` on the node).
#
# home-manager half: distributes the two enrolled credentials' *stub*
# files and points ssh at them. See the `tokens` comment below.
{ inputs, ... }:
let
  sopsFile = builtins.toString inputs.nix-secrets + "/sops/sk-stubs.yaml";
  sshKeysDir = ../profiles/_ssh-keys;

  # The enrolled YubiKeys, by the suffix in their file names. Both
  # credentials are *resident* (`-O resident`), so what lives in
  # `ssh/ed25519_sk_<n>` in sk-stubs.yaml is only a credential handle plus
  # the public half — inert without the physical token in hand. It is in
  # sops rather than committed next to the pubkeys because
  # `_ssh-keys/` is contractually pubkeys-only (see its README), and
  # because `~/.ssh/id_ed25519` already arrives by exactly this route.
  #
  # Being resident is what makes this distribution *optional* rather than
  # load-bearing: a machine without the stub can still recover it from the
  # token with `ssh-keygen -K`. This just means you never have to. Never
  # re-run `ssh-keygen -t ed25519-sk` for an existing token — that mints a
  # new credential with a new public key, which then has to be added to
  # `_ssh-keys/` and rebuilt across the fleet.
  tokens = [
    "1"
    "2"
  ];
in
{
  flake.modules.nixos.yubikey =
    { pkgs, ... }:
    {
      services.udev.packages = [ pkgs.libfido2 ];
      services.pcscd.enable = true;
      environment.systemPackages = [
        pkgs.yubikey-manager
        pkgs.age-plugin-yubikey
      ];

      home-manager.sharedModules = [ inputs.self.modules.homeManager.yubikey ];
    };

  flake.modules.homeManager.yubikey =
    { config, lib, ... }:
    let
      inherit (config.home) homeDirectory;
      stubPath = n: "${homeDirectory}/.ssh/id_ed25519_sk_${n}";
    in
    {
      # Self-contained: the workstation profile already pulls in the
      # homeManager sops module via modules/system/sops.nix, but importing
      # it here means this aspect works anywhere it's imported. Module
      # identity dedups the double import.
      imports = [ inputs.self.modules.homeManager.sops ];

      sops.secrets = lib.listToAttrs (
        map (
          n:
          lib.nameValuePair "ssh/ed25519_sk_${n}" {
            inherit sopsFile;
            path = stubPath n;
          }
        ) tokens
      );

      # ssh reads the public half out of the stub itself, so these are a
      # convenience for `ssh-keygen -l` / `ssh-copy-id` rather than a
      # requirement — same role as the `.ssh/id_ed25519.pub` seeding in
      # modules/profiles/base.nix.
      home.file = lib.listToAttrs (
        map (
          n:
          lib.nameValuePair ".ssh/id_ed25519_sk_${n}.pub" {
            source = sshKeysDir + "/id_ed25519_sk_${n}.pub";
          }
        ) tokens
      );

      # `~/.ssh/id_ed25519_sk_<n>` is not one of the file names ssh probes
      # by default (it looks for a bare `id_ed25519_sk`), so the stubs have
      # to be named explicitly or they are never offered.
      #
      # id_ed25519 has to be re-listed even though it *is* a default:
      # OpenSSH appends its built-in identity list only when no
      # IdentityFile was configured at all (readconf.c), so naming the sk
      # keys here would otherwise silently drop the sops-provisioned
      # software key — removing the fallback that keeps a host reachable
      # when no token is plugged in.
      #
      # Order matters, and the software key goes *first* on purpose. A
      # resident credential only exists on its own token, so an sk key
      # listed ahead of it makes every connection attempt a hardware
      # signature: with the other YubiKey in the slot (or none) ssh burns
      # the attempt on `signing failed ... invalid format`, and with the
      # right one it demands a PIN + touch. That breaks unattended ssh —
      # `task deploy:*`'s nix-copy-closure died exactly this way, and the
      # recovery/bootstrap taskfiles fire many discrete ssh calls each.
      #
      # Software-first costs nothing in migration terms: `task
      # ssh:verify-keys` is what deliberately exercises the hardware keys,
      # and once #500 prunes the per-host software keys out of
      # `_ssh-keys/` the servers stop accepting id_ed25519 and these
      # entries take over on their own. At that point drop it from this
      # list (#501). GitHub is the one host that cannot be promoted that
      # way — see the `github.com` block below.
      #
      # Only IdentityFile lives in this `Host * !github.com` block. Every
      # other shared setting (ControlPersist, keepalives, …) stays in
      # `Host *` (modules/system/ssh.nix), so github.com keeps all of
      # them.
      programs.ssh.settings."* !github.com".IdentityFile = [
        "${homeDirectory}/.ssh/id_ed25519"
      ]
      ++ (map stubPath tokens);

      # GitHub gets the sk keys and nothing else.
      #
      # The per-host `ssh/ed25519` is registered on GitHub as a read-only
      # *deploy key* on ianepreston/nix-secrets — that is how a server
      # fetches the private flake input — and deliberately not as an
      # account key. Offered to github.com, GitHub accepts it:
      # authentication succeeds as the deploy-key identity and pushes are
      # then refused with "the key you are authenticating with has been
      # marked as read only".
      #
      # Ordering the sk keys ahead of it is not enough (#1227). With no
      # usable token (an unattended BatchMode call that cannot take the
      # PIN, or no token plugged in) both sk attempts fail and ssh falls
      # through to the deploy key. `ControlPersist yes` then makes that
      # one connection the github.com master for the rest of the session,
      # so every later push, interactive ones included, rides the
      # read-only identity until `ssh -O exit git@github.com`.
      #
      # IdentityFile accumulates across matching blocks and ssh_config
      # cannot clear an inherited one, which is why the software key sits
      # in the `Host * !github.com` block above rather than in `Host *`.
      # Confirm with `ssh -G git@github.com`: only sk_1 and sk_2.
      # IdentitiesOnly keeps agent identities out as well.
      #
      # Practical effect: with a token plugged in and the PIN entered, an
      # sk key signs and fetch and push both work. With no usable token,
      # github.com ssh fails cleanly with `Permission denied (publickey)`
      # and leaves no master behind, so the next attempt with a touch
      # works. User-level unattended fetches over ssh (nix-secrets flake
      # updates, agent `git fetch` through the `insteadOf` rewrite) need
      # a live master — see "Git against origin" in
      # skills/_shared/host-access.md.
      #
      # This costs a PIN + touch per session for git, which
      # ControlPersist collapses to one. It does not affect unattended
      # upgrades: nixos-upgrade fetches nix-secrets as root under its own
      # `GIT_SSH_COMMAND` with `-i <system ssh/ed25519> -o
      # IdentitiesOnly=yes` (see modules/system/auto-rebuild.nix), which
      # never reads this config.
      programs.ssh.settings."github.com" = {
        IdentitiesOnly = true;
        IdentityFile = map stubPath tokens;
      };
    };
}
