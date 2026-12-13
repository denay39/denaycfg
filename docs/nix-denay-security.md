# nix-denay — Boot, Security, and Auth

Sources: `hosts/nix-denay/{hardware,boot,storage}.nix`, `hosts/nix-denay/modules/system/{security,session}.nix`, `common/modules/nixos-yubikey.nix`, `common/pkgs/yubikey-tool.nix`.

Host identity: hostname `nix-denay`, user `denay`, PAM origin/appid `pam://nix-denay`, U2F mapping file `/etc/u2f-mappings` (`root:root`, `0600`).

## Bootloader

- `hosts/nix-denay/boot.nix` configures `boot.loader.timeout = 1`, `boot.loader.efi.canTouchEfiVariables = true`, `boot.loader.systemd-boot.configurationLimit = 10`, and `editor = false`.
- One-shot menu override: `sudo systemctl reboot --boot-loader-menu=30s`. Inspect generations in `/boot/loader/entries/` and `readlink /nix/var/nix/profiles/system`.
- `hosts/nix-denay/modules/system/security.nix` enables `security.protectKernelImage = true`.
- `/boot` is mounted with `fmask=0077,dmask=0077`.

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
