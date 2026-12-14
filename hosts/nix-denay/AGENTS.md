# Desktop host `nix-denay`

Machine-specific `x86_64-linux` desktop (Ryzen 7 9800X3D, RTX 3070 8 GB PRIME offload with motherboard `amdgpu` display output, user `denay`). References: [docs/nix-denay.md](../../docs/nix-denay.md), [docs/nix-denay-security.md](../../docs/nix-denay-security.md).

## Ownership

- `default.nix` + `home.nix` — explicit system/Home Manager imports.
- `{hardware,boot,hardware-policy,storage}.nix` — machine-specific disks, Btrfs layout, kernel/sysctl, CPU/GPU policy.
- `modules/system/` — Nix settings, security, KDE Plasma 6/SDDM session, audio, gaming, Flatpak, networking, applications, Windows VM / VFIO (`vm.nix`), Easy Anti-Cheat / Secure Boot, locale.
- Subtree rules: [modules/home/AGENTS.md](modules/home/AGENTS.md) · [pkgs/AGENTS.md](pkgs/AGENTS.md) · [common/AGENTS.md](../../common/AGENTS.md).

## Boot, storage, and auth ([docs/nix-denay-security.md](../../docs/nix-denay-security.md))

- Persistent Btrfs root (`@`, `@home`, `@nix`, `@log` with `compress=zstd:1,noatime,space_cache=v2,discard=async`, `/var/log` `neededForBoot = true`, tmpfs `/tmp` at 50%), monthly `services.btrfs.autoScrub`, and `services.fstrim`.
- `sudo` and `sudo-i` (`pam://nix-denay`, `/etc/u2f-mappings`) use `sufficient` `pam_u2f` with integer `=0` args (Nix omits boolean `false`) plus `sudo-rs` password fallback (`wheelNeedsPassword = true`). Never use global U2F, `NOPASSWD`, `nouserok`, or `alwaysok`.
- Boots CachyOS-signed `linux-cachyos-eac` + signed `nvidia-open` (`hardware.nvidia.open = true`; do not override `hardware.nvidia.package`) + CachyOS-signed `systemd-boot` (`editor = false`, `configurationLimit = 10`) via `cachyos-eac` and `epic-eac` modules (`anticheat.nix`). Keep `nix-cachyos-kernel` without `nixpkgs.follows`. Never `sbctl`-sign the kernel or `systemd-boot`, generate self-signed UKIs, patch the kernel, or load unsigned out-of-tree modules. Keep `amd_iommu=force_isolation` alongside `iommu.passthrough=0`.
- `secureboot-setup` (`nix run path:/etc/nixos#secureboot-setup`) manages `/var/lib/sbctl` keys, `dbx`, and `sbctl` enrollment; never auto-delete PK, rotate keys, toggle enforcement, or reboot. Stage kernel/NVIDIA updates with `nh os boot` and reboot.

## Hardware, desktop, and services ([docs/reference/services-performance.md](../../docs/reference/services-performance.md))

- Monitors are connected to the motherboard: keep `amdgpu` in `boot.initrd.kernelModules`, `services.xserver.videoDrivers = [ "amdgpu" "nvidia" ]`, `services.switcherooControl`, and `nvidia-offload` wrapper; never set global `LIBVA_DRIVER_NAME=nvidia`.
- Dynamic RTX 3070 VFIO without logout ([docs/reference/windows-vm.md](../../docs/reference/windows-vm.md)): keep `KWIN_DRM_DEVICES=/dev/dri/amdgpu-igpu` (colon-free udev symlink to `0000:0f:00.0`), `KWIN_DRM_NO_DIRECT_SCANOUT=1`, raw `systemd.user.units."plasma-kwin_wayland.service"` `asDropin` (never `systemd.user.services`, which overwrites `PATH`), `nvidia-drm.fbdev = 0`, Discord pinned to `amdgpu` with `withTTS = false`, and `/dev/shm/looking-glass` IVSHMEM (never out-of-tree `kvmfr`).
- Keep PC/SC polkit grants narrowly scoped to `denay` and enumerated action IDs.
- Preserve Nix store durability (`fsync-store-paths = true`, `auto-optimise-store = false`).
- Keep `amd_pstate=active` + `powersave` governor + `performance` EPP (`services.power-profiles-daemon.enable = false`), `ananicy-cpp` with CachyOS rules, default `libc` allocator, and no `sched_ext`.
- `osu!stable` (`nix-gaming`, RTX 3070 PRIME) + OpenTabletDriver (`Artist Mode` on KDE Wayland) + tear-free 240 Hz KWin settings: [docs/reference/osu-tablet.md](../../docs/reference/osu-tablet.md).
- Keep slow oneshots (`flatpak-bootstrap`) on bounded timers outside `default.target`, never hiding failures with `|| true`.
