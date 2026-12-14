{ pkgs, ... }:

{
  security.rtkit.enable = true;

  environment.systemPackages = [ pkgs.alsa-scarlett-gui ];

  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;

    wireplumber.extraConfig."51-scarlett-2i2"."monitor.alsa.rules" = [
      {
        matches = [
          { "node.name" = "~alsa_(output|input)\\.usb-Focusrite_Scarlett_2i2_USB.*"; }
        ];
        actions.update-props = {
          "session.suspend-timeout-seconds" = 0;
        };
      }
    ];

    extraConfig.pipewire."90-low-latency"."context.properties" = {
      "default.clock.rate" = 48000;
      "default.clock.allowed-rates" = [ 44100 48000 96000 ];
      "default.clock.quantum" = 256;
      "default.clock.min-quantum" = 64;
      "default.clock.max-quantum" = 2048;
    };
  };

  systemd.services.scarlett-2i2-recover = {
    description = "Recover Focusrite Scarlett 2i2 USB PCM streams if clock probe timed out at boot";
    after = [ "sound.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "20s";
      ExecStart = toString (pkgs.writeShellScript "scarlett-2i2-recover" ''
        set -eu
        dev=""
        for d in /sys/bus/usb/devices/*; do
          if [ -r "$d/idVendor" ] && [ -r "$d/idProduct" ]; then
            if [ "$(cat "$d/idVendor")" = "1235" ] && [ "$(cat "$d/idProduct")" = "8210" ]; then
              dev="$d"
              break
            fi
          fi
        done
        [ -n "$dev" ] || exit 0
        for c in /proc/asound/card*; do
          if [ -r "$c/usbid" ] && [ "$(cat "$c/usbid")" = "1235:8210" ] && [ -r "$c/stream0" ]; then
            exit 0
          fi
        done
        printf '0' > "$dev/authorized"
        ${pkgs.coreutils}/bin/sleep 1
        printf '1' > "$dev/authorized"
      '');
    };
  };
}
