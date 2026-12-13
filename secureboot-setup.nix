{ writeShellApplication, rustPlatform, sbctl, efitools, e2fsprogs, nh, nix
, openssl, pesign, sbsigntool, tpm2-tools, coreutils, cachyosEacSigningKey ? null
}:
let
  helper = rustPlatform.buildRustPackage {
    pname = "nixcfg-secureboot-setup";
    version = "1.0.0";
    src = ./scripts/secureboot-setup;
    cargoLock.lockFile = ./scripts/secureboot-setup/Cargo.lock;
  };
in
writeShellApplication {
  name = "nixcfg-secureboot-setup";
  runtimeInputs = [ sbctl efitools e2fsprogs nh nix openssl pesign sbsigntool tpm2-tools coreutils ];
  text = ''
    ${if cachyosEacSigningKey != null then ''
    export NIXCFG_EAC_CA_CRT=${cachyosEacSigningKey}/cachyos-eac-ca.crt
    export NIXCFG_EAC_CA_DER=${cachyosEacSigningKey}/cachyos-eac-ca.der
    '' else ""}
    help_only=0
    for arg in "$@"; do
      case "$arg" in
        -h|--help) help_only=1; break ;;
      esac
    done
    if (( help_only == 0 && EUID != 0 )); then
      exec /run/wrappers/bin/sudo -- "$(readlink -f -- "$0")" "$@"
    fi
    exec ${helper}/bin/nixcfg-secureboot-setup "$@"
  '';
}
