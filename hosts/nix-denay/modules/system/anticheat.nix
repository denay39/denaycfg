{ lib, pkgs, ... }:
let
  eacCaCrt = "${pkgs.cachyosKernels.cachyos-eac-signing-key}/cachyos-eac-ca.crt";
  eacCaDer = "${pkgs.cachyosKernels.cachyos-eac-signing-key}/cachyos-eac-ca.der";
  certExpiryCheck = pkgs.writeShellScript "sbctl-cert-expiry-check" ''
    set -eu
    failed=0
    for cert in /var/lib/sbctl/keys/PK/PK.pem /var/lib/sbctl/keys/KEK/KEK.pem /var/lib/sbctl/keys/db/db.pem ${eacCaCrt}; do
      if [ ! -f "$cert" ]; then
        echo "Missing Secure Boot certificate: $cert" >&2
        failed=1
        continue
      fi
      if ! ${pkgs.openssl}/bin/openssl x509 -in "$cert" -checkend 7776000 -noout; then
        enddate=$(${pkgs.openssl}/bin/openssl x509 -in "$cert" -noout -enddate 2>/dev/null || echo "unknown")
        echo "Secure Boot certificate expires within 90 days: $cert ($enddate)" >&2
        failed=1
      fi
    done
    exit "$failed"
  '';
  systemdWithSignedBootctl = pkgs.runCommand "systemd-${pkgs.systemd.version}-signed-bootctl" {
    passthru = pkgs.systemd.passthru // {
      inherit (pkgs.systemd) pname version man dev;
    };
    meta = pkgs.systemd.meta // {
      outputsToInstall = [ "out" ];
    };
  } ''
    mkdir -p "$out"
    for entry in ${pkgs.systemd}/*; do
      name=$(basename "$entry")
      if [ "$name" != "bin" ] && [ "$name" != "lib" ] && [ "$name" != "example" ]; then
        ln -s "$entry" "$out/$name"
      fi
    done
    cp -r ${pkgs.systemd}/example "$out/example"
    chmod -R u+w "$out/example"
    find "$out/example" -type f -exec ${pkgs.gnused}/bin/sed -i "s|${pkgs.systemd}|$out|g" {} +
    mkdir -p "$out/bin"
    for entry in ${pkgs.systemd}/bin/*; do
      name=$(basename "$entry")
      if [ "$name" != "bootctl" ]; then
        ln -s "$entry" "$out/bin/$name"
      fi
    done
    ln -s ${pkgs.cachyosKernels.systemd-with-signed-bootloader}/bin/bootctl "$out/bin/bootctl"
    mkdir -p "$out/lib"
    for entry in ${pkgs.systemd}/lib/*; do
      name=$(basename "$entry")
      if [ "$name" != "systemd" ]; then
        ln -s "$entry" "$out/lib/$name"
      fi
    done
    mkdir -p "$out/lib/systemd"
    for entry in ${pkgs.systemd}/lib/systemd/*; do
      name=$(basename "$entry")
      if [ "$name" != "boot" ]; then
        ln -s "$entry" "$out/lib/systemd/$name"
      fi
    done
    mkdir -p "$out/lib/systemd/boot/efi"
    ln -s ${pkgs.cachyosKernels.systemd-boot-cachyos-signed}/systemd-bootx64.efi \
      "$out/lib/systemd/boot/efi/systemd-bootx64.efi"
  '';
in
{
  cachyos-eac.enable = true;
  services.epic-eac.enable = true;

  boot.kernelPackages = lib.mkForce (pkgs.cachyosKernels.linuxPackages-cachyos-eac.extend (_: _: {
    inherit (pkgs.linuxPackages) cpupower;
  }));
  systemd.package = lib.mkForce systemdWithSignedBootctl;
  boot.initrd.systemd.package = pkgs.systemd;

  boot.loader.systemd-boot.extraInstallCommands = with pkgs; ''
    ca=${eacCaDer}
    ca_crt=${eacCaCrt}
    db=/sys/firmware/efi/efivars/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f
    setup_mode=/sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c
    secure_boot=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
    for efi in /boot/EFI/systemd/systemd-bootx64.efi /boot/EFI/BOOT/BOOTX64.EFI; do
      ${sbsigntool}/bin/sbverify --cert "$ca_crt" "$efi"
    done
    ca_b64=$(${coreutils}/bin/base64 -w0 "$ca")
    keys_json=$(${lib.getExe sbctl} list-enrolled-keys --json)
    if ! printf '%s\n' "$keys_json" | ${lib.getExe jq} -e --arg ca "$ca_b64" '(.DB // []) | any(.Raw == $ca)' > /dev/null; then
      if [ -r "$secure_boot" ] && [ "$(${coreutils}/bin/od -An -tx1 -j4 -N1 "$secure_boot" | ${coreutils}/bin/tr -d ' \n')" = "00" ] && [ ! -e /var/lib/sbctl ]; then
        echo "Secure Boot is disabled and /var/lib/sbctl is not initialized yet; skipping CachyOS EAC CA db enrollment until secureboot-setup is run."
      else
        if [ ! -r "$setup_mode" ] || [ "$(${coreutils}/bin/od -An -tx1 -j4 -N1 "$setup_mode" | ${coreutils}/bin/tr -d ' \n')" != "00" ]; then
          echo "Refusing to append CachyOS EAC CA while firmware is in Setup Mode; enroll keys via secureboot-setup first." >&2
          exit 1
        fi
        kek_pem=/var/lib/sbctl/keys/KEK/KEK.pem
        kek_key=/var/lib/sbctl/keys/KEK/KEK.key
        if [ ! -r "$kek_pem" ] || [ ! -r "$kek_key" ] || [ ! -r /var/lib/sbctl/GUID ]; then
          echo "Missing local sbctl KEK keys or GUID under /var/lib/sbctl; refusing to modify db." >&2
          exit 1
        fi
        kek_b64=$(${openssl}/bin/openssl x509 -in "$kek_pem" -outform der | ${coreutils}/bin/base64 -w0)
        if ! printf '%s\n' "$keys_json" | ${lib.getExe jq} -e --arg kek "$kek_b64" '(.KEK // []) | any(.Raw == $kek)' > /dev/null; then
          echo "Local sbctl KEK is not enrolled in firmware KEK; refusing to modify db." >&2
          exit 1
        fi
        echo "appending the CachyOS EAC CA to db..."
        locked=0
        restore_db() {
          if [ "$locked" -eq 1 ]; then
            ${e2fsprogs}/bin/chattr +i "$db" || true
            locked=0
          fi
        }
        trap restore_db EXIT INT TERM
        if [ -e "$db" ] && ${e2fsprogs}/bin/lsattr -d "$db" | ${gnugrep}/bin/grep -qE '^[^[:space:]]*i'; then
          locked=1
          ${e2fsprogs}/bin/chattr -i "$db"
        fi
        ${efitools}/bin/efi-updatevar -a -g "$(${coreutils}/bin/cat /var/lib/sbctl/GUID)" \
          -k "$kek_key" -c "$ca" db
        restore_db
        trap - EXIT INT TERM
        keys_json=$(${lib.getExe sbctl} list-enrolled-keys --json)
        printf '%s\n' "$keys_json" | ${lib.getExe jq} -e --arg ca "$ca_b64" '(.DB // []) | any(.Raw == $ca)' > /dev/null
      fi
    fi
  '';

  systemd.services.sbctl-cert-expiry-check = {
    description = "Check Secure Boot and CachyOS EAC certificate expiry";
    unitConfig.ConditionPathExists = "/var/lib/sbctl/keys";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = certExpiryCheck;
      ProtectSystem = "strict";
      ReadOnlyPaths = [ "/var/lib/sbctl" ];
      PrivateNetwork = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };
  systemd.timers.sbctl-cert-expiry-check = {
    description = "Monthly Secure Boot certificate expiry check";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "monthly";
      RandomizedDelaySec = "1h";
      Persistent = true;
    };
  };

  environment.systemPackages = [ pkgs.efibootmgr ];
}
