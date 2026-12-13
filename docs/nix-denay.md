# nix-denay — Desktop Linux

Host `nix-denay`: Ryzen 7 9800X3D, RTX 3070 8 GB (PRIME offload; displays on motherboard `amdgpu`), persistent Btrfs storage, KDE Plasma 6, user `denay`, checkout `/etc/nixos`.
Related: [nix-denay-security.md](nix-denay-security.md) · [install.md](install.md) · [shared.md](shared.md).

## Rebuilds and caches (`hosts/nix-denay/modules/system/nix.nix`)

- Substituters: `https://mirror.yandex.ru/nixos?priority=39` (`cache.nixos.org-1` key), official cache (40), and `https://cache.lantian.pub/lantian` (for `nix-cachyos-kernel`'s `linuxPackages-cachyos-eac`). Keep `nix-cachyos-kernel` without `nixpkgs.follows`.
- `max-jobs = 4`, `cores = 16`, `download-buffer-size = 256 MiB`, `stalled-download-timeout = 20`, batch CPU / idle I/O daemon scheduling, `fsync-store-paths = true`, `auto-optimise-store = false`, weekly GC (`--delete-older-than 30d`).
- Everyday switch: `nh os switch` (`ns`). Stage kernel/NVIDIA updates for next boot: `nh os boot` (`nb`).
- Prebuild without local compilation: `nh os build path:/etc/nixos --hostname nix-denay --no-update-lock-file --max-jobs 0 --out-link ~/.local/state/nixcfg-next`.
- `nh` reads tracked/intent-to-add files in Git; new source files need `git add -N` (or `path:/etc/nixos`).

## Hardware, GPU, display, and audio

- **CPU/kernel** (`hosts/nix-denay/{boot,hardware-policy}.nix`, `hosts/nix-denay/modules/system/anticheat.nix`, [reference/services-performance.md](reference/services-performance.md)): CachyOS-signed EAC kernel (`linuxPackages-cachyos-eac`) + `amd_iommu=force_isolation`, `amd_pstate=active` with `powersave` governor + `performance` EPP, `ananicy-cpp` with CachyOS rules, `ntsync` loaded in `gaming.nix`.
- **GPU / PRIME offload** (`hosts/nix-denay/{boot,hardware-policy}.nix`, `session.nix`, `vm.nix`): displays plug into the motherboard (`amdgpu` early KMS in `boot.initrd.kernelModules`, `services.xserver.videoDrivers = [ "amdgpu" "nvidia" ]`, `KWIN_DRM_DEVICES=/dev/dri/amdgpu-igpu` via colon-free udev symlink to `0000:0f:00.0`, `plasma-kwin_wayland.service` drop-in pinned to Mesa EGL/Vulkan so KWin never holds `/dev/nvidia0`, `KWIN_DRM_NO_DIRECT_SCANOUT=1` to avoid fullscreen iGPU scanout corruption). RTX 3070 uses the CachyOS-signed open NVIDIA kernel module (`hardware.nvidia.open = true`, `modesetting.enable = true`, `nvidia-drm.fbdev = 0` for dynamic VFIO unbind, `powerManagement.enable = true`, package selected by `cachyos-eac`) via `services.switcherooControl` and the `nvidia-offload` wrapper (`__NV_PRIME_RENDER_OFFLOAD=1`, `__GLX_VENDOR_LIBRARY_NAME=nvidia`, `__VK_LAYER_NV_optimus=NVIDIA_only`). Global `LIBVA_DRIVER_NAME=nvidia` stays unset so `amdgpu` display decode is undisturbed.
- **Desktop & monitors** (`hosts/nix-denay/modules/system/session.nix`, `hosts/nix-denay/modules/home/monitors.nix`): minimal KDE Plasma 6 (`excludePackages` omits Discover, Elisa, KHelpCenter, KRdp, virtual keyboards, browser integration, extra wallpapers; `kde-pim`/`orca`/`speechd`/`geoclue2` disabled; `sleep`/`suspend`/`hibernate`/`hybrid-sleep` systemd targets disabled) with SDDM Wayland (`kwin`) autologin for `denay`, `ter-k16n` console font, and no forced 1.25 scaling. One-time first-login `kde-display-init` (`kscreen-doctor`, gated by `~/.local/state/nixcfg/display-initialized`) configures the connected DP display at `1920x1080@240` (scale `1`, primary, `0,0`) and HDMI LG TV at `1920x1080@60`/preferred (scale `1`, `1920,0`).
- **Audio** (`hosts/nix-denay/modules/system/audio.nix`): Focusrite Scarlett 2i2 3rd Gen with `alsa-scarlett-gui` and WirePlumber non-suspend rule (`session.suspend-timeout-seconds = 0` on `alsa_(output|input).usb-Focusrite_Scarlett_2i2_USB.*`). PipeWire runs `256` default quantum (`64`–`2048` bounds, `44.1`/`48`/`96 kHz` allowed rates).

## Applications, networking, and services

- **Networking & VPN** (`hosts/nix-denay/modules/system/networking.nix`, `common/modules/nixos-networking.nix`): NetworkManager, Avahi mDNS, IPv6 and ModemManager disabled, `services.mullvad-vpn` (`gui.enable = true`).
- **Applications & packaging quirks** (`hosts/nix-denay/modules/system/applications.nix`, `hosts/nix-denay/pkgs/`):
  - `brave-origin` (`plasmaSupport = true`) is the default browser (`xdg.mimeApps`).
  - `antigravity-hub` GUI and `antigravity-cli`, stock `spotify`, `discord` (`withTTS = false` matching disabled `speechd`, `disableUpdater: true` + `localModulesRoot`, pinned to `amdgpu` iGPU so it does not hold RTX 3070), `strata`, `openbot` (`disable-analytics.mjs`), `veracrypt` (app only), `cryptomator`, `google-drive-ocamlfuse` + KDE `kio-gdrive`/`kaccounts-integration`/`kaccounts-providers`, stock `virtualisation.waydroid`.
  - `appimageTools.wrapType2`: use function form `finalAttrs.contents` in `extraInstallCommands`, never a second `appimageTools.extract`.
  - `programs.localsend` (`openFirewall = true`): overrides wrapper `LD_LIBRARY_PATH` with `zlib` and `$out/app/localsend/lib` until fixed upstream.
  - `programs.obs-studio`: CUDA enabled (`cudaSupport = true`) with `obs-pipewire-audio-capture`.
  - `virtualisation.docker`: socket-activated (`enableOnBoot = false`), weekly `autoPrune`.
- **Windows VM / VFIO / Looking Glass** (`hosts/nix-denay/modules/system/vm.nix`, [reference/windows-vm.md](reference/windows-vm.md)): `virtualisation.libvirtd` (`qemu_kvm`, `swtpm`, `virtiofsd`, QEMU running as `denay:kvm`), `programs.virt-manager`, `looking-glass-client` `B7` over `/dev/shm/looking-glass` IVSHMEM (no `kvmfr` to preserve `linux-cachyos-eac`), `NOCOW` on `/var/lib/libvirt/images` with `virtio-win.iso`, and `10-rtx3070-preflight` QEMU hook.
- **Locale** (`hosts/nix-denay/modules/system/locale.nix`): `time.timeZone = "Europe/Rome"`, `i18n.defaultLocale = "en_US.UTF-8"`.
- **Gaming, osu!lazer, Flatpak & OpenDeck** (`hosts/nix-denay/modules/system/{gaming,flatpak}.nix`, `hosts/nix-denay/modules/home/applications.nix`, `hosts/nix-denay/dotfiles/gaming/osu/`):
  - Steam + gamescope + `proton-ge-bin`, Heroic, ProtonPlus, PrismLauncher, Wine, MangoHud, GameMode (`desiredgov = "powersave"`).
  - `osu!lazer`: `home.activation.osuSettings` copies `game.ini` and `input.json` absent-only (`osu!framework`'s `CreateFileSafely` unlinks symlinks); `framework.ini`, `client.realm`, and credentials are never seeded. `gaming.nix` declares `application/x-osu-*` MIME types. `home.activation.audacitySettings` seeds `Audacity4.ini` absent-only.
  - Timer-driven `flatpak-bootstrap` (`dl.flathub.org`, 10 min timeout) installs `org.vinegarhq.Sober` and `me.amankhanna.opendeck`. Daily `flatpak-update` (ordered after `flatpak-bootstrap`, 10 min timeout) updates apps and prunes unused runtimes; both notify via `notify-failure@`. `opendeck` starts via `graphical-session.target` with Discord IPC socket-proxy grant; see [reference/opendeck.md](reference/opendeck.md).
- **User maintenance** (`hosts/nix-denay/modules/home/applications.nix`): `session-health-check` alerts at login if any `btrfs-scrub@*` unit or `sbctl-cert-expiry-check.service` failed; weekly `trash-empty` (30 days) and passive `fwupd-check` (`fwupdmgr get-updates --no-unify`, never auto-flashes) timers run under `session.slice`; `flake.nix` sets `backupFileExtension = "before-home-manager"`.

## Subsystem references

- [reference/opendeck.md](reference/opendeck.md) — Flatpak sandbox boundaries, Discord IPC relay, GUI-owned profiles
- [reference/services-performance.md](reference/services-performance.md) — PC/SC polkit, Btrfs durability, 9800X3D/PRIME offload, allocator/systemd rules
- [reference/windows-vm.md](reference/windows-vm.md) — BIOS DMA Protection/IOMMU invariants, dynamic RTX 3070 VFIO without logout, KWin/Discord GPU isolation, Looking Glass B7 without `kvmfr`
