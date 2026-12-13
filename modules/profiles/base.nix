# Core NixOS configuration shared by hosts.
{ config, inputs, ... }:
let
  sshKeysDir = ./_ssh-keys;
  # Every key here becomes an authorized key for the primary user on
  # every host, and wheel is passwordless — so anything in this
  # directory is passwordless root across the fleet. Human login keys
  # only; see modules/profiles/_ssh-keys/README.md.
  pubKeys = config.flake.lib.fleetSshKeys sshKeysDir;
in
{
  flake.modules.nixos.base =
    {
      config,
      lib,
      pkgs,
      hostSpec,
      ...
    }:
    {
      imports = [
        inputs.home-manager.nixosModules.home-manager
        inputs.sops-nix.nixosModules.sops
        ../system/observability-options.nix
      ];
      environment.enableAllTerminfo = true;
      hardware.enableRedistributableFirmware = true;
      nixpkgs.config.allowUnfree = true;

      # Retain rollback generations beyond the weekly upgrade cadence, paired
      # with nix-maintenance.nix GC retention. Only systemd-boot reads this.
      boot.loader.systemd-boot.configurationLimit = lib.mkDefault 20;

      # vfat ignores chmod; umask keeps the bootloader random seed private.
      # Keep mount-option overrides here so they can apply via remount without
      # changing the disko layout (see docs/agents/testing-and-bootstrap.md).
      fileSystems."/boot".options = lib.mkForce [
        "defaults"
        "umask=0077"
      ];

      environment.systemPackages = with pkgs; [
        openssh
        vim
        neovim
        git
        curl
        wget
      ];
      i18n.defaultLocale = lib.mkDefault "en_CA.UTF-8";
      time.timeZone = lib.mkDefault "America/Edmonton";
      security.sudo.extraConfig = ''
        Defaults lecture = never
        Defaults pwfeedback
        Defaults timestamp_timeout=120
        Defaults env_keep+=SSH_AUTH_SOCK
      '';
      security.sudo.wheelNeedsPassword = false;
      nix = {
        registry = lib.mapAttrs (_: value: { flake = value; }) inputs;
        nixPath = lib.mapAttrsToList (key: value: "${key}=${value.to.path}") config.nix.registry;
        optimise.automatic = true;

        settings = {
          connect-timeout = 5;
          log-lines = 25;
          min-free = 128000000; # 128MB
          max-free = 1000000000; # 1GB
          trusted-users = [ "@wheel" ];
          warn-dirty = false;
          allow-import-from-derivation = true;
          experimental-features = [
            "nix-command"
            "flakes"
          ];
        };
      };
      users.mutableUsers = false;
      users.users.${hostSpec.username} = {
        name = hostSpec.username;
        shell = pkgs.zsh;
        inherit (hostSpec) home;
        isNormalUser = true;
        hashedPasswordFile = config.sops.secrets."passwords/${hostSpec.username}".path;
        description = hostSpec.userFullName;
        openssh.authorizedKeys.keys = pubKeys;
        extraGroups =
          let
            ifTheyExist = groups: builtins.filter (group: builtins.hasAttr group config.users.groups) groups;
          in
          lib.flatten [
            "wheel"
            (ifTheyExist [
              "audio"
              "video"
              "docker"
              "git"
              "networkmanager"
              "plugdev"
              "scanner"
              "lp"
              "render"
              "servers"
            ])
          ];
      };

      programs.zsh.enable = true;
      programs.git.enable = true;

      systemd.tmpfiles.rules =
        let
          user = config.users.users.${hostSpec.username}.name;
          inherit (config.users.users.${hostSpec.username}) group;
        in
        [
          "d /home/${hostSpec.username}/.ssh 0750 ${user} ${group} -"
          "d /home/${hostSpec.username}/.ssh/sockets 0750 ${user} ${group} -"
        ];

      home-manager = {
        useGlobalPkgs = true;
        useUserPackages = true;
        backupFileExtension = "hm-backup";
        extraSpecialArgs = {
          inherit inputs hostSpec;
        };
        # sharedModules supplies the configuration for this user.
        users.${hostSpec.username} = { };
        sharedModules = [
          (
            let
              # Seed the public half only if this host has a fleet login key.
              # SSH can derive it from the private key when no file is seeded.
              hostPubKey = sshKeysDir + "/id_${hostSpec.hostName}.pub";
            in
            {
              home = {
                username = lib.mkDefault hostSpec.username;
                homeDirectory = lib.mkDefault hostSpec.home;
                stateVersion = lib.mkDefault "23.05";
                file = lib.optionalAttrs (builtins.pathExists hostPubKey) {
                  ".ssh/id_ed25519.pub".source = hostPubKey;
                };
              };
            }
          )
        ];
      };
    };
}
