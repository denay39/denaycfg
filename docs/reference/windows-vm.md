# Windows VM, Dynamic RTX 3070 VFIO, and Looking Glass (`nix-denay`)

Sources: `hosts/nix-denay/modules/system/{vm,session}.nix`, `hosts/nix-denay/pkgs/overlay.nix`, `hosts/nix-denay/default.nix`.

## BIOS and IOMMU invariants (MSI MAG B650 Tomahawk WiFi)

- `SVM Mode = Enabled` (exposes `/dev/kvm`) and `IOMMU = Enabled` (required by both `cachyos-eac` and VFIO).
- **BIOS DMA Protection must remain `Disabled`** (`DMA Protection`, `Pre-boot DMA Protection`, `DMAr Support`, `Kernel DMA Protection`). On MSI B650 AGESA/BIOS releases, enabling these inserts global `IOMMU_RESV_DIRECT` 1:1 IVMD ranges into `/sys/kernel/iommu_groups/*/reserved_regions` across all groups, causing `vfio-pci` to reject container attachment (`Firmware has requested this device have a 1:1 IOMMU mapping`). Disabling BIOS DMA Protection removes the `direct` ranges while keeping all IOMMU groups in `DMA-FQ` under `iommu.passthrough=0` + `amd_iommu=force_isolation`, preserving `cachyos-eac` / EAC Linux v2 compliance.
- Clean single-device IOMMU groups (no ACS patch needed):
  - **Group 12 (`DMA-FQ`):** RTX 3070 VGA (`0000:01:00.0`, `10de:2488`) + RTX 3070 HDMI Audio (`0000:01:00.1`, `10de:228b`).
  - **Group 13 (`DMA-FQ`):** primary NVMe controller (`0000:02:00.0`, `15b7:5041`).

## Dynamic RTX 3070 handoff without logout

Both displays attach to the motherboard (`amdgpu`, `0000:0f:00.0`). RTX 3070 stays on `nvidia` for `nvidia-offload` when no VM runs and detaches to `vfio-pci` on VM start without restarting KDE/SDDM:

- **NVIDIA fbdev (`vm.nix`):** `hardware.nvidia.moduleParams.nvidia-drm.fbdev = lib.mkForce 0` prevents `nvidia-drm` fbdev from blocking PCI unbind.
- **KWin DRM & fullscreen scanout (`session.nix`):**
  - `KWIN_DRM_DEVICES` splits on `:`, so `/dev/dri/by-path/pci-0000:0f:00.0-card` breaks KWin. A udev rule (`SUBSYSTEM=="drm", ENV{DEVTYPE}=="drm_minor", KERNEL=="card*", KERNELS=="0000:0f:00.0", SUBSYSTEMS=="pci"`) creates the colon-free symlink `/dev/dri/amdgpu-igpu`, and `KWIN_DRM_DEVICES=/dev/dri/amdgpu-igpu` pins KWin to it.
  - `KWIN_DRM_NO_DIRECT_SCANOUT=1` prevents fullscreen RDNA2 iGPU scanout tiling corruption under KWin Wayland.
- **KWin EGL/Vulkan isolation (`session.nix`):** `systemd.user.units."plasma-kwin_wayland.service"` (`overrideStrategy = "asDropin"`, raw `text`) sets `__EGL_VENDOR_LIBRARY_FILENAMES=/run/opengl-driver/share/glvnd/egl_vendor.d/50_mesa.json` and `VK_DRIVER_FILES=/run/opengl-driver/share/vulkan/icd.d/radeon_icd.x86_64.json` so `kwin_wayland` never opens `/dev/nvidia0` via GLVND while user apps still use `nvidia-offload`. Never use `systemd.user.services` here (it injects a minimal `PATH` that breaks KWin startup) and never use `environment.etc."systemd/user/..."` (`/etc/systemd/user` is a read-only symlink to `user-units`).
- **Discord iGPU pinning and TTS fix (`overlay.nix`):** `discord` overrides `withTTS = false` first (before `unwrappedDiscord.overrideAttrs`) to prevent `libspeechd` `SIGTRAP` crashes under `services.speechd.enable = false`, and wraps `bin/Discord` with `LIBVA_DRIVER_NAME=radeonsi`, Mesa EGL/GLX (`50_mesa.json`, `mesa`), `VK_DRIVER_FILES=.../radeon_icd.x86_64.json`, and `CUDA_VISIBLE_DEVICES=""` so Discord never holds `/dev/nvidia*`.
- **Libvirt PCI management and preflight hook (`vm.nix`):**
  - Libvirt `<hostdev mode='subsystem' type='pci' managed='yes'>` handles PCI detach (`nvidia`/`snd_hda_intel` -> `vfio-pci`) on start and automatic reattach on shutdown.
  - `hooks.qemu."10-rtx3070-preflight"` triggers only on `prepare/begin` when the domain XML contains `<hostdev ... type='pci'>...<source>...bus='0x01' slot='0x00' function='0x0'...</hostdev>` (avoiding false matches on guest PCI bridges at `bus='0x01'`) and fails loudly with offending PIDs if any host process holds `/dev/nvidia*`.
  - After changing hook scripts with `nh os switch`, restart `libvirtd-config.service` to refresh `/var/lib/libvirt/hooks/qemu.d/`.

## Libvirt, QEMU, storage, audio, and Looking Glass B7

- **No `kvmfr` module:** `linux-cachyos-eac` enforces `module.sig_enforce=1` and `lockdown=integrity`, prohibiting unsigned out-of-tree modules. Looking Glass `B7` runs over `/dev/shm/looking-glass` (`ivshmem-plain`, `64M`, `0660 denay kvm` via `tmpfiles` and `cgroup_device_acl`).
- **QEMU user and PipeWire audio (`vm.nix`):** `virtualisation.libvirtd.qemu.runAsRoot = true` with `user = "denay"` and `group = "kvm"` in `verbatimConfig` avoids duplicate user/group entries in `qemu.conf` while allowing direct PipeWire audio (`<audio id='1' type='pipewire' runtimeDir='/run/user/1000'/>`) and `/dev/shm/looking-glass` access.
- **Storage (`vm.nix`):** `tmpfiles` sets Btrfs `NOCOW` (`+C`) on `/var/lib/libvirt/images` and symlinks `/var/lib/libvirt/images/virtio-win.iso` to `pkgs.virtio-win.src`.
- **OVMF and TPM:** Nixpkgs QEMU bundles OVMF descriptors by default (`virtualisation.libvirtd.qemu.ovmf` is removed). Use `<os firmware='efi'><firmware><feature enabled='yes' name='secure-boot'/></firmware>` (omit `enrolled-keys='yes'`) with `<tpm model='tpm-crb'><backend type='emulator' version='2.0'/></tpm>` (`swtpm`).

## Windows 11 guest and Looking Glass B7 contract

- **VM topology:** Q35, 16 GiB RAM, 12 vCPU (`sockets=1 dies=1 cores=6 threads=2`, `host-passthrough`, `migratable=off`, `topoext` required, `svm` disabled), Hyper-V enlightenments + `vendor_id` + `<kvm><hidden state='on'/></kvm>`, pinned to Ryzen 7 9800X3D SMT pairs `1,9`, `2,10`, `3,11`, `4,12`, `5,13`, `6,14`; `emulatorpin` on `0,8`; `iothreadpin` on `7,15`.
- **Headless RTX 3070 display path:** Since no physical monitor cable plugs into RTX 3070, install Windows initially with temporary `qxl` video + `virtio-win` (`viostor\w11\amd64`, `virtio-win-guest-tools.exe`, `ivshmem` driver), attach RTX 3070 (`0000:01:00.0` + `0000:01:00.1`), install NVIDIA driver + Virtual Display Driver (`MttVDD`, explicitly assigned to RTX 3070) + Looking Glass Host `B7` (matching Nixpkgs `looking-glass-client` `B7`), then switch `<video>` to `none` and set direct disk boot (`<boot dev='hd'/>` only, omitting `<boot dev='cdrom'/>` and `<bootmenu enable='yes'/>`) while keeping SPICE on `127.0.0.1:5900` for seamless input and clipboard.
- **Shared folder (`virtiofs`):** Add `<memoryBacking><source type='memfd'/><access mode='shared'/></memoryBacking>` and `<filesystem type='mount' accessmode='passthrough'><driver type='virtiofs'/><source dir='/home/denay/VMShared'/><target dir='shared'/></filesystem>` (`virtiofsd` is discovered via `/var/lib/qemu/vhost-user`); in Windows, install WinFsp and enable `VirtioFsSvc` (`sc config VirtioFsSvc start= auto && sc start VirtioFsSvc`).
- **Client launch:** `looking-glass-client -f /dev/shm/looking-glass -m KEY_RIGHTCTRL spice:audio=no` (`spice:audio=no` prevents duplicate audio alongside QEMU PipeWire; pick an unremapped escape key on 60% keyboards; use `-F` or KDE `Alt+F3 -> More Actions -> Fullscreen` for fullscreen; stream the `Looking Glass (client)` window in Discord). User desktop shortcut (`~/Desktop/Windows 11 VM.desktop` + `~/.local/share/applications/win11-vm.desktop`) runs `~/.local/bin/launch-win11-vm.sh` to start `win11-test` via `virsh -c qemu:///system` if stopped and open Looking Glass.
