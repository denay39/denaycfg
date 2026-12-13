{ nixcfgPath, ... }:

let
  btrfsOptions = [ "compress=zstd:1" "noatime" "space_cache=v2" "discard=async" ];
in
{
  boot.tmp = {
    useTmpfs = true;
    tmpfsSize = "50%";
  };

  systemd.tmpfiles.rules = [
    "Z ${nixcfgPath} - denay users - -"
  ];

  fileSystems = {
    "/".options = btrfsOptions;
    "/home".options = btrfsOptions;
    "/nix".options = btrfsOptions;
    "/var/log" = {
      options = btrfsOptions;
      neededForBoot = true;
    };
  };

  services.btrfs.autoScrub = {
    enable = true;
    interval = "monthly";
  };

  services.fstrim.enable = true;
}
