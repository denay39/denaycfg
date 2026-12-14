{ ... }:

{
  imports = [
    ../../../../common/modules/nixos-networking.nix
  ];

  networking.modemmanager.enable = false;
  networking.networkmanager.wifi.powersave = false;

  services.mullvad-vpn = {
    enable = true;
    gui.enable = true;
  };
}
