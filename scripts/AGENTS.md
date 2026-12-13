# Provisioning helpers

`install.nix` prepends `scripts/lib.sh` (`create` refuses existing files and dangling/live symlinks with private umask; `setup_traps` installs EXIT/INT/TERM traps) to `scripts/install.sh`; `recover-mount.nix` packages non-erasing `scripts/recover-mount.sh`; `secureboot-setup.nix` packages the Rust desktop Secure Boot helper in `scripts/secureboot-setup/`. Read [docs/install.md](../docs/install.md) and [docs/nix-denay-security.md](../docs/nix-denay-security.md) before changing them.

## Invariants

- Fresh install erases one selected disk after physical device verification, exclusive `flock`, `diskseq` recheck, and `ERASE` confirmation; recovery never erases. Never rerun the erasing installer after a post-erase failure.
- Partition layout is GPT with a 2 GiB FAT32 ESP (`BOOT`, mounted `fmask=0077,dmask=0077`) and a Btrfs root partition (`nixos`) with subvolumes `@` (`/`), `@home` (`/home`), `@nix` (`/nix`), and `@log` (`/var/log`) mounted with `compress=zstd:1,noatime,space_cache=v2,discard=async`. Explicitly `chmod 0755` all four subvolume roots and create `/mnt/var` at `0755` (because `setup_traps` sets `umask 077`); run repo checkout/snapshot and `nixos-install` under `umask 022` while keeping `$work` and `/etc/u2f-mappings` private (`0700`/`0600`).
- Re-evaluate `hosts/nix-denay/hardware.nix` after formatting and verify Btrfs + ESP UUIDs, subvolume mounts, and Btrfs options match before running `nixos-install`; verify installed `systemd-boot` binaries with `sbverify` against `cachyos-eac-ca.crt` after `nixos-install`.
- Set nonempty `root` and `denay` passwords; keep YubiKey sudo enrollment optional with retry/skip fallback and password fallback intact.
- `--help`, `--list-disks`, and `--plan` exercise read-only paths only; `recover-mount` never formats, erases, or runs `nixos-install`.
- `secureboot-setup` enforces exclusive lock `/run/nixcfg-secureboot.lock` in setup mode, `--status`/`--verify-backup`/`--help` are read-only, and it never deletes PK, rotates keys, toggles enforcement, or reboots.
