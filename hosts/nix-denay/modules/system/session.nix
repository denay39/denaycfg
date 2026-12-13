{ lib, pkgs, ... }:

{
  systemd.targets = {
    sleep.enable = false;
    suspend.enable = false;
    hibernate.enable = false;
    hybrid-sleep.enable = false;
  };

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

  services.udev.extraRules = ''
    SUBSYSTEM=="drm", ENV{DEVTYPE}=="drm_minor", KERNEL=="card*", KERNELS=="0000:0f:00.0", SUBSYSTEMS=="pci", SYMLINK+="dri/amdgpu-igpu"
  '';

  systemd.user.units."plasma-kwin_wayland.service" = {
    overrideStrategy = "asDropin";
    text = ''
      [Service]
      Environment=__EGL_VENDOR_LIBRARY_FILENAMES=/run/opengl-driver/share/glvnd/egl_vendor.d/50_mesa.json
      Environment=VK_DRIVER_FILES=/run/opengl-driver/share/vulkan/icd.d/radeon_icd.x86_64.json
    '';
  };

  environment.sessionVariables = {
    KWIN_DRM_DEVICES = "/dev/dri/amdgpu-igpu";
    KWIN_DRM_NO_DIRECT_SCANOUT = "1";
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
