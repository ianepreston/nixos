{ inputs, ... }:
{
  config.hostSpecs.terra = {
    hostName = "terra";
    # Registered by the router from terra's DHCP reservation.
    lanAddress = "terra.ipreston.net";
    inherit (inputs.nix-secrets) email;
  };
}
