{ writeShellApplication, nix, nixos-install-tools, git, jq, util-linux, parted
, dosfstools, btrfs-progs, systemd, pam_u2f, sbsigntool, coreutils, findutils, gnutar
, flakeSource ? null
}:
writeShellApplication {
  name = "nixcfg-install";
  runtimeInputs = [
    nix nixos-install-tools git jq util-linux parted dosfstools btrfs-progs
    systemd pam_u2f sbsigntool coreutils findutils gnutar
  ];
  text = builtins.readFile ./scripts/lib.sh + builtins.readFile ./scripts/install.sh;
}
