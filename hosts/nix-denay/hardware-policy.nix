{ pkgs, lib, ... }:

{
  powerManagement.cpuFreqGovernor = "powersave";
  services.power-profiles-daemon.enable = false;

  services.udev.extraRules = ''
    ACTION!="remove", SUBSYSTEM=="cpu", \
      ATTR{cpufreq/energy_performance_preference}="performance"
    ACTION=="add", SUBSYSTEM=="usb", TEST=="power/control", \
      ATTR{power/control}="on"
    ACTION=="add", SUBSYSTEM=="scsi_host", KERNEL=="host*", \
      ATTR{link_power_management_policy}="max_performance"
  '';

  hardware.graphics = {
    enable = true;
    enable32Bit = true;
  };

  services.xserver.videoDrivers = [ "amdgpu" "nvidia" ];

  hardware.nvidia = {
    modesetting.enable = true;
    open = true;
    nvidiaSettings = true;
    powerManagement.enable = true;
  };

  services.switcherooControl.enable = true;

  environment.systemPackages = [
    (pkgs.writeShellScriptBin "nvidia-offload" ''
      export __NV_PRIME_RENDER_OFFLOAD=1
      export __NV_PRIME_RENDER_OFFLOAD_PROVIDER=NVIDIA-G0
      export __GLX_VENDOR_LIBRARY_NAME=nvidia
      export __VK_LAYER_NV_optimus=NVIDIA_only
      exec "$@"
    '')
  ];

  services.fwupd.enable = true;

  hardware.opentabletdriver = {
    enable = true;
    daemon.enable = false;
  };

  services.udev.packages = [
    pkgs.wooting-udev-rules

    (pkgs.writeTextDir "lib/udev/rules.d/70-lc87.rules" ''
      KERNEL=="hidraw*", ATTRS{idVendor}=="056a", TAG+="uaccess"
      SUBSYSTEM=="usb", ATTR{idVendor}=="0ac3", TAG+="uaccess"
    '')

    (pkgs.writeTextDir "lib/udev/rules.d/70-mice.rules" ''
      KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="046d", TAG+="uaccess"
      KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="1532", TAG+="uaccess"
    '')

    (pkgs.writeTextDir "lib/udev/rules.d/40-streamdeck.rules"
      (lib.concatMapStrings (pid: ''
        SUBSYSTEM=="usb", ATTRS{idVendor}=="0fd9", ATTRS{idProduct}=="${pid}", MODE="0660", TAG+="uaccess"
        KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="0fd9", ATTRS{idProduct}=="${pid}", MODE="0660", TAG+="uaccess"
      '') [ "0060" "0063" "006c" "006d" "0080" "0084" "0086" "008f" "0090" "00b3" "009a" "00a5" "00b8" "00b9" "00ba" "00c6" ]))
  ];

  hardware.bluetooth.enable = true;
}
