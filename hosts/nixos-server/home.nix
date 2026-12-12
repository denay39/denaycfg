{ nixcfgPath, ... }:

{
  imports = [ ../../common/modules/shell.nix ];

  home.stateVersion = "26.05";

  programs.fish.interactiveShellInit = ''
    set -l failed (systemctl list-units --failed --no-legend --plain 2>/dev/null | string collect)
    set -l disk (df -h / | awk 'NR==2 {printf "%s used (%s free)", $5, $4}')
    set -l svcs ""
    for svc in mihomo vault-sync docker-openbot-server
      set -l state (systemctl is-active $svc 2>/dev/null; or true)
      set svcs "$svcs $svc=$state"
    end
    printf 'Server:%s | / %s\n' "$svcs" "$disk"
    if test -n "$failed"
      printf 'FAILED units:\n%s\n' "$failed"
    end
    set -l booted (readlink -f /run/booted-system/kernel 2>/dev/null)
    set -l current (readlink -f /run/current-system/kernel 2>/dev/null)
    if test -n "$booted" -a -n "$current" -a "$booted" != "$current"
      printf 'Reboot pending: kernel changed since boot\n'
    end
    if test -d ${nixcfgPath}/.git
      set -l dirty (git -C ${nixcfgPath} status --porcelain 2>/dev/null | string collect)
      if test -n "$dirty"
        printf 'Dirty checkout: %s has uncommitted changes\n' ${nixcfgPath}
      end
    end
  '';
}
