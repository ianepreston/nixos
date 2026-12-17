{ inputs, ... }:
{
  config.hostSpecs.xps13 = {
    hostName = "xps13";
    sshAuditOrder = 50;
    inherit (inputs.nix-secrets) email;
  };
}
