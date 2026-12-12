{ config, lib, pkgs, ... }:

let
  cfg = config.services.vaultSync;
  owner = config.users.users.${cfg.user};
  vaultParent = dirOf cfg.vaultDir;
  vaultSync = pkgs.callPackage ../../pkgs/vault-sync { };
in
{
  options.services.vaultSync = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable self-hosted Obsidian vault synchronization server.";
    };
    user = lib.mkOption {
      type = lib.types.str;
      default = "ri";
      description = "System user owning the plaintext vault and sync daemon.";
    };
    vaultDir = lib.mkOption {
      type = lib.types.str;
      default = "${config.users.users.ri.home}/vaults/Obsidian";
      description = "Canonical plaintext vault directory on disk.";
    };
    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/vault-sync";
      description = "SQLite index, device token hashes, and file history directory.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 8484;
      description = "Loopback HTTP/WebSocket listen port.";
    };
    maxFileSizeMb = lib.mkOption {
      type = lib.types.int;
      default = 100;
      description = "Maximum synced file size in MiB.";
    };
    historyKeep = lib.mkOption {
      type = lib.types.int;
      default = 10;
      description = "Number of gzipped history snapshots retained per path.";
    };
    sweepIntervalSeconds = lib.mkOption {
      type = lib.types.int;
      default = 60;
      description = "Periodic fallback scan interval in seconds.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ vaultSync ];

    systemd.tmpfiles.rules = [
      "d ${vaultParent} 0700 ${owner.name} ${owner.group} -"
      "d ${cfg.vaultDir} 0700 ${owner.name} ${owner.group} -"
      "d ${cfg.stateDir} 0700 ${owner.name} ${owner.group} -"
    ];

    systemd.services.vault-sync = {
      description = "Self-hosted Obsidian vault synchronization server";
      wantedBy = [ "multi-user.target" ];
      after = [
        "local-fs.target"
        "systemd-tmpfiles-setup.service"
      ];
      onFailure = [ "notify-failure@%n.service" ];
      serviceConfig = {
        User = owner.name;
        Group = owner.group;
        UMask = "0077";
        ExecStart = lib.concatStringsSep " " [
          (lib.getExe vaultSync)
          "--vault-dir"
          (lib.escapeShellArg cfg.vaultDir)
          "--state-dir"
          (lib.escapeShellArg cfg.stateDir)
          "serve"
          "--host"
          "127.0.0.1"
          "--port"
          (toString cfg.port)
          "--plugin-dir"
          (lib.escapeShellArg "${vaultSync}/share/vault-sync/plugin")
          "--max-file-mb"
          (toString cfg.maxFileSizeMb)
          "--history-keep"
          (toString cfg.historyKeep)
          "--sweep-interval"
          (toString cfg.sweepIntervalSeconds)
        ];
        Restart = "always";
        RestartSec = "5s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = "read-only";
        ReadWritePaths = [
          cfg.vaultDir
          cfg.stateDir
        ];
        InaccessiblePaths = [
          "-/etc/nixos"
          "-${owner.home}/.ssh"
        ];
      };
    };
  };
}
