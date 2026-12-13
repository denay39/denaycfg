{ ... }:

{
  imports = [
    ../../../../common/modules/nixos-networking.nix
  ];

  networking.modemmanager.enable = false;

  services.mullvad-vpn = {
    enable = true;
    gui.enable = true;
  };
}
