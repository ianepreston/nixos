{
  description = "NixOS configs";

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
    # Per-package channel selection: docs/agents/app-packaging.md.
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
    # Use SSH for unattended root fetches with a system deploy key.
    # Authentication and secret workflows: docs/agents/secrets.md.
    nix-secrets = {
      url = "git+ssh://git@github.com/ianepreston/nix-secrets.git?ref=chore/1602-remove-bindery&rev=8707d2b27d2323347504088b4a59a3b645a6732b&shallow=1";
      inputs = { };
    };
    # Native NixOS module for authentik (server, worker, outposts).
    # Upstream warns against overriding nixpkgs via follows because
    # python deps in the lockfile are pinned together; let it use its
    # own locked nixpkgs.
    authentik-nix.url = "github:nix-community/authentik-nix";
    # SparkyFitness ships a native NixOS module. Its non-commercial licence
    # excludes it from nixpkgs. Keep upstream's nixpkgs for its coupled pnpm builds.
    # Move the tag *and* run `nix flake update sparkyfitness`; eval reads flake.lock.
    # Input update workflow: docs/agents/app-packaging.md.
    sparkyfitness.url = "github:CodeWithCJ/SparkyFitness/v1.14.1";
    # Keep QMD's own nixpkgs: its node_modules hash depends on that pin's bun.
    # Move the tag *and* run `nix flake update qmd`; eval reads flake.lock.
    # Input update workflow: docs/agents/app-packaging.md.
    qmd.url = "github:tobi/qmd/v2.9.0";
    # Omnigent server NixOS and desktop HM modules. The desktop needs electron_45
    # from nixpkgs-unstable. Update the locked main revision with nix flake update omnigent.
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
