{ lib, pkgs, ... }:

let
  rtx3070Preflight = pkgs.writeShellScript "rtx3070-preflight" ''
    set -euo pipefail
    action="''${2:-}"
    subaction="''${3:-}"
    if [ "$action" != "prepare" ] || [ "$subaction" != "begin" ]; then
      exit 0
    fi
    xml="$(${pkgs.coreutils}/bin/cat)"
    if ! printf '%s\n' "$xml" | ${pkgs.gnugrep}/bin/grep -Pqzo "<hostdev[^>]*type='pci'[^>]*>[\s\S]*?<source>[\s\S]*?bus='0x01' slot='0x00' function='0x0'[\s\S]*?</hostdev>"; then
      exit 0
    fi
    targets=()
    for dev in /dev/nvidia*; do
      if [ -e "$dev" ]; then
        targets+=("$(${pkgs.coreutils}/bin/readlink -f "$dev")")
      fi
    done
    if [ "''${#targets[@]}" -gt 0 ]; then
      raw_pids="$(${pkgs.psmisc}/bin/fuser "''${targets[@]}" 2>/dev/null || true)"
      pid_csv="$(printf '%s\n' "$raw_pids" | ${pkgs.coreutils}/bin/tr -s '[:space:]' '\n' | ${pkgs.gnugrep}/bin/grep -E '^[0-9]+$' | ${pkgs.coreutils}/bin/sort -u | ${pkgs.coreutils}/bin/paste -sd, - || true)"
      if [ -n "$pid_csv" ]; then
        echo "RTX 3070 is currently held by host processes:" >&2
        ${pkgs.procps}/bin/ps -o pid=,comm=,args= -p "$pid_csv" >&2 || true
        exit 1
      fi
    fi
  '';
in
{
  hardware.nvidia.moduleParams.nvidia-drm.fbdev = lib.mkForce 0;

  boot.kernelModules = [ "vfio_pci" "vfio" "vfio_iommu_type1" ];

  virtualisation.libvirtd = {
    enable = true;
    onBoot = "ignore";
    onShutdown = "shutdown";
    qemu = {
      package = pkgs.qemu_kvm;
      runAsRoot = true;
      swtpm.enable = true;
      vhostUserPackages = [ pkgs.virtiofsd ];
      verbatimConfig = ''
        user = "denay"
        group = "kvm"
        cgroup_device_acl = [
          "/dev/null", "/dev/full", "/dev/zero",
          "/dev/random", "/dev/urandom",
          "/dev/ptmx", "/dev/kvm",
          "/dev/shm/looking-glass"
        ]
      '';
    };
    hooks.qemu."10-rtx3070-preflight" = rtx3070Preflight;
  };

  programs.virt-manager.enable = true;

  environment.systemPackages = with pkgs; [
    looking-glass-client
    pciutils
    psmisc
  ];

  systemd.tmpfiles.rules = [
    "f /dev/shm/looking-glass 0660 denay kvm -"
    "d /var/lib/libvirt/images 0755 root root -"
    "h /var/lib/libvirt/images - - - - +C"
    "L+ /var/lib/libvirt/images/virtio-win.iso - - - - ${pkgs.virtio-win.src}"
  ];

  users.users.denay.extraGroups = [ "libvirtd" "kvm" "input" ];
}
