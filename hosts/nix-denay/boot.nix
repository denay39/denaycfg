{ pkgs, ... }:

{
  boot.loader.timeout = 1;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.systemd-boot = {
    configurationLimit = 10;
    editor = false;
  };
  environment.systemPackages = [ pkgs.sbctl ];

  boot.consoleLogLevel = 3;
  boot.initrd.kernelModules = [ "amdgpu" ];
  boot.kernelModules = [ "tcp_bbr" "sch_cake" "nvidia" "nvidia_modeset" "nvidia_drm" ];

  boot.kernelParams = [
    "quiet"
    "fbcon=nodefer"
    "rd.udev.log_level=3"
    "rd.systemd.show_status=auto"
    "amd_iommu=force_isolation"
    "amd_pstate=active"
    "amdgpu.sg_display=0"
    "amdgpu.dcdebugmask=0x410"
    "usbcore.autosuspend=-1"
    "pcie_aspm.policy=performance"
    "nvme_core.default_ps_max_latency_us=0"
    "snd_hda_intel.power_save=0"
    "snd_hda_intel.power_save_controller=N"
    "split_lock_detect=off"
    "vsyscall=none"
    "slab_nomerge"
    "page_alloc.shuffle=1"
  ];

  systemd.settings.Manager = {
    RuntimeWatchdogSec = "30s";
    RebootWatchdogSec = "3min";
  };

  services.journald.settings.Journal = {
    SyncIntervalSec = "30s";
    SystemMaxUse = "500M";
  };

  boot.kernel.sysctl = {
    "vm.max_map_count" = 2147483642;
    "vm.swappiness" = 180;
    "vm.page-cluster" = 0;
    "vm.dirty_background_bytes" = 67108864;
    "vm.dirty_bytes" = 268435456;
    "vm.watermark_boost_factor" = 0;
    "vm.watermark_scale_factor" = 125;

    "net.core.default_qdisc" = "cake";
    "net.ipv4.tcp_congestion_control" = "bbr";
    "net.ipv4.tcp_mtu_probing" = 1;
    "net.ipv4.tcp_slow_start_after_idle" = 0;
    "net.ipv4.tcp_fastopen" = 3;

    "kernel.dmesg_restrict" = 1;
    "kernel.kptr_restrict" = 2;

    "kernel.unprivileged_bpf_disabled" = 2;
    "net.core.bpf_jit_harden" = 1;

    "kernel.yama.ptrace_scope" = 1;

    "fs.protected_fifos" = 2;
    "fs.protected_regular" = 2;
    "fs.suid_dumpable" = 0;
    "dev.tty.ldisc_autoload" = 0;

    "net.ipv4.conf.all.accept_redirects" = 0;
    "net.ipv4.conf.default.accept_redirects" = 0;
    "net.ipv4.conf.all.secure_redirects" = 0;
    "net.ipv4.conf.default.secure_redirects" = 0;
    "net.ipv4.conf.all.send_redirects" = 0;
    "net.ipv4.conf.default.send_redirects" = 0;
    "net.ipv6.conf.all.accept_redirects" = 0;
    "net.ipv6.conf.default.accept_redirects" = 0;
  };

  zramSwap.enable = true;

  systemd.oomd = {
    enable = true;
    enableRootSlice = true;
    enableSystemSlice = true;
    enableUserSlices = true;
  };
}
