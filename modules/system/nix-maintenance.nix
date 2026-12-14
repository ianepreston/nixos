# Nix maintenance - Simple Aspect
# Periodic store garbage collection + automatic store optimisation,
# plus an interactive-session nofile bump so `sudo nixos-rebuild` and
# other client-side nix invocations don't EMFILE during parallel
# substitution of large closures.
_: {
  flake.modules.nixos.nix-maintenance = _: {
    # Keep four weeks of generations so a subtly-broken auto-upgrade
    # (e.g. an app's HTTP listener regressed but the unit still starts)
    # has rollback targets even if it goes unnoticed past the weekly
    # auto-rebuild cadence. ~1-2 GiB extra in /nix/store is trivial vs.
    # losing every known-good generation. See issue #134.
    #
    # `--delete-older-than` ages out profile generations; it does not
    # protect store paths by age. A path no GC root reaches is collected
    # on the first run after it was built, however new. CI's host builds
    # survive only because the runner records each one as a profile
    # generation (the CI closure roots note in github-runner.nix), so the
    # same rule ages them out. A run deletes a generation only if it is
    # older than 30d, is not the profile's current one and is not the
    # newest one older than 30d. That is no age cap: a generation survives
    # until the profile's next one is also older than 30d, however long
    # that takes, and the current one survives indefinitely.
    nix.gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 30d";
      persistent = true;
    };

    nix.optimise.automatic = true;

    # The nix-daemon already runs with LimitNOFILE=1048576, but the
    # client-side `nix build` invocation inherits the calling user's
    # interactive limits (default 1024). Bump for all login sessions
    # so `task bootstrap:rebuild` / on-host rebuilds don't trip the
    # soft limit while listing /nix/store under load.
    security.pam.loginLimits = [
      {
        domain = "*";
        type = "soft";
        item = "nofile";
        value = "65536";
      }
      {
        domain = "*";
        type = "hard";
        item = "nofile";
        value = "1048576";
      }
    ];
  };
}
