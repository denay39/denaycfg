{ config, lib, pkgs, ... }:

let
  marker = "${config.xdg.stateHome}/nixcfg/display-initialized";
  initScript = pkgs.writeShellApplication {
    name = "kde-display-init";
    runtimeInputs = [ pkgs.kdePackages.libkscreen pkgs.jq pkgs.coreutils ];
    text = ''
      marker=${lib.escapeShellArg marker}
      json=""
      for _ in $(seq 1 20); do
        if json=$(kscreen-doctor -j 2>/dev/null) && jq -e '(.outputs // []) | length > 0' >/dev/null 2>&1 <<<"$json"; then
          break
        fi
        sleep 0.5
      done
      jq -e '(.outputs // []) | length > 0' >/dev/null 2>&1 <<<"$json" || exit 1

      dp_name=$(jq -r '
        [.outputs[] | select(.connected == true and (.name | test("^DP-")))][0].name // empty
      ' <<<"$json")
      hdmi_name=$(jq -r '
        [.outputs[] | select(.connected == true and (.name | test("^HDMI-")))][0].name // empty
      ' <<<"$json")

      args=()
      if [ -n "$dp_name" ]; then
        dp_mode=$(jq -r --arg name "$dp_name" '
          (.outputs[] | select(.name == $name)) as $o |
          ([ $o.modes[] | select(.size.width == 1920 and .size.height == 1080 and (.refreshRate >= 239 and .refreshRate <= 241)) ] | sort_by(.refreshRate) | last | .id)
          // ([ $o.modes[] | select(.size.width == 1920 and .size.height == 1080) ] | sort_by(.refreshRate) | last | .id)
          // ($o.preferredModes[0] // empty)
        ' <<<"$json")
        args+=("output.$dp_name.enable" "output.$dp_name.scale.1" "output.$dp_name.position.0,0" "output.$dp_name.priority.1")
        if [ -n "$dp_mode" ]; then
          args+=("output.$dp_name.mode.$dp_mode")
        fi
      fi

      if [ -n "$hdmi_name" ]; then
        hdmi_mode=$(jq -r --arg name "$hdmi_name" '
          (.outputs[] | select(.name == $name)) as $o |
          ([ $o.modes[] | select(.size.width == 1920 and .size.height == 1080 and (.refreshRate >= 59 and .refreshRate <= 61)) ] | sort_by(.refreshRate) | last | .id)
          // ($o.preferredModes[0] // empty)
        ' <<<"$json")
        if [ -n "$dp_name" ]; then
          hdmi_pos="1920,0"
          hdmi_prio="2"
        else
          hdmi_pos="0,0"
          hdmi_prio="1"
        fi
        args+=("output.$hdmi_name.enable" "output.$hdmi_name.scale.1" "output.$hdmi_name.position.$hdmi_pos" "output.$hdmi_name.priority.$hdmi_prio")
        if [ -n "$hdmi_mode" ]; then
          args+=("output.$hdmi_name.mode.$hdmi_mode")
        fi
      fi

      if [ "''${#args[@]}" -gt 0 ]; then
        kscreen-doctor "''${args[@]}"
        mkdir -p "$(dirname "$marker")"
        printf 'initialized\n' > "$marker"
      fi
    '';
  };
in
{
  systemd.user.services.kde-display-init = {
    Unit = {
      Description = "Initialize 1080p display layout in KDE Plasma";
      After = [ "plasma-kwin_wayland.service" "graphical-session.target" ];
      PartOf = [ "graphical-session.target" ];
      ConditionPathExists = "!${marker}";
    };
    Service = {
      Type = "oneshot";
      ExecStart = lib.getExe initScript;
      Slice = "session.slice";
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };
}
