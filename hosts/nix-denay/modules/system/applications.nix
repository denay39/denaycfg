{ inputs, lib, pkgs, ... }:

{
  programs.git.enable = true;

  environment.systemPackages = with pkgs; [
    (brave-origin.override { plasmaSupport = true; })
    antigravity-hub
    spotify

    inputs.self.packages.${stdenv.hostPlatform.system}.filen

    yubioath-flutter
    lm_sensors

    mpv
    audacity
    qbittorrent
    obsidian
    bitwarden-desktop
    ente-desktop
    veracrypt
    cryptomator
    google-drive-ocamlfuse
    kdePackages.kio-gdrive
    kdePackages.kaccounts-integration
    kdePackages.kaccounts-providers
    onlyoffice-desktopeditors
    strata
    openbot

    discord
    telegram-desktop

    android-tools
    wl-clipboard
    nvtop
    yt-dlp
    playerctl
    tg-ws-proxy
    trash-cli
  ];

  programs.localsend = {
    enable = true;
    openFirewall = true;
    package = pkgs.localsend.overrideAttrs {
      runtimeDependencies = [ ];
      extraWrapProgramArgs = [
        "--prefix"
        "LD_LIBRARY_PATH"
        ":"
        "${lib.makeLibraryPath [ pkgs.zlib ]}:${builtins.placeholder "out"}/app/localsend/lib"
      ];
    };
  };

  programs.obs-studio = {
    enable = true;
    package = pkgs.obs-studio.override { cudaSupport = true; };
    plugins = with pkgs.obs-studio-plugins; [
      obs-pipewire-audio-capture
    ];
  };

  virtualisation.docker = {
    enable = true;
    enableOnBoot = false;
    autoPrune.enable = true;
  };

  virtualisation.waydroid.enable = true;
}
