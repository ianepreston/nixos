{ inputs, ... }:
{
  config.hostSpecs.luna = {
    hostName = "luna";
    buildAllOrder = 10;
    sshAuditOrder = 40;
    inherit (inputs.nix-secrets) email;
  };
}
