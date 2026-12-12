{ config, lib, pkgs, ... }:

let
  openbot = pkgs.callPackage ../../pkgs/openbot { };
  owner = config.users.users.ri;
  vault = config.services.vaultSync.vaultDir or "${owner.home}/vaults/Obsidian";
  vaultView = "/run/openbot-vault";
  vaultOpts = lib.concatStringsSep "," [
    "rw"
    "nodev"
    "nosuid"
    "noexec"
    "nosymfollow"
    "force-user=1000"
    "force-group=1000"
    "create-for-user=${owner.name}"
    "create-for-group=${owner.group}"
    "chmod-deny"
    "chown-deny"
    "chgrp-deny"
    "xattr-none"
    "perms=0000:u+rwD"
    "create-with-perms=0000:u+rwD"
  ];
in
{
  systemd.services.openbot-vault-view = {
    description = "Writable vault view for OpenBot";
    after = [ "systemd-tmpfiles-setup.service" ];
    partOf = [ "docker-openbot-server.service" ];
    unitConfig.ConditionDirectoryNotEmpty = vault;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStartPre = "${pkgs.coreutils}/bin/install -d -m 0700 ${lib.escapeShellArg vaultView}";
      ExecStart = "${pkgs.bindfs}/bin/bindfs -o ${lib.escapeShellArg vaultOpts} ${lib.escapeShellArg vault} ${lib.escapeShellArg vaultView}";
      ExecStop = "${pkgs.util-linux}/bin/umount ${lib.escapeShellArg vaultView}";
    };
  };

  systemd.paths.openbot-vault-ready = {
    description = "Start OpenBot once vault directory is populated";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      DirectoryNotEmpty = vault;
      Unit = "openbot-vault-ready.service";
    };
  };

  systemd.services.openbot-vault-ready = {
    description = "Trigger OpenBot startup once vault is populated";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.systemd}/bin/systemctl start --no-block docker-openbot-server.service";
    };
  };

  virtualisation.oci-containers = {
    backend = "docker";
    containers.openbot-server = {
      inherit (openbot) image;
      volumes = [ "openbot-server-data:/data" ];
      tmpFs."/vault/.obsidian" = [ "ro" "nodev" "nosuid" "noexec" "mode=000" ];
      extraOptions = [
        "--security-opt=seccomp=${openbot.seccomp}"
        "--security-opt=no-new-privileges:true"
        "--pids-limit=512"
        "--memory=4g"
        "--shm-size=1g"
        "--stop-timeout=60"
        "--add-host=analytics.openbot.run:0.0.0.0"
        "--mount=type=bind,source=${vaultView},target=/vault,bind-recursive=disabled"
        "--mount=type=bind,source=${openbot.asar},target=/opt/OpenBot/app/resources/app.asar,readonly"
      ];
    };
  };

  systemd.services.docker-openbot-server = {
    bindsTo = [ "openbot-vault-view.service" ];
    after = [ "openbot-vault-view.service" "mihomo.service" ];
    onFailure = [ "notify-failure@%n.service" ];
    unitConfig.ConditionDirectoryNotEmpty = vault;
  };
}
