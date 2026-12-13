{ writeShellApplication, util-linux, btrfs-progs, coreutils, findutils
, rootDev, espDev
}:
writeShellApplication {
  name = "nixcfg-recover-mount";
  runtimeInputs = [ util-linux btrfs-progs coreutils findutils ];
  text = ''
    export NIXCFG_ROOT_DEV=${builtins.toJSON rootDev}
    export NIXCFG_ESP_DEV=${builtins.toJSON espDev}
  '' + builtins.readFile ./scripts/recover-mount.sh;
}
