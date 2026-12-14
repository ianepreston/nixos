{ pkgs, inputs, ... }:
let
  pkgsUnstable = import inputs.nixpkgs-unstable {
    inherit (pkgs.stdenv.hostPlatform) system;
    inherit (pkgs) config;
  };
in
{
  home.packages = with pkgs; [
    gh
    curl
    wget
    unzip
    tree
    ripgrep
    fd
    lazygit
    fastfetch
    jq
    openssl
    go-task
    yq-go
    shellcheck
    nixfmt
    sops
    age
    ssh-to-age
    pkgsUnstable.prek
  ];

}
