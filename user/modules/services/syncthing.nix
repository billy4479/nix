{ ... }:
{
  services.syncthing = {
    enable = true;
    overrideDevices = false;
    overrideFolders = false;
    settings = {
      options = {
        listenAddresses = [ "quic://0.0.0.0:22000" ];
        globalAnnounceEnabled = false;
        localAnnounceEnabled = false;
        relaysEnabled = false;
        natEnabled = false;
        stunKeepaliveMinS = 0;
        stunKeepaliveStartS = 0;
        stunServers = [ ];
      };
      devices.serverone = {
        id = "PFCY6M5-I6SK36P-HTQSJOM-FTMDUEH-367AWPP-DEJKVDS-AUQE47Q-SQAQ7QA";
        addresses = [ "quic://10.0.1.2:22000" ];
      };
    };
  };
}
