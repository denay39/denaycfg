#!/usr/bin/env bash
set +x
set -euo pipefail

btrfs_opts='compress=zstd:1,noatime,space_cache=v2,discard=async'

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'HELP'
Usage: nixcfg-recover-mount [--help] [--root DEVICE] [--esp DEVICE]

Non-erasing offline recovery mounter for nix-denay from an x86_64 UEFI NixOS
live ISO. Mounts Btrfs subvolumes (@, @home, @nix, @log) and the EFI System
Partition (/boot) at /mnt without formatting, erasing, or running nixos-install.

--help         Show this help message and exit (no privileges required).
--root DEVICE  Override Btrfs root partition device (defaults to hardware.nix).
--esp DEVICE   Override EFI System Partition device (defaults to hardware.nix).
HELP
}

check_mount_target() {
  [[ ! -L /mnt ]] || fail '/mnt is a symlink; inspect manually.'
  if [[ -d /mnt ]]; then
    [[ $(realpath /mnt) == /mnt ]] || fail 'Unexpected /mnt path.'
    [[ -z $(find /mnt -mindepth 1 -maxdepth 1 -print -quit) ]] || fail '/mnt is not empty; refusing to mount over existing files.'
  elif [[ -e /mnt ]]; then
    fail '/mnt is not a directory.'
  fi
  if findmnt --mountpoint /mnt --noheadings >/dev/null; then
    fail '/mnt is already mounted.'
  fi
}

main() {
  local root_dev="" esp_dev="" fs_type=""

  while (( $# > 0 )); do
    case "$1" in
      -h|--help) usage; return ;;
      --root)
        (( $# >= 2 )) || fail '--root requires a block device path.'
        root_dev=$2
        shift 2
        ;;
      --esp)
        (( $# >= 2 )) || fail '--esp requires a block device path.'
        esp_dev=$2
        shift 2
        ;;
      *) fail "Unknown argument: $1 (see --help)." ;;
    esac
  done

  (( EUID == 0 )) || fail 'Recovery mount requires root; --help is read-only.'
  [[ -t 0 && -t 1 ]] || fail 'Recovery mount requires an interactive terminal.'
  [[ $(uname -m) == x86_64 && -d /sys/firmware/efi ]] || fail 'Boot an x86_64 UEFI NixOS live ISO.'
  [[ -e /etc/NIXOS && -d /iso ]] || fail 'Recovery mount is restricted to the NixOS live ISO (/etc/NIXOS and /iso).'
  findmnt --mountpoint /iso --noheadings >/dev/null || fail '/iso is not mounted; cannot establish live-media safety.'

  root_dev=${root_dev:-${NIXCFG_ROOT_DEV:?Missing root device default}}
  esp_dev=${esp_dev:-${NIXCFG_ESP_DEV:?Missing ESP device default}}

  check_mount_target
  [[ -b $root_dev ]] || fail "Btrfs root device not found: $root_dev (override with --root)."
  [[ -b $esp_dev ]] || fail "ESP device not found: $esp_dev (override with --esp)."

  fs_type=$(blkid --probe --match-tag TYPE --output value "$root_dev" 2>/dev/null || true)
  [[ $fs_type == btrfs ]] || fail "Expected btrfs on $root_dev (got: ${fs_type:-unknown}); override with --root."

  install -d -m 0755 /mnt
  mount -t btrfs -o "subvol=@,$btrfs_opts" "$root_dev" /mnt
  install -d -m 0755 /mnt/home /mnt/nix /mnt/var /mnt/var/log /mnt/boot
  mount -t btrfs -o "subvol=@home,$btrfs_opts" "$root_dev" /mnt/home
  mount -t btrfs -o "subvol=@nix,$btrfs_opts" "$root_dev" /mnt/nix
  mount -t btrfs -o "subvol=@log,$btrfs_opts" "$root_dev" /mnt/var/log
  mount -t vfat -o fmask=0077,dmask=0077 "$esp_dev" /mnt/boot

  cat <<'DONE'

Recovery target (nix-denay) mounted at /mnt. Nothing was modified or erased.
Next steps:
  Enter chroot:     nixos-enter --root /mnt
  Reinstall system: nixos-install --root /mnt --flake path:/mnt/etc/nixos#nix-denay --no-root-passwd --no-update-lock-file --no-channel-copy
DONE
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
