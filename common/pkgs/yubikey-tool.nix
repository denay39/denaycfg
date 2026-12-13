{ writeShellApplication, pam_u2f, yubikey-manager, coreutils, gnugrep
, hostName ? "nix-denay"
, userName ? "denay"
, u2fFile ? "/etc/u2f-mappings"
}:

writeShellApplication {
  name = "yubikey-tool";
  runtimeInputs = [ pam_u2f yubikey-manager coreutils gnugrep ];
  text = ''
    host_name=${builtins.toJSON hostName}
    user_name=${builtins.toJSON userName}
    u2f_file=${builtins.toJSON u2fFile}
    cleanup_tmp=""
    trap 'if [ -n "$cleanup_tmp" ]; then rm -f -- "$cleanup_tmp"; fi' EXIT

    usage() {
      printf '%s\n' "usage: yubikey-tool [status|add-sudo]"
    }

    fail() {
      printf 'ERROR: %s\n' "$*" >&2
      exit 1
    }

    require_root() {
      if (( EUID != 0 )); then
        fail "Run with sudo: sudo yubikey-tool $1"
      fi
    }

    require_tty() {
      if [[ ! -t 0 || ! -t 1 ]]; then
        fail "Interactive terminal required."
      fi
    }

    approve() {
      local answer
      while :; do
        printf '%s [y/N]: ' "$1"
        IFS= read -r answer || fail "Input closed; cancelled."
        case "$answer" in
          y|Y|yes|YES) return 0 ;;
          ""|n|N|no|NO) return 1 ;;
          *) printf 'Enter y or n.\n' ;;
        esac
      done
    }

    show_status() {
      require_root status
      local yk perms creds line

      printf 'Host: %s (user: %s)\n' "$host_name" "$user_name"
      printf 'PAM U2F mapping file: %s\n\n' "$u2f_file"

      yk=$(ykman list 2>/dev/null || true)
      if [ -n "$yk" ]; then
        printf 'Connected YubiKeys:\n%s\n\n' "$yk"
      else
        printf 'Connected YubiKeys: none\n\n'
      fi

      if [[ -L $u2f_file ]]; then
        printf '[FAIL] U2F mapping target is a symlink: %s\n' "$u2f_file"
      elif [[ ! -f $u2f_file ]]; then
        printf '[FAIL] U2F mapping file missing: %s\n' "$u2f_file"
      else
        perms=$(stat -c '%U:%G %a' "$u2f_file")
        if [ "$perms" = "root:root 600" ]; then
          printf '[OK]   U2F mapping permissions: %s\n' "$perms"
        else
          printf '[FAIL] U2F mapping permissions: %s (expected root:root 600)\n' "$perms"
        fi
        line=$(grep -E "^''${user_name}:" "$u2f_file" || true)
        if [ -z "$line" ]; then
          printf '[FAIL] U2F credentials for %s: none\n' "$user_name"
        else
          creds=$(printf '%s' "$line" | tr -cd ':' | wc -c)
          if (( creds >= 2 )); then
            printf '[OK]   U2F credentials for %s: %s (backup key enrolled)\n' "$user_name" "$creds"
          else
            printf '[WARN] U2F credentials for %s: %s (no backup key enrolled)\n' "$user_name" "$creds"
          fi
        fi
      fi
    }

    add_sudo() {
      require_root add-sudo
      require_tty
      [[ ! -L $u2f_file ]] || fail "Refusing to modify symlink: $u2f_file"

      local parent existing_line="" entry handle tmp owner line_count line
      parent=$(dirname "$u2f_file")
      [[ -d $parent ]] || fail "Parent directory does not exist: $parent"

      if [[ -e $u2f_file ]]; then
        [[ -f $u2f_file && -r $u2f_file && -s $u2f_file ]] ||
          fail "Existing $u2f_file is unreadable, empty, or not a regular file; inspect manually."
        owner=$(stat -c '%u' "$u2f_file")
        [[ $owner == 0 ]] || fail "Existing $u2f_file is not owned by root; inspect manually."
        line_count=$(grep -c -E "^''${user_name}:" "$u2f_file" || true)
        if (( line_count > 1 )); then
          fail "Multiple $user_name lines in $u2f_file; merge manually."
        elif (( line_count == 1 )); then
          existing_line=$(grep -E "^''${user_name}:" "$u2f_file")
          [[ $existing_line =~ ^''${user_name}:[^:]+,[^:]+ ]] ||
            fail "Existing $user_name line in $u2f_file is malformed; refusing to overwrite."
        fi
      fi

      printf 'Connect ONLY the YubiKey to enroll for sudo on %s (%s).\n' "$host_name" "$u2f_file"
      approve "Proceed with pamu2fcfg enrollment (preserving all existing credentials)?" || exit 0

      umask 077
      if [ -n "$existing_line" ]; then
        printf 'Touch the YubiKey when it blinks...\n'
        entry=$(pamu2fcfg -n --origin="pam://$host_name" --appid="pam://$host_name")
        entry=''${entry%$'\n'}
        [[ $entry == :*,* && $entry != *$'\n'* ]] || fail "Unexpected pamu2fcfg -n output."
        handle=''${entry#:}
        handle=''${handle%%,*}
        if grep -qF -- ":$handle," <<< "$existing_line"; then
          fail "This credential handle is already registered in $u2f_file."
        fi
      else
        printf 'Touch the YubiKey when it blinks...\n'
        entry=$(pamu2fcfg --username="$user_name" --origin="pam://$host_name" --appid="pam://$host_name")
        entry=''${entry%$'\n'}
        [[ $entry == "''${user_name}:"*,* && $entry != *$'\n'* ]] || fail "Unexpected pamu2fcfg output."
      fi

      tmp=$(mktemp "$parent/.u2f-mappings.XXXXXX")
      cleanup_tmp=$tmp
      if [[ -f $u2f_file ]]; then
        if [ -n "$existing_line" ]; then
          while IFS= read -r line || [ -n "$line" ]; do
            if [[ $line == "''${user_name}:"* ]]; then
              printf '%s%s\n' "$line" "$entry"
            else
              printf '%s\n' "$line"
            fi
          done < "$u2f_file" > "$tmp"
        else
          cat "$u2f_file" > "$tmp"
          printf '%s\n' "$entry" >> "$tmp"
        fi
      else
        printf '%s\n' "$entry" > "$tmp"
      fi

      chown root:root "$tmp"
      chmod 0600 "$tmp"
      sync "$tmp"
      mv -f -- "$tmp" "$u2f_file"
      cleanup_tmp=""
      sync "$parent"
      printf 'Updated %s atomically (root:root 0600).\nTest in a separate terminal with: sudo -k && sudo true\n' "$u2f_file"
    }

    case "''${1:-status}" in
      status)   show_status ;;
      add-sudo) add_sudo ;;
      -h|--help) usage ;;
      *) usage >&2; exit 2 ;;
    esac
  '';
}
