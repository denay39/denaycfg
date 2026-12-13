{ pkgs, ... }:

let
  relayGrant = "--filesystem=xdg-run/app/com.discordapp.Discord:create";
  openDeckIpcGrant = "--nofilesystem=xdg-run/discord-ipc-0 ${relayGrant}";
in
{
  services.flatpak.enable = true;

  systemd.user.services.flatpak-bootstrap = {
    description = "Install the Flatpak apps this config expects";
    unitConfig = {
      OnSuccess = [ "opendeck-autostart.service" ];
      OnFailure = [ "notify-failure@%n.service" ];
    };
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "10min";
    };
    script = ''
      set -eu
      flatpak=${pkgs.flatpak}/bin/flatpak
      $flatpak remote-add --user --if-not-exists flathub \
        https://dl.flathub.org/repo/flathub.flatpakrepo
      for app in org.vinegarhq.Sober me.amankhanna.opendeck; do
        if ! $flatpak info --user "$app" >/dev/null 2>&1; then
          $flatpak install --user -y --noninteractive flathub "$app"
        fi
      done
      $flatpak override --user --filesystem=xdg-run/discord-ipc-0 ${relayGrant} org.vinegarhq.Sober
    '';
  };

  systemd.user.timers.flatpak-bootstrap = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnStartupSec = "2min";
      AccuracySec = "1min";
    };
  };

  systemd.user.services.opendeck-autostart = {
    description = "Start installed OpenDeck once per graphical session";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    requisite = [ "graphical-session.target" ];
    after = [ "graphical-session.target" ];
    unitConfig.ConditionPathExists = "%h/.local/share/flatpak/app/me.amankhanna.opendeck/current/active";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.systemd}/bin/systemctl --user --no-block start opendeck.service";
    };
  };

  systemd.user.sockets.opendeck-discord-ipc = {
    description = "Discord IPC relay for Flatpak apps";
    wantedBy = [ "sockets.target" ];
    socketConfig = {
      ListenStream = "%t/app/com.discordapp.Discord/discord-ipc-0";
      SocketMode = "0600";
    };
  };
  systemd.user.services.opendeck-discord-ipc = {
    description = "Discord IPC relay for Flatpak apps";
    partOf = [ "opendeck-discord-ipc.socket" ];
    serviceConfig.ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd %t/discord-ipc-0";
  };

  systemd.user.services.opendeck = {
    description = "OpenDeck controls";
    partOf = [ "graphical-session.target" ];
    requisite = [ "graphical-session.target" ];
    wants = [ "opendeck-discord-ipc.socket" ];
    after = [ "graphical-session.target" "opendeck-discord-ipc.socket" ];
    serviceConfig = {
      Type = "exec";
      ExecStartPre = "${pkgs.flatpak}/bin/flatpak override --user ${openDeckIpcGrant} me.amankhanna.opendeck";
      ExecStart = "${pkgs.flatpak}/bin/flatpak run --user me.amankhanna.opendeck --hide";
      Slice = "session.slice";
    };
  };

  systemd.user.services.flatpak-update = {
    description = "Update Flatpak apps";
    after = [ "flatpak-bootstrap.service" ];
    unitConfig.OnFailure = [ "notify-failure@%n.service" ];
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "10min";
    };
    script = ''
      set -eu
      flatpak=${pkgs.flatpak}/bin/flatpak
      $flatpak update --user -y --noninteractive
      $flatpak uninstall --user --unused -y --noninteractive
    '';
  };
  systemd.user.timers.flatpak-update = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "15min";
      Persistent = true;
    };
  };
}
