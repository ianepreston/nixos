{ inputs, ... }:
{
  config.hostSpecs.toshibachromebook = {
    hostName = "toshibachromebook";
    sshAuditOrder = 60;
    inherit (inputs.nix-secrets) email;
  };
}
