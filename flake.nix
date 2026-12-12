{
  description = "NixOS configs";

  # ...

  outputs = inputs: inputs.flake-parts.lib.mkFlake { inherit inputs; } (inputs.import-tree ./modules);

  inputs = {
    flake-parts.url = "github:hercules-ci/flake-parts";
    flake-parts.inputs.nixpkgs-lib.follows = "nixpkgs";
    import-tree.url = "github:vic/import-tree";
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    nixpkgs-darwin.url = "github:NixOS/nixpkgs/nixpkgs-26.11";
    # nix-darwin asserts its release matches the nixpkgs it follows. Keep this
    # line directly under nixpkgs-darwin: one Renovate match spans both and
    # moves them together, gated on the nixpkgs release branch existing.
    nix-darwin.url = "github:nix-darwin/nix-darwin/nix-darwin-26.11";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs-darwin";
    # The next two are for pinning to stable vs unstable regardless of what the above is set to
    # This is particularly useful when an upcoming stable release is in beta because you can effectively
    # keep 'nixpkgs-stable' set to stable for critical packages while setting 'nixpkgs' to the beta branch to
    # get a jump start on deprecation changes.
    # For per-package channel selection, see docs/agents/app-packaging.md.
    nixpkgs-stable.url = "github:NixOS/nixpkgs/nixos-26.11";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    hardware.url = "github:nixos/nixos-hardware";
    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Stylix pins its own nixpkgs internally, so the channel lag mostly
    # affects whether its HM/NixOS module APIs still match.
    stylix.url = "github:danth/stylix/release-26.11";
    nix-flatpak.url = "github:gmodena/nix-flatpak/?ref=latest";
    # Declarative partitioning and formatting
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Secrets management. See ./docs/agents/secrets.md
    sops-nix = {
      url = "github:mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Game streaming server for Moonlight clients. Each stream runs in its
    # own headless compositor, so it doesn't depend on the host's physical
    # display being awake (see modules/desktop/moonshine.nix, issue #119).
    # Follows our nixpkgs so the Vulkan WSI layer it drops into
    # /run/opengl-driver matches the system's loader and driver.
    moonshine = {
      url = "github:hgaiser/moonshine";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    systems.url = "github:nix-systems/default";
    git-hooks.url = "github:cachix/git-hooks.nix";
    git-hooks.inputs.nixpkgs.follows = "nixpkgs";
    #
    # ========= Personal Repositories =========
    #
    # Private secrets repo.  See ./docs/agents/secrets.md
    # Authenticate via ssh and use shallow clone. SSH (not HTTPS) so the
    # nightly `nixos-upgrade.service` on impermanent server hosts can
    # fetch with a system-level deploy key — root has no HTTPS creds and
    # the user's home-manager-managed SSH key isn't materialized at
    # 04:40 when the timer fires (see modules/system/auto-rebuild.nix).
    nix-secrets = {
      url = "git+ssh://git@github.com/ianepreston/nix-secrets.git?ref=paperless-lookup-prod&rev=3b929d64de21548031ffda279967d16a6a83ae12&shallow=1";
      inputs = { };
    };
    # Native NixOS module for authentik (server, worker, outposts).
    # Upstream warns against overriding nixpkgs via follows because
    # python deps in the lockfile are pinned together; let it use its
    # own locked nixpkgs.
    authentik-nix.url = "github:nix-community/authentik-nix";
    # SparkyFitness (nutrition / fitness tracker). Not in nixpkgs and
    # never will be — the licence is a custom non-commercial,
    # source-available grant — but upstream ships its own flake with a
    # `services.sparkyfitness` NixOS module, so the native path is
    # available anyway. Renovate monitors the release tag and the
    # renovate-hashes workflow follows its PR branch with a scoped
    # `nix flake update sparkyfitness`. Rewriting the tag WITHOUT updating
    # the lock changes nothing — evaluation reads flake.lock, not the URL.
    #
    # Not `inputs.follows`-ed onto our nixpkgs: same call as
    # authentik-nix. The packages are two pnpm builds against upstream's
    # own pinned nixos-unstable (node 24 + pnpm 10), and repointing them
    # at our stable channel is the kind of change only upstream can test
    # — and upstream explicitly doesn't test the nix path at all.
    sparkyfitness.url = "github:CodeWithCJ/SparkyFitness/v1.13.2";
    # QMD (on-device markdown search) for the Obsidian vault on terra; see
    # modules/programs/qmd.nix. Not `inputs.follows`-ed: upstream's
    # node_modules output hash is tied to the bun in its own locked nixpkgs,
    # so the package and that nixpkgs move together. Renovate tracks the tag
    # and the renovate-hashes workflow re-locks it; by hand, move the tag
    # *and* run `nix flake update qmd`.
    qmd.url = "github:tobi/qmd/v2.9.0";
    # Omnigent (agent control plane): server NixOS module and desktop HM module.
    # Tracks omnigent-nix main; the exact rev lives in flake.lock. Follows
    # nixpkgs-unstable because our `nixpkgs` (26.05) has no electron_45, which
    # the desktop needs. Bump with `nix flake update omnigent` (renovate's nix
    # manager is off).
    omnigent = {
      url = "github:ianepreston/omnigent-nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    # Declarative state preservation across ephemeral root reboots.
    # See modules/system/preservation-server.nix and the server hosts'
    # disko configs (btrfs blank-snapshot rollback in initrd).
    preservation = {
      url = "github:nix-community/preservation";
    };
  };
}
