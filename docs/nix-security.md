# nix — Boot, Security, and Private Inputs

Sources: `hosts/nix/{hardware,boot}.nix`, `hosts/nix/modules/system/{anticheat,security,session,impermanence}.nix`, `common/modules/nixos-yubikey.nix`, `secureboot-setup.nix`, `scripts/secureboot-setup/`.

Hardware identifiers (`nix` only): LUKS2 backing `/dev/disk/by-uuid/7f0ee47d-3794-4ec0-a006-f8eea8fc471a`, ESP `/dev/disk/by-uuid/612D-84DE` (mounted `/boot` with `fmask=0077,dmask=0077`), PAM origin/appid `pam://nix`.

## LUKS2 unlock and console login

- `hosts/nix/hardware.nix` defines `boot.initrd.luks.devices."cryptroot"`; `hosts/nix/boot.nix` adds `allowDiscards = true`; `common/modules/nixos-yubikey.nix` extends **that same mapping** with systemd-initrd FIDO2 (`fido2-device=auto,token-timeout=10s`). Never declare a second mapping attribute for the same partition, add `headless`, or remove passphrase/USB-HID support.
- `token-timeout=10s` bounds token discovery, not all touch waits.
- Enrollment target is the backing partition UUID (never `/dev/mapper/cryptroot`):
  ```bash
  systemd-cryptenroll /dev/disk/by-uuid/7f0ee47d-3794-4ec0-a006-f8eea8fc471a \
    --fido2-device=/dev/hidrawN --fido2-with-client-pin=no \
    --fido2-with-user-presence=yes --fido2-with-user-verification=no
  ```
- Live token-only test gotcha: Nixpkgs' `relative-token-path.patch` ignores `--external-tokens-path` and loads token plugins by basename; pass `LD_LIBRARY_PATH=/run/current-system/systemd/lib/cryptsetup` inside the root command for `cryptsetup open --test-passphrase --token-only --token-id ID DEVICE`.
- Initrd console: `fbcon=nodefer`, early NVIDIA modules (`nvidia`, `nvidia_modeset`, `nvidia_drm`), Terminus Cyrillic font (`session.nix`), and initrd-only `journald.conf.d/console.conf` (`ForwardToConsole=yes`, `MaxLevelConsole=notice`) surface FIDO2 touch cues without Plymouth.
- `greetd` autologins `ri` into UWSM/Hyprland after either FIDO2 or passphrase unlock (`initial_session`). Logout drops to plain `agreety` on VT1. Because Nixpkgs' greetd sets `useDefaultRules = false`, `session.nix` adds an explicit `sufficient` `pam_u2f` rule before the delegated `login` substack (setting `greetd.u2f.enable` alone is ineffective). `greetd` has `restartIfChanged = false`; never restart greetd to test login (re-triggers `initial_session`). GNOME login keyring uses an empty password (protected at rest by LUKS).

## Bootloader and Secure Boot

- `hosts/nix/boot.nix` configures `boot.loader.timeout = 1`, `boot.loader.efi.canTouchEfiVariables = true`, `boot.loader.systemd-boot.configurationLimit = 10`, and `editor = false`. One-shot menu override: `sudo systemctl reboot --boot-loader-menu=30s`. Inspect generations in `/boot/loader/entries/` and `readlink /nix/var/nix/profiles/system`.
- Local `sbctl` PK/KEK/db keys live under root-only `/var/lib/sbctl` (persisted via `impermanence.nix`). Public pre-enrollment snapshot: `/var/lib/sbctl/before-enrollment`.
- `nix run path:/etc/nixos#secureboot-setup` (`--status`, `--verify-backup DIR`, `--help` read-only) is a desktop-only Rust helper enforcing exclusive lock `/run/nixcfg-secureboot.lock` in setup mode, key-pair checks, `dbx` SHA-256 revocation checks against `systemd-boot` Authenticode and TPM event log (`serde-saphyr`), immutable-flag restoration (`chattr -i/+i` on `KEK`/`db`), `sbctl enroll-keys --append --microsoft --firmware-builtin=db,KEK`, `nh os boot`, and `sbverify` of installed `systemd-boot` images. `--status` runs a full read-only Secure Boot and EAC acceptance check (firmware mode, local keys, `dbx`, CachyOS EAC CA in `db`, 90-day cert expiry, `sbverify`, backup integrity, `-cachyos-eac` kernel, lockdown, LSM, `kexec_load_disabled`, IOMMU `DMA`/`DMA-FQ`, TPM PCR 7 authority); `--verify-backup DIR` validates an offline `/var/lib/sbctl` backup. It never deletes PK, rotates keys, toggles enforcement, or reboots.
- **MSI X870 BIOS hazards**:
  - **Reset To Setup Mode deletes all Secure Boot keys** (not PK-only). Enter Setup Mode only via an explicit PK-only deletion.
  - Board triggers `sbctl` [FQ0001](https://github.com/Foxboron/sbctl/wiki/FQ0001): select **Maximum Security** (or set Option ROM / Removable / Fixed Media to **Deny Execute**).
  - Restoring missing `dbx` in Setup Mode requires a validated `.esl` (without 4-byte efivarfs header) via `efi-updatevar -e -f FILE dbx`.

## Easy Anti-Cheat boot path

- `hosts/nix/modules/system/anticheat.nix` enables `nix-cachyos-kernel`'s `cachyos-eac` and `epic-eac` modules (using the pinned overlay without `follows`), making CachyOS-signed `linux-cachyos-eac` and CachyOS-signed `systemd-boot` the host's sole kernel and bootloader.
- Upstream `nix-cachyos-kernel` (`release` branch, cached at `https://cache.lantian.pub/lantian`) auto-updates `linux-cachyos-eac`, signed `nvidia-open`, `systemd-boot-cachyos-signed`, `systemd-with-signed-bootloader`, and `cachyos-eac-signing-key`, checks signatures against the pinned CA SHA-256 `2D:EC:B6:43:0E:3A:D1:22:1A:4E:6F:D3:20:00:29:7F:13:BE:51:DC:76:AB:76:F4:1F:26:FE:44:C5:E8:36:AD`, and falls back to `archive.cachyos.org` when CachyOS's NVIDIA driver is ahead of Nixpkgs.
- `boot.kernelPackages` extends `linuxPackages-cachyos-eac` only to inherit `pkgs.linuxPackages.cpupower` (needed by `powerManagement.cpuFreqGovernor = "powersave"` because the binary kernel package lacks kernel source). `boot.initrd.systemd.package = pkgs.systemd` keeps stage-1 initrd `systemd` aligned with the host `pkgs` (`libfido2`, `pcsclite`, `glibc`, `tpm2-tss`) when `nix-cachyos-kernel`'s pinned `nixos-unstable-small` moves ahead of root `nixos-unstable`, while leaving `config.systemd.package` on `systemd-with-signed-bootloader` for `systemd-boot`. `hardware.nvidia.open = true` stays in `hardware-policy.nix`; `cachyos-eac` selects matching `branch = "stable"`.
- **Hard constraints**:
  - Never `sbctl`-sign the kernel or `systemd-boot`, never generate a self-signed UKI, and never patch/rebuild the kernel (`boot.kernelPatches` fails assertions).
  - Unsigned out-of-tree modules cannot load and fail `cachyos-eac` assertions (`programs.obs-studio.enableVirtualCamera` stays disabled).
  - `cachyos-eac` sets `system.switch.inhibitors.cachyos-eac` on kernel + NVIDIA versions: stage kernel/driver updates with `nh os boot` and reboot.
  - Because `systemd-boot` boots separate kernel, initrd, and `loader/entries/*.conf` files (EAC forbids self-signed UKIs), Secure Boot verifies PE signatures of `systemd-boot` and `vmlinuz`, not the initrd or entry files.
  - `boot.loader.systemd-boot.extraInstallCommands` verifies both installed `systemd-boot` EFI binaries with `sbverify` against `cachyos-eac-ca.crt`, then idempotently checks `sbctl list-enrolled-keys --json` for the CachyOS EAC CA in `db` and appends it via `efi-updatevar -a` signed by `/var/lib/sbctl/keys/KEK/KEK.key` (lifting `db`'s immutable flag only when `lsattr -d` reports `i`, and restoring it on exit). Fails closed if local KEK is not enrolled.
  - Monthly read-only `sbctl-cert-expiry-check` timer (`anticheat.nix`) checks local `PK`/`KEK`/`db` certificates and `cachyos-eac-ca.crt` for >90 days remaining validity; `session-health-check` alerts on failure.
- **IOMMU**: `hosts/nix/boot.nix` adds `amd_iommu=force_isolation` (preventing identity domains on IOMMUv2 devices like the iGPU) alongside `cachyos-eac`'s `iommu.passthrough=0` (`grep -H . /sys/kernel/iommu_groups/*/type` should show `DMA` or `DMA-FQ`).
- **Acceptance checks**: `uname -r` (`*-cachyos-eac`), `/sys/kernel/security/lockdown` (`[integrity]`), `/sys/kernel/security/lsm` (includes `lockdown`, `bpf`), `/proc/sys/kernel/kexec_load_disabled` (`1`), `sudo sbctl status` (enabled, Setup Mode disabled), `nvidia-smi`, `tpm2_eventlog /sys/kernel/security/tpm0/binary_bios_measurements` (PCR 7 authority `CachyOS EAC CA` for `systemd-boot` and kernel), Waydroid, `openrgb-off`, Fortnite.

## Sudo U2F and YubiKey udev

- `common/modules/nixos-yubikey.nix` consolidates `pcscd`, `ri`-scoped PC/SC polkit grants, YubiKey CLI tools (`pam_u2f`, `yubikey-manager`, `age-plugin-yubikey`, `yubikey-tool`), and `sufficient` `pam_u2f` on `sudo` and `sudo-i` (sudo-rs uses those service names, not `sudo-rs`), keeping `wheelNeedsPassword = true`, Unix password fallback, and account/session checks. Never use global U2F, `NOPASSWD`, `nouserok`, or `alwaysok`.
- `sudo yubikey-tool [status|add-boot|add-sudo]` (`common/pkgs/yubikey-tool.nix`) reports connected tokens, LUKS2 slot counts, and U2F credential counts, and guides backup-key LUKS2 FIDO2 enrollment (with live token-only test) and atomic single-line `pamu2fcfg -n` enrollment (writing to the real backing file `/persist/etc/u2f-mappings` on `nix` or `/etc/u2f-mappings` on `nixos-server`, never overwriting symlinks or corrupt files).
- `security.pam.u2f.settings` uses `/etc/u2f-mappings` (volatile symlink to `/persist/etc/u2f-mappings` on `nix`), `origin = "pam://nix"`, `appid = "pam://nix"`, and **integer** `userpresence = 1`, `pinverification = 0`, `userverification = 0` (Nix's PAM renderer omits boolean `false`).
- Registration writes non-resident credentials (`pamu2fcfg --username=ri --origin=pam://nix --appid=pam://nix`) into `/persist/etc/u2f-mappings` (`root:root`, `0600`), merging into existing entries rather than overwriting.
- `common/modules/nixos-yubikey.nix` includes the active USB VID/PID rules from Yubico's [`69-yubikey.rules` (yubikey-personalization 1.20.0)](https://github.com/Yubico/yubikey-personalization/blob/v1.20.0/69-yubikey.rules) setting `ID_SECURITY_TOKEN=1` before `70-uaccess.rules` for OTP-only/USB nodes not covered by systemd's FIDO HID detector. Redistributed under [BSD 2-Clause](https://github.com/Yubico/yubikey-personalization/blob/v1.20.0/COPYING):

```text
Copyright (c) 2008-2014 Yubico AB
Copyright (c) 2009-2010 Tollef Fog Heen <tfheen@err.no>
Copyright (c) 2009 Christer Kaivo-oja <christer.kaivooja@gmail.com>
Copyright (c) 2010 Simon Josefsson <simon@josefsson.org>
Copyright (c) 2003, 2004 Richard Levitte <richard@levitte.org>
Copyright (c) 2010 David Dindorp <ddi@snex.dk>

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

    * Redistributions of source code must retain the above copyright
      notice, this list of conditions and the following disclaimer.

    * Redistributions in binary form must reproduce the above
      copyright notice, this list of conditions and the following
      disclaimer in the documentation and/or other materials provided
      with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## Mihomo private inputs

Shared contract for `nix` and `nixos-server` (detailed rendering/egress rules in [reference/mihomo.md](reference/mihomo.md)):

| Path | Ownership / mode | Purpose |
| --- | --- | --- |
| `/etc/mihomo/subscription.url` | `root:root`, `0600` (dir `0700`) | Primary subscription URL |
| `/etc/mihomo/quattro.url` | `root:root`, `0600` (dir `0700`) | Quattro subscription URL |
| `/sys/class/dmi/id/product_uuid` | kernel sysfs | Firmware UUID sent as `x-hwid` to both providers (no HWID file or machine-id fallback) |
| `/run/mihomo/config.yaml` | `root:root`, `0600` (dir `0700`) | Rendered config with URLs + UUID (`LoadCredential` to Mihomo) |
| `/run/mihomo-api.header` | `ri`, `0400` | Rotating controller bearer-token header only |

Updating a subscription file triggers `mihomo-reload.path`, which dry-runs `mihomo-config --dry-run` + `mihomo -t` in root-only `/run/mihomo-check` before running `systemctl try-restart mihomo.service` (rerendering config and rotating the controller token; manual restart remains `sudo systemctl restart mihomo`). Changing motherboard/VM firmware changes `product_uuid`, which may affect provider device-slot authorization.
