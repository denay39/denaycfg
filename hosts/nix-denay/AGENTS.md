# Desktop host `nix-denay`

Machine-specific `x86_64-linux` desktop (Ryzen 7 9800X3D, RTX 3070 8 GB PRIME offload with motherboard `amdgpu` display output, user `denay`). References: [docs/nix-denay.md](../../docs/nix-denay.md), [docs/nix-denay-security.md](../../docs/nix-denay-security.md).

## Ownership

- `default.nix` + `home.nix` — explicit system/Home Manager imports.
- `{hardware,boot,hardware-policy,storage}.nix` — machine-specific disks, Btrfs layout, kernel/sysctl, CPU/GPU policy.
- `modules/system/` — Nix settings, security, KDE Plasma 6/SDDM session, audio, gaming, Flatpak, networking, applications, locale.
- Subtree rules: [modules/home/AGENTS.md](modules/home/AGENTS.md) · [pkgs/AGENTS.md](pkgs/AGENTS.md) · [common/AGENTS.md](../../common/AGENTS.md).

## Boot, storage, and auth ([docs/nix-denay-security.md](../../docs/nix-denay-security.md))

- Persistent Btrfs root (`@`, `@home`, `@nix`, `@log` with `compress=zstd:1,noatime,space_cache=v2,discard=async`, `/var/log` `neededForBoot = true`, tmpfs `/tmp` at 50%), monthly `services.btrfs.autoScrub`, and `services.fstrim`.
- `sudo` and `sudo-i` (`pam://nix-denay`, `/etc/u2f-mappings`) use `sufficient` `pam_u2f` with integer `=0` args (Nix omits boolean `false`) plus `sudo-rs` password fallback (`wheelNeedsPassword = true`). Never use global U2F, `NOPASSWD`, `nouserok`, or `alwaysok`.
- Boots CachyOS LTO kernel (`pkgs.cachyosKernels.linuxPackages-cachyos-latest-lto`) with `systemd-boot` (`editor = false`, `configurationLimit = 10`) and open NVIDIA kernel module (`hardware.nvidia.open = true`). Keep `nix-cachyos-kernel` without `nixpkgs.follows`.

## Hardware, desktop, and services ([docs/reference/services-performance.md](../../docs/reference/services-performance.md))

- Monitors are connected to the motherboard: keep `amdgpu` in `boot.initrd.kernelModules`, `services.xserver.videoDrivers = [ "amdgpu" "nvidia" ]`, `services.switcherooControl`, and `nvidia-offload` wrapper; never set global `LIBVA_DRIVER_NAME=nvidia`.
- Keep PC/SC polkit grants narrowly scoped to `denay` and enumerated action IDs.
- Preserve Nix store durability (`fsync-store-paths = true`, `auto-optimise-store = false`).
- Keep `amd_pstate=active` + `powersave` governor + `performance` EPP, `ananicy-cpp` with CachyOS rules, default `libc` allocator, and no `sched_ext`.
- Keep slow oneshots (`flatpak-bootstrap`) on bounded timers outside `default.target`, never hiding failures with `|| true`.
