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
}
