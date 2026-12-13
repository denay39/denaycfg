{ config, pkgs, lib, ... }:

let
  audacitySeed = pkgs.writeText "Audacity4.ini" (lib.generators.toINI { } {
    application = {
      hasCompletedFirstLaunchSetup = true;
      welcomeDialogShowOnStartup = false;
      welcomeDialogLastShownVersion = "9999";
      checkForUpdate = false;
    };
    project = {
      shouldAskSaveLocationType = false;
      lastUsedSaveLocationType = 1;
    };
    importexport.askExportLocationType = false;
    trackedit.deleteBehavior = 1;
    ui."application\\startup\\showSplashScreen" = false;
  });
in
{
  home.activation.osuSettings = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    osudir="${config.home.homeDirectory}/.local/share/osu"
    run mkdir -p "$osudir"
    for f in game.ini input.json; do
      if [ ! -e "$osudir/$f" ]; then
        run cp ${../../dotfiles/gaming/osu}/"$f" "$osudir/$f"
        run chmod u+w "$osudir/$f"
      fi
    done
  '';

  home.activation.audacitySettings = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    audacityini="${config.xdg.configHome}/Audacity/Audacity4.ini"
    if [ ! -e "$audacityini" ]; then
      run install -Dm644 ${audacitySeed} "$audacityini"
    fi
  '';

  services.mpris-proxy.enable = true;

  xdg.mimeApps = {
    enable = true;
    defaultApplications = {
      "text/html" = "brave-origin.desktop";
      "x-scheme-handler/http" = "brave-origin.desktop";
      "x-scheme-handler/https" = "brave-origin.desktop";
      "x-scheme-handler/about" = "brave-origin.desktop";
      "x-scheme-handler/unknown" = "brave-origin.desktop";
      "video/mp4" = "mpv.desktop";
      "video/x-matroska" = "mpv.desktop";
      "audio/mpeg" = "mpv.desktop";
    }
    // lib.genAttrs [
      "application/x-osu-beatmap"
      "application/x-osu-storyboard"
      "application/x-osu-skin-archive"
      "application/x-osu-beatmap-archive"
      "application/x-osu-replay"
      "x-scheme-handler/osu"
    ] (_: "osu!.desktop");
  };

  systemd.user.services.tg-ws-proxy = {
    Unit = {
      Description = "Local MTProto proxy for Telegram";
      After = [ "network-online.target" ];
      Wants = [ "network-online.target" ];
    };
    Service = {
      StateDirectory = "tg-ws-proxy";
      StateDirectoryMode = "0700";
      ExecStart = toString (pkgs.writeShellScript "tg-ws-proxy-start" ''
        set -eu
        dir="$STATE_DIRECTORY"
        if [ ! -s "$dir/secret" ]; then
          ${pkgs.openssl}/bin/openssl rand -hex 16 > "$dir/secret"
          chmod 600 "$dir/secret"
        fi
        exec ${pkgs.tg-ws-proxy}/bin/tg-ws-proxy \
          --host 127.0.0.1 --port 1443 --secret "$(cat "$dir/secret")"
      '');
      Restart = "on-failure";
      RestartSec = "5s";
      Slice = "session.slice";
    };
    Install.WantedBy = [ "default.target" ];
  };

  systemd.user.services."notify-failure@" = {
    Unit.Description = "Desktop notification for failed user unit %i";
    Service = {
      Type = "oneshot";
      ExecStart = toString (pkgs.writeShellScript "notify-failure" ''
        set -eu
        unit="''${1:-unknown}"
        ${pkgs.libnotify}/bin/notify-send -u critical -a System -i dialog-error-symbolic \
          "Service failed: $unit" "Inspect with: journalctl --user -u $unit -n 30" || true
      '') + " %i";
      Slice = "session.slice";
    };
  };

  systemd.user.services.trash-empty = {
    Unit.Description = "Prune trash older than 30 days";
    Service = {
      Type = "oneshot";
      ExecStart = "${pkgs.trash-cli}/bin/trash-empty 30";
      Slice = "session.slice";
    };
  };
  systemd.user.timers.trash-empty = {
    Unit.Description = "Weekly trash cleanup";
    Timer = {
      OnCalendar = "weekly";
      Persistent = true;
    };
    Install.WantedBy = [ "timers.target" ];
  };

  systemd.user.services.session-health-check = {
    Unit = {
      Description = "Check critical system unit health at login";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = toString (pkgs.writeShellScript "session-health-check" ''
        set -eu
        failed=$(${pkgs.systemd}/bin/systemctl list-units --failed --no-legend --plain 2>/dev/null || true)
        if printf '%s\n' "$failed" | ${pkgs.gnugrep}/bin/grep -qE '^btrfs-scrub@'; then
          ${pkgs.libnotify}/bin/notify-send -u critical -a Storage -i drive-harddisk-symbolic \
            "Btrfs scrub failure" "Inspect failed units: systemctl --failed" || true
        fi
        if ${pkgs.systemd}/bin/systemctl is-failed --quiet sbctl-cert-expiry-check.service; then
          ${pkgs.libnotify}/bin/notify-send -u critical -a Security -i dialog-warning-symbolic \
            "Secure Boot certificate expiring soon" "Inspect with: nix run path:/etc/nixos#secureboot-setup -- --status" || true
        fi
      '');
      Slice = "session.slice";
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };

  systemd.user.services.fwupd-check = {
    Unit.Description = "Notify when passive firmware updates are available";
    Service = {
      Type = "oneshot";
      ExecStart = toString (pkgs.writeShellScript "fwupd-check" ''
        set -u
        out=$(${pkgs.fwupd}/bin/fwupdmgr get-updates --no-unify 2>/dev/null)
        rc=$?
        if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
          ${pkgs.libnotify}/bin/notify-send -u low -a Firmware -i software-update-available-symbolic \
            "Firmware updates available" "Review manually with: fwupdmgr get-updates" || true
        fi
      '');
      Slice = "session.slice";
    };
  };
  systemd.user.timers.fwupd-check = {
    Unit.Description = "Weekly passive firmware update check";
    Timer = {
      OnCalendar = "weekly";
      RandomizedDelaySec = "30min";
      Persistent = true;
    };
    Install.WantedBy = [ "timers.target" ];
  };

  systemd.user.tmpfiles.rules = [
    "d ${config.home.homeDirectory}/Pictures/Screenshots 0755 - - -"
  ];
}
