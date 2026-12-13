# Linux Installation and Recovery

Applies to x86_64 NixOS host `nix-denay` (user `denay`). Fresh installation erases the selected disk; recovery never does.

## Guided installer (`install.nix`, `scripts/install.sh`)

Run from a networked x86_64 UEFI NixOS live ISO with Secure Boot disabled directly from GitHub:

```sh
sudo nix --extra-experimental-features 'nix-command flakes' run github:rikkichy/denaycfg#install
```

Or from a local mutable checkout:

```sh
sudo nix --extra-experimental-features 'nix-command flakes' run path:.#install
```

Read-only surfaces: `--help`, `--list-disks`, `--plan` (do not prove installation, PAM, or cold boot).

What the installer enforces:
- Selects an unused whole disk (refusing mounted disks, active device-mapper/RAID holders, swap, live-media backing devices, mounted Btrfs members, and unresolved usage), prepares the checkout, and runs `nix build --dry-run` before erase.
- Locks the target disk with `flock` and rechecks identity and `diskseq` after `ERASE` confirmation.
- Creates GPT with a 2 GiB FAT32 ESP (`BOOT`, mounted at `/boot` with `fmask=0077,dmask=0077`) and a Btrfs root partition (`nixos`) with subvolumes `@` (`/`), `@home` (`/home`), `@nix` (`/nix`), and `@log` (`/var/log`) mounted with `compress=zstd:1,noatime,space_cache=v2,discard=async`.
- Prepares an independent `denay`-owned Git checkout in `/mnt/etc/nixos` tracking `https://github.com/rikkichy/denaycfg.git` `origin/main` (cloning directly when run without a local checkout, or snapshotting a local checkout while preserving tracked/nonignored edits and marking new files intent-to-add).
- Generates `hosts/nix-denay/hardware.nix` via `nixos-generate-config` after `udevadm trigger --action=change --settle`, and validates evaluated Btrfs + ESP UUIDs, subvolume mounts, and Btrfs mount options against live `blkid` before running `nixos-install --root /mnt --flake path:/mnt/etc/nixos#nix-denay --no-update-lock-file --no-root-passwd`. After `nixos-install`, verifies `/mnt/boot/EFI/systemd/systemd-bootx64.efi` and `/mnt/boot/EFI/BOOT/BOOTX64.EFI` with `sbverify` against `cachyos-eac-ca.crt`.
- Sets nonempty `root` and `denay` passwords, then offers optional YubiKey sudo enrollment (`pamu2fcfg --username=denay --origin=pam://nix-denay --appid=pam://nix-denay` into `/mnt/etc/u2f-mappings` `root:root 0600`) with retry/skip fallback and an optional backup YubiKey prompt.
- Removes its private `/run/nixcfg-install.*` workspace on clean exit-0 success and retains it on failure; never auto-reboots; never rerun after a post-erase failure (keep `/mnt` and the recovery shell). After first boot, run `nix run path:/etc/nixos#secureboot-setup` to enroll Secure Boot keys and enable Secure Boot (see [nix-denay-security.md](nix-denay-security.md)).

## Offline recovery (`recover-mount.nix`, `scripts/recover-mount.sh`)

Run the non-erasing Btrfs recovery mounter from an x86_64 UEFI NixOS live ISO (defaulting to devices from `hosts/nix-denay/hardware.nix` with optional `--root` and `--esp` overrides):

```sh
sudo nix --extra-experimental-features 'nix-command flakes' run github:rikkichy/denaycfg#recover-mount
```

Or from a local checkout:

```sh
sudo nix --extra-experimental-features 'nix-command flakes' run path:.#recover-mount
```

Manual recovery equivalent (replace `/dev/disk/by-label/nixos` and `/dev/disk/by-label/BOOT` with exact partition devices if needed):

```bash
btrfs_opts='compress=zstd:1,noatime,space_cache=v2,discard=async'
install -d -m 0755 /mnt
mount -t btrfs -o "subvol=@,$btrfs_opts" /dev/disk/by-label/nixos /mnt
install -d -m 0755 /mnt/home /mnt/nix /mnt/var/log /mnt/boot
mount -t btrfs -o "subvol=@home,$btrfs_opts" /dev/disk/by-label/nixos /mnt/home
mount -t btrfs -o "subvol=@nix,$btrfs_opts" /dev/disk/by-label/nixos /mnt/nix
mount -t btrfs -o "subvol=@log,$btrfs_opts" /dev/disk/by-label/nixos /mnt/var/log
mount -t vfat -o fmask=0077,dmask=0077 /dev/disk/by-label/BOOT /mnt/boot
nixos-install --root /mnt --flake path:/mnt/etc/nixos#nix-denay --no-root-passwd --no-update-lock-file --no-channel-copy
```

## Adopting a checkout without `.git`

If `/etc/nixos` lacks `.git`, back it up outside `/etc/nixos`, `sudo chown -R denay:users /etc/nixos`, then initialize without touching working files:

```sh
cd /etc/nixos
git init -b main
git remote add origin https://github.com/rikkichy/denaycfg.git
git fetch origin
git branch --set-upstream-to=origin/main main
git reset --mixed origin/main
```

Review `git diff` (generated `hosts/nix-denay/hardware.nix`, local edits) and commit only intended public files.
