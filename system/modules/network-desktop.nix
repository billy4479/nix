{ lib, ... }:
{
  networking.networkmanager.enable = true;
  services.resolved.enable = lib.mkForce false;
}
