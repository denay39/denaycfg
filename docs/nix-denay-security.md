# nix-denay — Boot, Security, and Auth

Sources: `hosts/nix-denay/{hardware,boot,storage}.nix`, `hosts/nix-denay/modules/system/{anticheat,security,session}.nix`, `common/modules/nixos-yubikey.nix`, `common/pkgs/yubikey-tool.nix`, `secureboot-setup.nix`, `scripts/secureboot-setup/`.

Host identity: hostname `nix-denay`, user `denay`, PAM origin/appid `pam://nix-denay`, U2F mapping file `/etc/u2f-mappings` (`root:root`, `0600`).

## Bootloader and Secure Boot

- `hosts/nix-denay/boot.nix` configures `boot.loader.timeout = 1`, `boot.loader.efi.canTouchEfiVariables = true`, `boot.loader.systemd-boot.configurationLimit = 10`, `editor = false`, and `pkgs.sbctl`. One-shot menu override: `sudo systemctl reboot --boot-loader-menu=30s`. Inspect generations in `/boot/loader/entries/` and `readlink /nix/var/nix/profiles/system`.
- `hosts/nix-denay/modules/system/security.nix` enables `security.protectKernelImage = true`.
- `/boot` is mounted with `fmask=0077,dmask=0077`.
- Local `sbctl` PK/KEK/db keys live under root-only `/var/lib/sbctl` (persisted on Btrfs `@`). Public pre-enrollment snapshot: `/var/lib/sbctl/before-enrollment`.
- `nix run path:/etc/nixos#secureboot-setup` (`--status`, `--verify-backup DIR`, `--help` read-only) is a desktop-only Rust helper enforcing exclusive lock `/run/nixcfg-secureboot.lock` in setup mode, key-pair checks, `dbx` SHA-256 revocation checks against `systemd-boot` Authenticode and TPM event log (`serde-saphyr`), immutable-flag restoration (`chattr -i/+i` on `KEK`/`db`), `sbctl enroll-keys --append --microsoft --firmware-builtin=db,KEK`, `nh os boot`, and `sbverify` of installed `systemd-boot` images. `--status` runs a full read-only Secure Boot and EAC acceptance check (firmware mode, local keys, `dbx`, CachyOS EAC CA in `db`, 90-day cert expiry, `sbverify`, backup integrity, `-cachyos-eac` kernel, lockdown, LSM, `kexec_load_disabled`, IOMMU `DMA`/`DMA-FQ`, TPM PCR 7 authority); `--verify-backup DIR` validates an offline `/var/lib/sbctl` backup. It never deletes PK, rotates keys, toggles enforcement, or reboots.
- **BIOS hazards**:
  - Some boards (notably MSI) delete **all** Secure Boot keys on "Reset To Setup Mode" rather than PK-only; enter Setup Mode only via an explicit PK-only deletion.
  - Boards triggering `sbctl` [FQ0001](https://github.com/Foxboron/sbctl/wiki/FQ0001) should select **Maximum Security** (or set Option ROM / Removable / Fixed Media to **Deny Execute**).
  - Restoring missing `dbx` in Setup Mode requires a validated `.esl` (without 4-byte efivarfs header) via `efi-updatevar -e -f FILE dbx`.

## Easy Anti-Cheat boot path

- `hosts/nix-denay/modules/system/anticheat.nix` enables `nix-cachyos-kernel`'s `cachyos-eac` and `epic-eac` modules (using the pinned overlay without `follows`), making CachyOS-signed `linux-cachyos-eac` and CachyOS-signed `systemd-boot` the host's sole kernel and bootloader.
- Upstream `nix-cachyos-kernel` (`release` branch, cached at `https://cache.lantian.pub/lantian`) auto-updates `linux-cachyos-eac`, signed `nvidia-open`, `systemd-boot-cachyos-signed`, `systemd-with-signed-bootloader`, and `cachyos-eac-signing-key`, checks signatures against the pinned CA SHA-256 `2D:EC:B6:43:0E:3A:D1:22:1A:4E:6F:D3:20:00:29:7F:13:BE:51:DC:76:AB:76:F4:1F:26:FE:44:C5:E8:36:AD`, and falls back to `archive.cachyos.org` when CachyOS's NVIDIA driver is ahead of Nixpkgs.
- `boot.kernelPackages` extends `linuxPackages-cachyos-eac` only to inherit `pkgs.linuxPackages.cpupower` (needed by `powerManagement.cpuFreqGovernor = "powersave"` because the binary kernel package lacks kernel source). `systemd.package` wraps host `pkgs.systemd` with only `bin/bootctl` and `lib/systemd/boot/efi/systemd-bootx64.efi` from `pkgs.cachyosKernels` (and `boot.initrd.systemd.package = pkgs.systemd`), keeping stage-1 and stage-2 `systemd`/PAM/NSS/`dlopen` libraries aligned with host `pkgs` while still installing unmodified CachyOS-signed `systemd-boot`. `hardware.nvidia.open = true` stays in `hardware-policy.nix` without overriding `hardware.nvidia.package`; `cachyos-eac` selects matching `branch = "stable"`.
- **Hard constraints**:
  - Never `sbctl`-sign the kernel or `systemd-boot`, never generate a self-signed UKI, and never patch/rebuild the kernel (`boot.kernelPatches` fails assertions).
  - Unsigned out-of-tree modules cannot load and fail `cachyos-eac` assertions (`programs.obs-studio.enableVirtualCamera` stays disabled).
  - `cachyos-eac` sets `system.switch.inhibitors.cachyos-eac` on kernel + NVIDIA versions: stage kernel/driver updates with `nh os boot` and reboot.
  - Because `systemd-boot` boots separate kernel, initrd, and `loader/entries/*.conf` files (EAC forbids self-signed UKIs), Secure Boot verifies PE signatures of `systemd-boot` and `vmlinuz`, not the initrd or entry files.
  - `boot.loader.systemd-boot.extraInstallCommands` verifies both installed `systemd-boot` EFI binaries with `sbverify` against `cachyos-eac-ca.crt`, then checks `sbctl list-enrolled-keys --json` for the CachyOS EAC CA in `db`. When absent, if `SecureBoot == 0` and `/var/lib/sbctl` does not exist yet (initial pre-enrollment install), it skips `db` enrollment until `secureboot-setup` is run; otherwise it verifies `SetupMode == 0` and local KEK enrollment before appending the CA via `efi-updatevar -a` signed by `/var/lib/sbctl/keys/KEK/KEK.key` (lifting `db`'s immutable flag only when `lsattr -d` reports `i`, and restoring it on `EXIT`/`INT`/`TERM`), failing closed if Secure Boot is enabled, firmware is in Setup Mode, or local KEK is not enrolled.
  - Monthly read-only `sbctl-cert-expiry-check` timer (`anticheat.nix`) checks local `PK`/`KEK`/`db` certificates and `cachyos-eac-ca.crt` for >90 days remaining validity; `session-health-check` alerts on failure.
- **IOMMU**: `hosts/nix-denay/boot.nix` adds `amd_iommu=force_isolation` (preventing identity domains on IOMMUv2 devices like the iGPU) alongside `cachyos-eac`'s `iommu.passthrough=0` (`grep -H . /sys/kernel/iommu_groups/*/type` should show `DMA` or `DMA-FQ`).
- **Acceptance checks**: `nix run path:/etc/nixos#secureboot-setup -- --status` (`*-cachyos-eac` kernel, `[integrity]` lockdown, `lockdown`/`bpf` LSM, `kexec_load_disabled = 1`, Secure Boot enabled / Setup Mode disabled, IOMMU `DMA`/`DMA-FQ`, TPM PCR 7 `CachyOS EAC CA` authority).

## Sudo U2F and YubiKey udev

- `common/modules/nixos-yubikey.nix` consolidates `pcscd`, `denay`-scoped PC/SC polkit grants (`org.debian.pcsc-lite.access_pcsc`, `org.debian.pcsc-lite.access_card`), YubiKey CLI tools (`pam_u2f`, `yubikey-manager`, `age-plugin-yubikey`, `yubikey-tool`), and `sufficient` `pam_u2f` on `sudo` and `sudo-i` (`sudo-rs` uses those service names, not `sudo-rs`), keeping `wheelNeedsPassword = true`, Unix password fallback, and account/session checks. Never use global U2F, `NOPASSWD`, `nouserok`, or `alwaysok`.
- `sudo yubikey-tool [status|add-sudo]` (`common/pkgs/yubikey-tool.nix`) reports connected YubiKeys and U2F credential counts, and performs atomic single-line `pamu2fcfg` / `pamu2fcfg -n` enrollment into `/etc/u2f-mappings` (`root:root`, `0600`), refusing symlinks, duplicate handles, or malformed files.
- `security.pam.u2f.settings` uses `authfile = "/etc/u2f-mappings"`, `origin = "pam://nix-denay"`, `appid = "pam://nix-denay"`, and **integer** `userpresence = 1`, `pinverification = 0`, `userverification = 0` (Nix's PAM renderer omits boolean `false`).
- Registration writes non-resident credentials (`pamu2fcfg --username=denay --origin=pam://nix-denay --appid=pam://nix-denay`) into `/etc/u2f-mappings` (`root:root`, `0600`), appending backup credentials to the existing `denay:` line rather than overwriting.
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
