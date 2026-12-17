{ inputs, ... }:
{
  config.hostSpecs.amos1 = {
    hostName = "amos1";
    isMinimal = false;
    serverEnvironment = "prod";
    serverDomain = "amos.ipreston.net";
    serverLanIp = "192.168.10.11";
    # Publishes the read-only `amos1-observe` coding-sandbox target (#782).
    sandboxObserveHostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIJqNe/BopHpxw5OpeODXy0j8kvZ62yWTyY2wWrP4ZdF";
    iotTrunkInterface = "enp8s0";
    buildAllOrder = 40;
    sshAuditOrder = 20;
    inherit (inputs.nix-secrets) email;
  };
}
