{
  lib,
  stdenv,
  symlinkJoin,
  writeShellApplication,
  curl,
  jq,
  gnugrep,
  gnused,
  coreutils,
  libnotify ? null,
  iproute2 ? null,
  systemd ? null,
}:
let
  isDarwin = stdenv.hostPlatform.isDarwin;
  headerFile = if isDarwin then "/var/run/mihomo-api.header" else "/run/mihomo-api.header";
  vpnBin = writeShellApplication {
    name = "vpn";
    runtimeInputs =
      [ curl jq gnugrep gnused coreutils ]
      ++ lib.optionals (!isDarwin) [ libnotify iproute2 systemd ];
    text = ''
    api_base=http://127.0.0.1:9090
    header_file=${headerFile}
    prog="''${0##*/}"
    group=""
    current_group=""

    usage() {
      printf '%s\n' \
        "usage: $prog [-g <group>] [status|list|nodes|groups|doctor|refresh|mreload|dpimod|subscription [primary|quattro]|subscriptions|use <pattern>|select <name>|ip]"
    }

    api_raw() {
      local method=$1 path=$2 timeout=$3
      shift 3
      curl -fsS --noproxy '*' --header "@$header_file" --max-time "$timeout" -X "$method" "$@" "$api_base/$path"
    }

    api() {
      local encoded timeout
      encoded=$(jq -rn --arg n "$2" '$n | @uri')
      case "$1" in proxies) timeout=3 ;; *) timeout=5 ;; esac
      if [ $# -eq 3 ]; then
        local payload
        payload=$(jq -nc --arg n "$3" '{name:$n}')
        api_raw PUT "$1/$encoded" "$timeout" --data "$payload"
      else
        api_raw GET "$1/$encoded" "$timeout"
      fi
    }

    say() {
      printf '%s\n' "$2"
      ${lib.optionalString (!isDarwin) ''notify-send -a VPN -i "$1" VPN "$2" 2>/dev/null || true''}
    }

    ensure_api() {
      if [ -n "$current_group" ]; then
        return 0
      fi
      if ! current_group=$(api proxies PROXY | jq -er '.now'); then
        say network-error-symbolic "mihomo is not answering on $api_base"
        exit 1
      fi
    }

    subscription_row() {
      case "''${1,,}" in
        primary) printf 'PRIMARY\tPrimary\n' ;;
        quattro) printf 'QUATTRO\tQuattro\n' ;;
        *) return 1 ;;
      esac
    }

    active_subscription() {
      ensure_api
      local matched
      if ! matched=$(subscription_row "$current_group" | cut -f1) || [ "$matched" != "$current_group" ]; then
        echo "unexpected PROXY selection: $current_group" >&2
        return 1
      fi
      printf '%s\n' "$current_group"
    }

    target_group() {
      if [ -n "$group" ] && [ "$group" != "PROXY" ]; then
        local info kind
        if ! info=$(api proxies "$group" 2>/dev/null); then
          echo "unknown proxy group: $group" >&2
          return 1
        fi
        kind=$(jq -r '.type // ""' <<< "$info")
        if [ "$kind" != "Selector" ]; then
          echo "not a selector group: $group" >&2
          return 1
        fi
        printf '%s\n' "$group"
      else
        active_subscription
      fi
    }

    nodes() {
      local target
      target=$(target_group)
      if [ -n "$group" ] && [ "$group" != "PROXY" ] && [ "$group" != "PRIMARY" ] && [ "$group" != "QUATTRO" ]; then
        jq -rn \
          --slurpfile g <(api proxies "$target") \
          --slurpfile p1 <(api providers/proxies primary) \
          --slurpfile p2 <(api providers/proxies quattro) '
          def delays($p):
            ($p.testUrl // "") as $url
            | ($p.proxies // [])
            | map({key: .name, value: (.extra[$url]
                | if .alive then ((.history | last | .delay) // 0) else 0 end)})
            | from_entries;
          ((delays($p2[0]) | with_entries(select(.value > 0)))
            + (delays($p1[0]) | with_entries(select(.value > 0)))) as $d
          | ($g[0].all // [])
          | map(select(. as $n
              | ["DIRECT","GLOBAL","REJECT","REJECT-DROP","PROXY","COMPATIBLE","PASS","PASS-RULE"]
              | index($n) | not))
          | map({n: ., d: ($d[.] // 0)})
          | (map(select(.d > 0)) | sort_by(.d)) + map(select(.d == 0))
          | .[] | "\(.d)\t\(.n)"
        '
      else
        jq -rn \
          --slurpfile g <(api proxies "$target") \
          --slurpfile p <(api providers/proxies "''${target,,}") '
          ($p[0].testUrl // "") as $url
          | (($p[0].proxies // [])
            | map({key: .name, value: (.extra[$url]
                | if .alive then ((.history | last | .delay) // 0) else 0 end)})
            | from_entries) as $d
          | ($g[0].all // [])
          | map(select(. as $n
              | ["DIRECT","GLOBAL","REJECT","REJECT-DROP","PROXY","COMPATIBLE","PASS","PASS-RULE"]
              | index($n) | not))
          | map({n: ., d: ($d[.] // 0)})
          | (map(select(.d > 0)) | sort_by(.d)) + map(select(.d == 0))
          | .[] | "\(.d)\t\(.n)"
        '
      fi
    }

    reject_group_flag() {
      if [ -n "$group" ]; then
        echo "-g/--group is not supported for '$1'" >&2
        exit 2
      fi
    }

    select_subscription() {
      local target label
      if ! target=$(subscription_row "''${1:-}" | cut -f1); then
        echo "usage: $prog subscription <primary|quattro>" >&2
        exit 2
      fi
      ensure_api
      api proxies PROXY "$target"
      label=$(subscription_row "$target" | cut -f2)
      say network-vpn-symbolic "subscription -- $label"
    }

    activate_selection() {
      local target
      target=$(target_group)
      api proxies "$target" "$1"
      if [ -z "$group" ] || [ "$group" = "PROXY" ]; then
        api proxies PROXY "$target"
      fi
    }

    use_node() {
      if [ -z "''${1:-}" ]; then
        echo "usage: $prog [-g <group>] use <pattern>" >&2
        exit 2
      fi
      local target
      target=$(nodes | grep -iP -m1 "\t.*$1" | cut -f2- || true)
      if [ -z "$target" ]; then
        say network-error-symbolic "no node matching '$1'"
        exit 1
      fi
      activate_selection "$target"
      if [ -n "$group" ] && [ "$group" != "PROXY" ]; then
        say network-vpn-symbolic "$group -- $target"
      else
        say network-vpn-symbolic "$target"
      fi
    }

    select_node() {
      if [ -z "''${1:-}" ]; then
        echo "usage: $prog [-g <group>] select <name>" >&2
        exit 2
      fi
      local names
      names=$(nodes | cut -f2-)
      if ! grep -qxF -- "$1" <<< "$names"; then
        say network-error-symbolic "no node named '$1'"
        exit 1
      fi
      activate_selection "$1"
      if [ -n "$group" ] && [ "$group" != "PROXY" ]; then
        say network-vpn-symbolic "$group -- $1"
      else
        say network-vpn-symbolic "$1"
      fi
    }

    status() {
      local target
      target=$(target_group)
      api proxies "$target" | jq -er '.now'
    }

    list_groups() {
      ensure_api
      api_raw GET proxies 5 | jq -r '
        (.proxies // {})
        | to_entries
        | map(select(.value.type == "Selector" and .key != "GLOBAL"))
        | sort_by(
            if .key == "PROXY" then [0, .key]
            elif .key == "PRIMARY" then [1, .key]
            elif .key == "QUATTRO" then [2, .key]
            else [3, .key] end
          )
        | .[] | "\(.key)\t\(.value.now // "--")"
      ' | while IFS=$'\t' read -r name now; do
        printf '%-14s %s\n' "$name" "$now"
      done
    }

    refresh_providers() {
      ensure_api
      local failed=0 provider
      for provider in primary quattro; do
        api_raw PUT "providers/proxies/$provider" 15 || failed=1
        api_raw GET "providers/proxies/$provider/healthcheck" 15 || failed=1
      done
      if [ "$failed" -ne 0 ]; then
        say network-error-symbolic "failed to refresh subscriptions"
        exit 1
      fi
      say network-vpn-symbolic "subscriptions refreshed"
    }

    doctor() {
      local failed=0 ${lib.optionalString (!isDarwin) ''svc="" ks="" ''}tun_v4="" ver="" proxy_now="" active_node="" provider pjson total alive dummy updated
      ${if isDarwin then ''
      if /bin/launchctl print system/org.nixos.mihomo 2>/dev/null | grep -Eq '^[[:space:]]*state = running$'; then
        printf '[OK]   org.nixos.mihomo: running\n'
      else
        printf '[FAIL] org.nixos.mihomo: not running\n'
        failed=1
      fi
      '' else ''
      svc=$(systemctl is-active mihomo.service 2>/dev/null || true)
      if [ "$svc" = "active" ]; then
        printf '[OK]   mihomo.service: active\n'
      else
        printf '[FAIL] mihomo.service: %s\n' "''${svc:-unknown}"
        failed=1
      fi

      ks=$(systemctl is-active mihomo-killswitch.service 2>/dev/null || true)
      if [ "$ks" = "active" ]; then
        printf '[OK]   mihomo-killswitch.service: active\n'
      else
        printf '[FAIL] mihomo-killswitch.service: %s\n' "''${ks:-unknown}"
        failed=1
      fi
      ''}

      if [ -r "$header_file" ]; then
        printf '[OK]   api header: readable (%s)\n' "$header_file"
      else
        printf '[FAIL] api header: unreadable or missing (%s)\n' "$header_file"
        failed=1
      fi

      ${if isDarwin then ''
      tun_v4=$(/sbin/ifconfig utun198 2>/dev/null | sed -nE 's/^[[:space:]]*inet ([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+).*/\1/p' | head -n1 || true)
      if [ -n "$tun_v4" ]; then
        printf '[OK]   tun utun198 IPv4: %s\n' "$tun_v4"
      else
        printf '[FAIL] tun utun198 IPv4: missing (interface down or no IPv4)\n'
        failed=1
      fi

      if /usr/sbin/scutil --dns 2>/dev/null | grep -Fq 'nameserver[0] : 198.18.0.2'; then
        printf '[OK]   macOS DNS hijack: 198.18.0.2 active\n'
      else
        printf '[FAIL] macOS DNS hijack: 198.18.0.2 not registered in scutil\n'
        failed=1
      fi
      '' else ''
      tun_v4=$(ip -4 -br addr show dev mihomo 2>/dev/null | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+' | head -n1 || true)
      if [ -n "$tun_v4" ]; then
        printf '[OK]   tun mihomo IPv4: %s\n' "$tun_v4"
      else
        printf '[FAIL] tun mihomo IPv4: missing (interface down or link-local IPv6 only)\n'
        failed=1
      fi
      ''}

      if [ -r "$header_file" ] && ver=$(api_raw GET version 3 2>/dev/null | jq -r '.version // empty'); then
        printf '[OK]   controller %s: mihomo %s\n' "$api_base" "$ver"
        if proxy_now=$(api proxies PROXY 2>/dev/null | jq -er '.now'); then
          active_node=$(api proxies "$proxy_now" 2>/dev/null | jq -r '.now // "unavailable"')
          printf '[OK]   active selection: %s -> %s\n' "$proxy_now" "$active_node"
        else
          printf '[FAIL] active selection: cannot read PROXY group\n'
          failed=1
        fi
        for provider in primary quattro; do
          if pjson=$(api providers/proxies "$provider" 2>/dev/null); then
            total=$(jq -r '(.proxies // []) | length' <<< "$pjson")
            alive=$(jq -r '(.testUrl // "") as $u | [(.proxies // [])[] | select(.extra[$u].alive == true)] | length' <<< "$pjson")
            dummy=$(jq -r '[(.proxies // [])[] | select(.name | test("0\\.0\\.0\\.0"))] | length' <<< "$pjson")
            updated=$(jq -r '.updatedAt // "unknown"' <<< "$pjson")
            if [ "$total" -eq 0 ] || [ "$dummy" -gt 0 ]; then
              printf '[FAIL] provider %s: %s nodes (%s alive, dummy=%s, updated=%s; check x-hwid/subscription)\n' \
                "$provider" "$total" "$alive" "$dummy" "$updated"
              if [ "''${proxy_now,,}" = "$provider" ] || [ "$total" -eq 0 ]; then
                failed=1
              fi
            elif [ "$alive" -eq 0 ]; then
              printf '[WARN] provider %s: %s nodes (0 alive yet, updated=%s)\n' "$provider" "$total" "$updated"
            else
              printf '[OK]   provider %s: %s/%s alive (updated=%s)\n' "$provider" "$alive" "$total" "$updated"
            fi
          else
            printf '[FAIL] provider %s: query failed\n' "$provider"
            failed=1
          fi
        done
      else
        printf '[FAIL] controller %s: unreachable\n' "$api_base"
        failed=1
      fi

      exit "$failed"
    }

    while [ $# -gt 0 ]; do
      case "$1" in
        -g|--group)
          if [ $# -lt 2 ] || [ -z "$2" ]; then
            usage >&2
            exit 2
          fi
          group="$2"
          shift 2
          ;;
        --group=*)
          group="''${1#--group=}"
          if [ -z "$group" ]; then
            usage >&2
            exit 2
          fi
          shift
          ;;
        -h|--help)
          usage
          exit 0
          ;;
        --)
          shift
          break
          ;;
        -*)
          usage >&2
          exit 2
          ;;
        *)
          break
          ;;
      esac
    done

    cmd="''${1:-status}"
    case "$cmd" in
      doctor)
        reject_group_flag doctor
        doctor
        ;;
      groups)
        reject_group_flag groups
        list_groups
        ;;
      refresh)
        reject_group_flag refresh
        refresh_providers
        ;;
      mreload)
        reject_group_flag mreload
        ${if isDarwin then ''
        exec sudo /bin/launchctl kickstart -k system/org.nixos.mihomo
        '' else ''
        exec sudo systemctl restart mihomo.service
        ''}
        ;;
      dpimod)
        reject_group_flag dpimod
        shift
        exec ssh -t r1 zapret2 "$@"
        ;;
      use)
        use_node "''${2:-}"
        ;;
      select)
        select_node "''${2:-}"
        ;;
      subscriptions)
        reject_group_flag subscriptions
        ensure_api
        subscription_row primary
        subscription_row quattro
        ;;
      subscription)
        reject_group_flag subscription
        if [ -n "''${2:-}" ]; then
          select_subscription "$2"
        else
          subscription_row "$(active_subscription)" | cut -f2
        fi
        ;;
      nodes)
        nodes
        ;;
      status)
        status
        ;;
      list)
        if [ -n "$group" ] && [ "$group" != "PROXY" ]; then
          printf 'group: %s\ncurrent: %s\n\n' "$(target_group)" "$(status)"
        else
          printf 'subscription: %s\ncurrent: %s\n\n' \
            "$(subscription_row "$(active_subscription)" | cut -f2)" "$(status)"
        fi
        nodes | while IFS=$'\t' read -r d n; do
          if [ "$d" = 0 ]; then
            printf '   --   %s\n' "$n"
          else
            printf '%5dms %s\n' "$d" "$n"
          fi
        done
        ;;
      ip)
        reject_group_flag ip
        ensure_api
        curl -fsS --max-time 15 https://cloudflare.com/cdn-cgi/trace \
          | sed -n 's/^ip=//p;s/^loc=/ /p' | tr -d '\n'
        echo
        ;;
      *)
        usage >&2
        exit 2
        ;;
    esac
  '';
  };
in
symlinkJoin {
  name = "vpn";
  paths = [ vpnBin ];
  postBuild = ''
    ln -s vpn "$out/bin/chimera"
  '';
  meta.mainProgram = "vpn";
}
