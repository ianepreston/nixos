{ inputs, ... }:
{
  config.hostSpecs.terra = {
    hostName = "terra";
    # Registered by the router from terra's DHCP reservation.
    lanAddress = "terra.ipreston.net";
    buildAllOrder = 20;
    sshAuditOrder = 30;
    inherit (inputs.nix-secrets) email;
  };
}
