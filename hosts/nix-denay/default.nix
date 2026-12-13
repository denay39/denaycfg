{ pkgs, ... }:

{
  imports = [
    ../../common/modules/nh.nix
    ./hardware.nix
    ./storage.nix
    ./modules/system/nix.nix
    ./boot.nix
    ./hardware-policy.nix
    ./modules/system/security.nix
    ./modules/system/session.nix
    ./modules/system/audio.nix
    ./modules/system/gaming.nix
    ./modules/system/flatpak.nix
    ./modules/system/networking.nix
    ./modules/system/applications.nix
    ./modules/system/store-packages.nix
    ./modules/system/vm.nix
    ./modules/system/anticheat.nix
    ./modules/system/locale.nix
  ];

  networking.hostName = "nix-denay";

  nixpkgs.config.allowUnfree = true;

  programs.fish.enable = true;

  users.users.denay = {
    isNormalUser = true;
    shell = pkgs.fish;

    extraGroups = [ "wheel" "networkmanager" "gamemode" "docker" "video" ];
  };

  system.stateVersion = "26.05";
}
