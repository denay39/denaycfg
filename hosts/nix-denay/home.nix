{ pkgs, ... }:

{
  imports = [
    ./modules/home/applications.nix
    ./modules/home/monitors.nix
    ../../common/modules/shell.nix
    ../../common/modules/ssh.nix
  ];

  home.stateVersion = "26.05";

  home.packages = with pkgs; [
    libnotify
  ];
}
