# The nix-secrets .sops.yaml generator (scripts/sops-config.py, #508).
#
# - checks.sops-config: synthetic unit tests, every system. No nix-secrets
#   content, sops envelope or host involved.
# - apps.sops-config: the generator with this flake's consumer set baked in
#   (scripts/_sops-matrix/consumers.nix over every nixosConfiguration).
#   `task secrets:sops-config` and scripts/sops-config-apply.sh run it.
# - checks.sops-policy: the same generator in check mode against the locked
#   nix-secrets input. Fails when .sops.yaml was hand-edited, when a host's
#   reads changed without a regenerate, or when a file's envelope is wrapped
#   for recipients other than its rule's. Reads public recipients only.
#
# The app and the policy check evaluate every nixosConfiguration's secrets,
# so they exist on x86_64-linux only: that is where the operator workstations
# and the CI runner are, and `nix flake check --all-systems` would otherwise
# repeat the evaluation per system.
{ self, inputs, ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    let
      python = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      onLinux = pkgs.stdenv.hostPlatform.system == "x86_64-linux";
      consumers = pkgs.writeText "sops-consumers.json" (
        builtins.toJSON (import ../../scripts/_sops-matrix/consumers.nix self.nixosConfigurations)
      );
      sops-config = pkgs.writeShellApplication {
        name = "sops-config";
        runtimeInputs = [ python ];
        text = ''
          exec python3 -I ${../../scripts/sops-config.py} --consumers ${consumers} "$@"
        '';
      };
    in
    {
      checks = {
        sops-config =
          pkgs.runCommand "sops-config-tests"
            {
              nativeBuildInputs = [ python ];
            }
            ''
              cp ${../../scripts/sops-config.py} sops-config.py
              cp ${../../scripts/sops-config-test.py} sops-config-test.py
              python3 sops-config-test.py
              touch "$out"
            '';
      }
      // lib.optionalAttrs onLinux {
        sops-policy = pkgs.runCommand "sops-policy" { } ''
          ${lib.getExe sops-config} --secrets-dir ${inputs.nix-secrets}
          touch "$out"
        '';
      };
      apps = lib.optionalAttrs onLinux {
        sops-config = {
          type = "app";
          program = lib.getExe sops-config;
          meta.description = "Generate or check nix-secrets' .sops.yaml from what each host reads";
        };
      };
    };
}
