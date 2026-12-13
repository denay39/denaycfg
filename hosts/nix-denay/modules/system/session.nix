{ lib, pkgs, ... }:

{
  services.desktopManager.plasma6.enable = true;

  programs.kde-pim.enable = false;
  services.orca.enable = false;
  services.speechd.enable = false;
  services.geoclue2.enable = false;

  programs.chromium.enablePlasmaBrowserIntegration = lib.mkForce false;
  programs.firefox.nativeMessagingHosts.packages = lib.mkForce [ ];

  environment.plasma6.excludePackages = with pkgs.kdePackages; [
    discover
    elisa
    khelpcenter
    krdp
    plasma-browser-integration
    plasma-keyboard
    plasma-workspace-wallpapers
    qrca
    qtvirtualkeyboard
    union
  ];

  services.displayManager = {
    sddm = {
      enable = true;
      wayland = {
        enable = true;
        compositor = "kwin";
      };
    };
    defaultSession = "plasma";
    autoLogin = {
      enable = true;
      user = "denay";
    };
  };

  console = {
    font = "${pkgs.terminus_font}/share/consolefonts/ter-k16n.psf.gz";
    earlySetup = true;
  };

  environment.sessionVariables = {
    NIXOS_OZONE_WL = "1";
    __GL_SHADER_DISK_CACHE_SIZE = "10737418240";
  };

  fonts = {
    packages = with pkgs; [
      noto-fonts
      noto-fonts-color-emoji
      noto-fonts-cjk-sans
      nerd-fonts.jetbrains-mono
      nerd-fonts.caskaydia-cove
    ];
    fontconfig.defaultFonts.monospace = lib.mkForce [
      "JetBrainsMono Nerd Font"
      "Hack"
      "Noto Sans Mono"
    ];
  };
}
