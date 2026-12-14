# Services and Performance Reference (`nix-denay`)

Sources: `hosts/nix-denay/{boot,hardware-policy,storage}.nix`, `hosts/nix-denay/modules/system/{nix,security,session,gaming,flatpak}.nix`, `common/modules/nixos-yubikey.nix`.

## PC/SC polkit (`common/modules/nixos-yubikey.nix`)

- `common/modules/nixos-yubikey.nix` grants `denay` only `org.debian.pcsc-lite.access_pcsc` and `org.debian.pcsc-lite.access_card` (PC/SC uses polkit-enabled `pcsclite`; rejected clients look like a missing daemon — check `journalctl -u pcscd`).

## Storage durability and watchdogs (`nix.nix`, `storage.nix`, `boot.nix`)

- Root storage is persistent Btrfs (`@` at `/`, `@home` at `/home`, `@nix` at `/nix`, `@log` at `/var/log` with `neededForBoot = true`) mounted with `compress=zstd:1,noatime,space_cache=v2,discard=async`. `storage.nix` enables monthly `services.btrfs.autoScrub` (monitored at login by `session-health-check`), `services.fstrim`, and tmpfs `/tmp` (`size=50%`).
- Preserve paired Nix store settings in `nix.nix`: `fsync-store-paths = true` and `auto-optimise-store = false` (avoid hardlink pooling in `/nix/store/.links`).
- `boot.nix` enables `zramSwap`, `systemd.oomd` (root/system/user slices), 30 s journald sync with `500M` cap, 30 s runtime watchdog, 3 min reboot watchdog, `split_lock_detect=off` (prevents Steam split-lock stalls), byte-capped dirty writeback (`64 MiB`/`256 MiB`), zram watermark tuning (`vm.swappiness = 180`, `vm.page-cluster = 0`), BBR + CAKE + TCP MTU probing/TFO, `fs.suid_dumpable = 0`, `dev.tty.ldisc_autoload = 0`, `vsyscall=none`, `slab_nomerge`, and `page_alloc.shuffle=1`.

## 9800X3D scheduling, PRIME offload, and allocator

- Under `amd_pstate=active`, `powersave` is the dynamic scaling governor (`performance` pins min frequency and disables EPP); `services.power-profiles-daemon.enable = false` prevents KDE from overriding EPP to `balance_performance`, udev sets `energy_performance_preference=performance`, USB `power/control=on`, and SATA `link_power_management_policy=max_performance`, and GameMode keeps `powersave`. `boot.nix` disables USB autosuspend (`usbcore.autosuspend=-1`), PCIe ASPM (`pcie_aspm.policy=performance`), NVMe APST (`nvme_core.default_ps_max_latency_us=0`), and HDA power saving (`snd_hda_intel.power_save=0`, `snd_hda_intel.power_save_controller=N`).
- `gaming.nix` uses `ananicy-cpp` + CachyOS rules (priority ≠ CPU affinity). No `sched_ext` daemon.
- Default `libc` allocator stays active (hardened-malloc preload breaks Chromium/CEF apps such as Spotify).
- Monitors plug into the motherboard: `boot.initrd.kernelModules` loads `amdgpu` early, `boot.nix` sets `amdgpu.sg_display=0` and `amdgpu.dcdebugmask=0x410` (prevents AM5 RDNA2 iGPU white-strobe/DPMS wake display corruption), `hardware-policy.nix` sets `services.xserver.videoDrivers = [ "amdgpu" "nvidia" ]`, `services.switcherooControl`, and `nvidia-offload` for RTX 3070 offload with a 10 GiB shader cache (`__GL_SHADER_DISK_CACHE_SIZE` in `session.nix`). Do not set global `LIBVA_DRIVER_NAME=nvidia`.
- Kernel uses CachyOS-signed `pkgs.cachyosKernels.linuxPackages-cachyos-eac` (via `hosts/nix-denay/modules/system/anticheat.nix`, `nix-cachyos-kernel` `release` branch, cached at `https://cache.lantian.pub/lantian`) with `amd_iommu=force_isolation` alongside `iommu.passthrough=0`.

## systemd unit rules

- Keep slow oneshots (`flatpak-bootstrap`, `dl.flathub.org`, 10 min timeout) on timers outside `default.target` so `nh os switch` does not block at user-unit reload; never hide failures with `|| true`.
- Prefer `systemd.packages` + explicit `wantedBy` (NixOS ignores packaged `[Install]`).
