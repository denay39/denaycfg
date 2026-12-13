#!/usr/bin/env bash
set +x
set -euo pipefail

host=nix-denay
repo_url='https://github.com/rikkichy/denaycfg.git'
btrfs_opts='compress=zstd:1,noatime,space_cache=v2,discard=async'

report_exit() {
  local status=$1
  if (( status == 0 )); then
    if [[ -n ${work:-} && -d $work ]]; then
      rm -rf -- "$work"
    fi
  else
    printf '\nStopped (status %s). Nothing is automatically unmounted, erased again, or unenrolled.\nKeep this root/recovery shell; inspect /mnt before recovery.\n' "$status" >&2
    if [[ -n ${work:-} && -d $work ]]; then
      printf 'Installer workspace retained at %s; remove it after recovery.\n' "$work" >&2
    fi
  fi
}

usage() {
  cat <<'HELP'
Usage: nixcfg-install [--help | --list-disks | --plan] [REPOSITORY]

Interactively install nix-denay from an x86_64 UEFI NixOS live ISO with
Secure Boot disabled, networking, and a root terminal:
  sudo nix --extra-experimental-features 'nix-command flakes' run github:rikkichy/denaycfg#install
or from a local checkout:
  sudo nix --extra-experimental-features 'nix-command flakes' run path:.#install

--help        No privilege requirements or device access.
--list-disks  Read-only disk inventory and exclusion reasons; no selection.
--plan        Optional read-only inventory and step outline; no host evaluation.
REPOSITORY    Optional local mutable Git checkout. When omitted outside a local
              checkout, clones https://github.com/rikkichy/denaycfg.git.

Installation ERASES ONE WHOLE DISK after a single ERASE confirmation. It creates
GPT, a 2 GiB FAT32 EFI partition (BOOT), and a Btrfs partition (nixos) with
subvolumes @ (/), @home (/home), @nix (/nix), and @log (/var/log).
The target checkout at /etc/nixos belongs to denay and tracks origin/main.
When installing from a local checkout, the source checkout is never modified;
local edits, deletions, and nonignored new files are retained (Git hooks/config,
result links, and Python caches are excluded).
Passwords are entered directly into passwd, never command arguments.
YubiKey enrollment for sudo is optional with retry/skip fallback; password
fallback always remains active.
No reboot, forced unmount, enrollment removal, or automatic recovery cleanup.
HELP
}

plan() {
  cat <<'PLAN'
Plan: select unused disk -> prepare repository checkout (clone origin/main or
snapshot local checkout) -> evaluate nix-denay build plan
-> ERASE confirmation -> lock and recheck disk -> GPT / 2 GiB FAT32 ESP (BOOT) /
Btrfs (nixos) with @, @home, @nix, @log subvolumes -> mount target filesystems
-> copy repository to /mnt/etc/nixos -> generate hosts/nix-denay/hardware.nix
-> verify evaluated Btrfs + ESP UUIDs and Btrfs mount options
-> nixos-install --no-root-passwd -> sbverify CachyOS-signed systemd-boot
-> chown /etc/nixos to denay:users -> set nonempty root and denay passwords
-> optional YubiKey sudo enrollment (with retry/skip and optional backup key)
-> clean installer workspace on success, retain mounted system and recovery
shell; NEVER auto-reboot. Run nix run path:/etc/nixos#secureboot-setup after
boot to enroll Secure Boot keys.

A build plan is not a completed build or a boot/authentication test. Network,
build, hardware, or token failures can still require recovery after erase.
PLAN
}

classify_disks() {
  jq --arg used "$2" '
    ($used | split("\n") | map(select(length > 0))) as $used |
    [.blockdevices[] | select(.type == "disk") |
      [recurse(.children[]?)] as $nodes |
      . + {reason:
        if any($nodes[]; .ro == true or .ro == 1) then "read-only"
        elif (.name | test("^/dev/(zram|ram)[0-9]+$")) then "RAM device"
        elif any($nodes[]; any(.mountpoints[]?; . != null and . != "")) then "mounted or swap"
        elif any($nodes[]; .type != "disk" and .type != "part") then "active device-mapper/RAID holder"
        elif any($nodes[]; .["maj:min"] as $id | $used | index($id)) then "mounted, source, swap or loop backing device"
        elif any($nodes[]; .fstype == "zfs_member") then "ZFS member; usage cannot be excluded"
        elif .size < 8589934592 then "smaller than 8 GiB"
        else "" end} | del(.children)]
  ' <<<"$1"
}

file_device() {
  local id
  if [[ -b $1 ]]; then
    id=$(lsblk --nodeps --noheadings --raw --output MAJ:MIN "$1") || return 1
  else
    id=$(findmnt --noheadings --raw --output MAJ:MIN --target "$1") || return 1
  fi
  [[ $id =~ ^[0-9]+:[0-9]+$ ]] || return 1
  printf '%s\n' "$id"
}

mounted_btrfs_devices() {
  local entry id
  for entry in /sys/fs/btrfs/*/devices/*/dev; do
    [[ -e $entry ]] || continue
    id=$(cat "$entry") || return 1
    [[ $id =~ ^[0-9]+:[0-9]+$ ]] || return 1
    printf '%s\n' "$id"
  done
}

scan_disks() {
  local blocks used swaps loops file id
  blocks=$(lsblk --json --bytes --paths --output NAME,TYPE,SIZE,VENDOR,MODEL,SERIAL,TRAN,RM,RO,MAJ:MIN,MOUNTPOINTS,FSTYPE) || return 1
  used=$(findmnt --kernel --noheadings --raw --output MAJ:MIN) || return 1
  id=$(mounted_btrfs_devices) || return 1
  used+=$'\n'"$id"
  if [[ -n ${source:-} ]]; then
    id=$(file_device "$source") || return 1
    used+=$'\n'"$id"
  fi
  swaps=$(swapon --show=NAME --noheadings --raw) || return 1
  while IFS= read -r file; do
    [[ -n $file ]] || continue
    file=$(printf '%b' "$file")
    [[ -f $file || -b $file ]] || return 1
    id=$(file_device "$file") || return 1
    used+=$'\n'"$id"
  done <<<"$swaps"
  loops=$(losetup --list --json --output BACK-FILE) || return 1
  loops=$(jq -r '.loopdevices[]?.["back-file"]' <<<"$loops") || return 1
  while IFS= read -r file; do
    [[ -n $file ]] || continue
    [[ -f $file || -b $file ]] || return 1
    id=$(file_device "$file") || return 1
    used+=$'\n'"$id"
  done <<<"$loops"
  classify_disks "$blocks" "$used"
}

disk_label() {
  jq -r '[
    .name,
    ([.vendor, .model] | map(. // "" | gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)) | join(" ")),
    (if .size >= 1000000000000 then
      (((.size / 1099511627776 * 100 | round) / 100 | tostring) + " TiB")
    else (((.size / 1073741824 * 10 | round) / 10 | tostring) + " GiB") end)
  ] | @tsv' <<<"$1"
}

show_disks() {
  local row
  printf '\nWhole disks (including excluded and external devices):\n'
  while IFS= read -r row; do
    printf '%s  %s\n' "$(disk_label "$row")" \
      "$(jq -r 'if .reason == "" then "candidate" else "EXCLUDED: " + .reason end' <<<"$row")"
  done < <(jq -c '.[]' <<<"$disks")
  if (( EUID != 0 )); then
    printf 'Non-root inventory is advisory; root must repeat all usage checks.\n'
  fi
}

choose() {
  local title=$1 label i=0 max
  shift
  max=$#
  printf '\n%s\n' "$title"
  for label in "$@"; do
    i=$((i + 1))
    printf '  %s  %s\n' "$i" "$label"
  done
  while :; do
    printf 'Select: '
    IFS= read -r choice || fail 'Input closed; cancelled.'
    if [[ $choice =~ ^[1-9][0-9]*$ && ${#choice} -le ${#max} ]] &&
      (( choice <= max )); then return; fi
    printf 'Choose a listed number, or Ctrl+C to cancel.\n'
  done
}

confirm_erase() {
  local answer
  printf '\nERASE ALL DATA for %s:\n%s\nSerial: %s\n' "$host" \
    "$(disk_label "$row")" "$(jq -r '.serial // "unknown"' <<<"$row")"
  while :; do
    printf 'Type ERASE (Ctrl+C cancels): '
    IFS= read -r answer || fail 'Input closed; nothing erased.'
    [[ $answer != ERASE ]] || return 0
    printf 'Confirmation did not match; nothing erased.\n'
  done
}

disk_candidates() {
  jq --argjson external "$1" '[.[] | select(.reason == "") |
    select($external or ((.tran != "usb") and (.rm != true) and (.rm != 1)))]' <<<"$disks"
}

select_disk() {
  local external=false candidates count
  local -a labels
  while :; do
    candidates=$(disk_candidates "$external")
    count=$(jq 'length' <<<"$candidates")
    labels=()
    while IFS= read -r row; do labels+=("$(disk_label "$row")"); done < <(jq -c '.[]' <<<"$candidates")
    if [[ $external == false ]]; then labels+=("Show external disks"); fi
    (( ${#labels[@]} > 0 )) || fail 'No unused disks available; use --list-disks for exclusion reasons.'
    choose 'Installation disk (unused whole disks only)' "${labels[@]}"
    if (( choice > count )); then external=true; continue; fi
    row=$(jq -c --argjson index "$((choice - 1))" '.[$index]' <<<"$candidates")
    disk=$(jq -r '.name' <<<"$row")
    return
  done
}

check_mount_target() {
  [[ ! -L /mnt ]] || fail '/mnt is a symlink; recover manually.'
  if [[ -d /mnt ]]; then
    [[ $(realpath /mnt) == /mnt ]] || fail 'Unexpected /mnt path.'
    [[ -z $(find /mnt -mindepth 1 -maxdepth 1 -print -quit) ]] || fail '/mnt is not empty; no automatic cleanup.'
  elif [[ -e /mnt ]]; then
    fail '/mnt is not a directory.'
  fi
  if findmnt --mountpoint /mnt --noheadings >/dev/null; then fail '/mnt is already mounted.'; fi
}

enroll_sudo() {
  local mapping=/mnt/etc/u2f-mappings registration
  sudo_enrolled=false
  if ! approve 'Enroll a YubiKey for sudo now (password fallback always works; you can also run sudo yubikey-tool add-sudo later)?'; then
    printf 'Skipping YubiKey enrollment. You can enroll after boot with: sudo yubikey-tool add-sudo\n'
    return 0
  fi
  [[ ! -e $mapping && ! -L $mapping ]] || fail 'Existing /etc/u2f-mappings must be backed up and merged manually, never overwritten.'
  while :; do
    printf '\nConnect ONLY the primary YubiKey for sudo, then press Enter (touch it when it blinks)... '
    IFS= read -r _ || fail 'Input closed.'
    rm -f -- "$work/u2f-mapping"
    if pamu2fcfg --username=denay --origin="pam://$host" --appid="pam://$host" >"$work/u2f-mapping"; then
      registration=$(<"$work/u2f-mapping")
      registration=${registration%$'\n'}
      if [[ $registration == denay:?*,?* && $registration != *$'\n'* ]]; then
        chmod 0600 "$work/u2f-mapping"
        create "$mapping" <<<"$registration"
        chown root:root "$mapping"
        chmod 0600 "$mapping"
        rm -f -- "$work/u2f-mapping"
        sudo_enrolled=true
        printf 'Sudo U2F registration installed root:root 0600; PAM authentication remains UNTESTED until boot.\n'
        return 0
      fi
      printf 'ERROR: Unexpected U2F registration output.\n' >&2
    fi
    rm -f -- "$work/u2f-mapping"
    if ! approve 'YubiKey sudo enrollment failed. Retry?'; then
      printf 'Skipping YubiKey enrollment. denay password unlocks sudo; enroll later with: sudo yubikey-tool add-sudo\n'
      return 0
    fi
  done
}

enroll_backup_yubikey() {
  [[ $sudo_enrolled == true ]] || return 0
  approve 'Enroll an additional backup YubiKey for sudo now?' || return 0
  local mapping=/mnt/etc/u2f-mappings existing extra handle tmp
  [[ -f $mapping && ! -L $mapping ]] || fail "Expected existing U2F mapping file at $mapping."
  while :; do
    printf '\nConnect ONLY the backup YubiKey for sudo, then press Enter (touch it when it blinks)... '
    IFS= read -r _ || fail 'Input closed.'
    rm -f -- "$work/u2f-backup"
    if pamu2fcfg -n --origin="pam://$host" --appid="pam://$host" >"$work/u2f-backup"; then
      extra=$(<"$work/u2f-backup")
      extra=${extra%$'\n'}
      rm -f -- "$work/u2f-backup"
      if [[ $extra == :*,* && $extra != *$'\n'* ]]; then
        existing=$(<"$mapping")
        existing=${existing%$'\n'}
        [[ $existing == denay:?*,?* && $existing != *$'\n'* ]] || fail 'Unexpected existing U2F mapping content.'
        handle=${extra#:}
        handle=${handle%%,*}
        if [[ $existing == *":$handle,"* ]]; then
          printf 'ERROR: This credential handle is already present in u2f-mappings.\n' >&2
        else
          tmp=$(mktemp "$(dirname "$mapping")/.u2f-mappings.XXXXXX")
          printf '%s%s\n' "$existing" "$extra" >"$tmp"
          chown root:root "$tmp"
          chmod 0600 "$tmp"
          sync "$tmp"
          mv -f -- "$tmp" "$mapping"
          sync "$(dirname "$mapping")"
          printf 'Backup YubiKey enrolled for sudo.\n'
          return 0
        fi
      else
        printf 'ERROR: Unexpected backup pamu2fcfg -n output.\n' >&2
      fi
    else
      rm -f -- "$work/u2f-backup"
    fi
    if ! approve 'Backup YubiKey enrollment failed. Retry?'; then
      printf 'Skipping backup YubiKey enrollment; you can add one later with: sudo yubikey-tool add-sudo\n'
      return 0
    fi
  done
}

prepare_checkout() {
  if [[ -z $source ]]; then
    printf '\nCloning %s (branch main)...\n' "$repo_url"
    ( umask 022; git clone --branch main --origin origin "$repo_url" "$work/repo" )
    chmod 0755 "$work/repo"
    [[ -f $work/repo/flake.nix && -f $work/repo/flake.lock && -f $work/repo/hosts/$host/hardware.nix ]] ||
      fail 'Cloned repository is missing expected nix-denay flake files.'
    return
  fi

  local revision file
  local -a source_git=(git -c safe.directory="$source" -C "$source")
  revision=$("${source_git[@]}" rev-parse --verify HEAD)
  mkdir -m 0755 "$work/repo"
  (
    umask 022
    git init --quiet --initial-branch=main --template= "$work/repo"
    git -c safe.directory="$source" -C "$work/repo" fetch --quiet --no-tags \
      "$source" "$revision:refs/remotes/origin/main"
    git -C "$work/repo" reset --quiet --mixed refs/remotes/origin/main
    git -C "$work/repo" remote add origin "$repo_url"
    git -C "$work/repo" branch --quiet --set-upstream-to=origin/main main
  )

  "${source_git[@]}" ls-files --cached --others --exclude-standard --deduplicate -z >"$work/source-files"
  while IFS= read -r -d '' file; do
    if [[ -e $source/$file || -L $source/$file ]]; then printf '%s\0' "$file"; fi
  done <"$work/source-files" >"$work/files"
  tar --create --file="$work/source.tar" --directory="$source" --null --verbatim-files-from \
    --exclude=.git --exclude=result --exclude='result-*' --exclude=__pycache__ \
    --no-recursion --files-from="$work/files"
  ( umask 022; tar --extract --file="$work/source.tar" --directory="$work/repo" --no-same-owner )
  rm -- "$work/source.tar"
  git -C "$work/repo" ls-files --others --exclude-standard -z >"$work/new-files"
  if [[ -s $work/new-files ]]; then
    (
      umask 022
      git --literal-pathspecs -C "$work/repo" add --intent-to-add \
        --pathspec-from-file="$work/new-files" --pathspec-file-nul
    )
  fi
}

generate_hardware_config() {
  udevadm trigger --action=change --settle "$esp" "$rootpart"
  nixos-generate-config --root "$1" --show-hardware-config >"$work/hardware.nix"
}

verify_boot_devices() {
  local btrfs_uuid esp_uuid devices
  btrfs_uuid=$(blkid --probe --match-tag UUID --output value "$rootpart")
  esp_uuid=$(blkid --probe --match-tag UUID --output value "$esp")
  [[ -n $btrfs_uuid && -n $esp_uuid ]] || fail 'Cannot read fresh disk UUIDs; refusing installation.'
  devices=$("${nixcmd[@]}" eval --json --no-update-lock-file \
    "path:/mnt/etc/nixos#nixosConfigurations.$host.config.fileSystems" --apply \
    'fs: builtins.mapAttrs (_: v: { inherit (v) device fsType neededForBoot options; }) fs')
  jq -e --arg btrfs "/dev/disk/by-uuid/$btrfs_uuid" --arg esp "/dev/disk/by-uuid/$esp_uuid" '
    . as $mounts |
    $mounts."/boot".device == $esp and
    $mounts."/boot".fsType == "vfat" and
    ([
      {mp: "/", subvol: "@"},
      {mp: "/home", subvol: "@home"},
      {mp: "/nix", subvol: "@nix"},
      {mp: "/var/log", subvol: "@log"}
    ] | all(
      . as $req |
      $mounts[$req.mp] as $fs |
      $fs != null and
      $fs.device == $btrfs and
      $fs.fsType == "btrfs" and
      ($fs.options | (index("subvol=" + $req.subvol) != null or index("subvol=/" + $req.subvol) != null) and
        index("compress=zstd:1") != null and
        index("noatime") != null and
        index("space_cache=v2") != null and
        index("discard=async") != null)
    )) and
    $mounts."/var/log".neededForBoot == true
  ' <<<"$devices" >/dev/null ||
    fail 'Boot configuration does not match the freshly formatted disk UUIDs or Btrfs mount options; refusing installation.'
}

main() {
  local mode=install selection identity current seq esp row password_status eac_ca efi
  local -a nixcmd=(nix --extra-experimental-features 'nix-command flakes')
  source=""
  if [[ ${1:-} == --help || ${1:-} == -h ]]; then usage; return; fi
  if [[ ${1:-} == --list-disks || ${1:-} == --plan ]]; then mode=${1#--}; shift; fi
  (( $# <= 1 )) || fail 'Expected at most one repository path; see --help.'
  [[ ${1:-} != -* ]] || fail 'Unknown option; see --help.'
  if (( $# == 1 )); then
    source=$(realpath -e -- "$1")
  elif [[ -f $PWD/flake.nix && -f $PWD/flake.lock && -d $PWD/.git && -f $PWD/hosts/$host/hardware.nix ]]; then
    source=$(realpath -e -- "$PWD")
  fi
  if [[ $mode != install ]]; then
    disks=$(scan_disks) || fail 'Cannot establish disk usage; inventory unavailable (try root). No mutation performed.'
    show_disks
    [[ $mode != plan ]] || plan
    return
  fi
  (( EUID == 0 )) || fail 'Installation requires root; --help and --list-disks are read-only.'
  [[ -t 0 && -t 1 ]] || fail 'Installation requires an interactive terminal (KVM/console).'
  [[ $(uname -m) == x86_64 && -d /sys/firmware/efi ]] || fail 'Boot an x86_64 UEFI NixOS live ISO.'
  [[ -e /etc/NIXOS && -d /iso ]] || fail 'Installation is restricted to the NixOS live ISO (/etc/NIXOS and /iso).'
  findmnt --mountpoint /iso --noheadings >/dev/null || fail '/iso is not mounted; cannot establish live-media safety.'
  if [[ -n $source ]]; then
    [[ -f $source/flake.nix && -f $source/flake.lock && -d $source/.git && -f $source/hosts/$host/hardware.nix ]] ||
      fail 'Provide a mutable denaycfg repository root with .git, flake.nix, flake.lock, and hosts/nix-denay/hardware.nix.'
    printf '\nSource: %s (local checkout) — public configuration only; no private identities.\n' "$source"
  else
    printf '\nSource: %s (remote clone of origin/main)\n' "$repo_url"
  fi
  check_mount_target
  unset PASSWORD NEWPASSWORD PIN
  export SYSTEMD_COLORS=0 SYSTEMD_PAGER=cat
  setup_traps
  work=$(mktemp -d /run/nixcfg-install.XXXXXX)
  disks=$(scan_disks) || fail 'Cannot establish device usage; refusing erase.'
  select_disk
  [[ -b $disk ]] || fail 'Selected disk is not a block device.'
  identity=$(jq -c '[.name, .["maj:min"], .size, .model, .serial]' <<<"$row")
  seq=$(cat "/sys/class/block/${disk##*/}/diskseq")
  prepare_checkout
  printf '\nEvaluating the %s build plan BEFORE erase (not a full build):\n' "$host"
  "${nixcmd[@]}" build --dry-run --no-link --no-update-lock-file "path:$work/repo#nixosConfigurations.$host.config.system.build.toplevel"
  confirm_erase
  exec {disk_lock}<"$disk"
  flock --nonblock "$disk_lock" || fail 'Another process has locked the disk.'
  disks=$(scan_disks) || fail 'Device usage recheck failed.'
  current=$(jq -cer --arg disk "$disk" '.[] | select(.name == $disk and .reason == "") | [.name, .["maj:min"], .size, .model, .serial]' <<<"$disks")
  [[ $current == "$identity" && $(cat "/sys/class/block/${disk##*/}/diskseq") == "$seq" ]] || fail 'Disk identity or use changed; refusing erase.'
  check_mount_target
  parted --script "$disk" -- mklabel gpt mkpart ESP fat32 1MiB 2049MiB set 1 esp on mkpart nixos btrfs 2049MiB 100%
  blockdev --rereadpt "$disk"
  flock --unlock "$disk_lock"
  exec {disk_lock}<&-
  udevadm settle
  selection=$(lsblk --json --paths --output NAME,TYPE,PARTLABEL "$disk")
  esp=$(jq -er '.blockdevices[0].children | map(select(.type == "part" and .partlabel == "ESP")) | if length == 1 then .[0].name else error("EFI partition missing/ambiguous") end' <<<"$selection")
  rootpart=$(jq -er '.blockdevices[0].children | map(select(.type == "part" and .partlabel == "nixos")) | if length == 1 then .[0].name else error("root partition missing/ambiguous") end' <<<"$selection")
  mkfs.fat -F 32 -n BOOT "$esp"
  mkfs.btrfs -f -L nixos "$rootpart"
  install -d -m 0755 "$work/btrfs-root"
  mount -t btrfs -o subvolid=5 "$rootpart" "$work/btrfs-root"
  btrfs subvolume create "$work/btrfs-root/@"
  btrfs subvolume create "$work/btrfs-root/@home"
  btrfs subvolume create "$work/btrfs-root/@nix"
  btrfs subvolume create "$work/btrfs-root/@log"
  chmod 0755 "$work/btrfs-root/@" "$work/btrfs-root/@home" "$work/btrfs-root/@nix" "$work/btrfs-root/@log"
  umount "$work/btrfs-root"
  install -d -m 0755 /mnt
  mount -t btrfs -o "subvol=@,$btrfs_opts" "$rootpart" /mnt
  install -d -m 0755 /mnt/home /mnt/nix /mnt/var /mnt/var/log /mnt/boot /mnt/etc /mnt/etc/nixos
  mount -t btrfs -o "subvol=@home,$btrfs_opts" "$rootpart" /mnt/home
  mount -t btrfs -o "subvol=@nix,$btrfs_opts" "$rootpart" /mnt/nix
  mount -t btrfs -o "subvol=@log,$btrfs_opts" "$rootpart" /mnt/var/log
  mount -t vfat -o fmask=0077,dmask=0077 "$esp" /mnt/boot
  cp -a "$work/repo/." /mnt/etc/nixos/
  generate_hardware_config /mnt
  rm -- "/mnt/etc/nixos/hosts/$host/hardware.nix"
  install -m 0644 "$work/hardware.nix" "/mnt/etc/nixos/hosts/$host/hardware.nix"
  verify_boot_devices
  ( umask 022; nixos-install --root /mnt --flake "path:/mnt/etc/nixos#$host" --no-update-lock-file --no-root-passwd )
  eac_ca=$("${nixcmd[@]}" eval --raw --no-update-lock-file \
    "path:/mnt/etc/nixos#nixosConfigurations.$host.pkgs.cachyosKernels.cachyos-eac-signing-key")/cachyos-eac-ca.crt
  for efi in /mnt/boot/EFI/systemd/systemd-bootx64.efi /mnt/boot/EFI/BOOT/BOOTX64.EFI; do
    sbverify --cert "/mnt$eac_ca" "$efi" ||
      fail "Installed systemd-boot signature ($efi) does not verify against the CachyOS EAC CA certificate; do not reboot."
  done
  nixos-enter --root /mnt -c 'chown -R denay:users /etc/nixos'
  printf '\nSet a nonempty ROOT recovery password:\n'
  nixos-enter --root /mnt -c 'passwd root'
  password_status=$(nixos-enter --root /mnt -c 'passwd --status root')
  [[ $password_status == 'root P '* ]] || fail 'Root does not have an unlocked password.'
  printf '\nSet a nonempty DENAY password (used for sudo fallback and screen unlock):\n'
  nixos-enter --root /mnt -c 'passwd denay'
  password_status=$(nixos-enter --root /mnt -c 'passwd --status denay')
  [[ $password_status == 'denay P '* ]] || fail 'denay does not have an unlocked password.'
  enroll_sudo
  enroll_backup_yubikey
  sync
  cat <<'DONE'

Installation completed. The target stays mounted at /mnt; no reboot.
The Git checkout at /etc/nixos belongs to denay and tracks origin/main.
Generated hosts/nix-denay/hardware.nix remains uncommitted; commit or preserve it.
After reboot, test sudo and sudo -i with fresh sudo -k before each check
(YubiKey touch, password fallback without YubiKey, and wrong password rejection).
To enroll or add a backup YubiKey later, run: sudo yubikey-tool add-sudo
To enroll Secure Boot keys and enable Secure Boot after boot, run:
  nix run path:/etc/nixos#secureboot-setup
DONE
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
