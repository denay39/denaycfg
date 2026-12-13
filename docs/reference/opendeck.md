# OpenDeck (Stream Deck MK.2) Reference

Sources: `hosts/nix-denay/modules/system/flatpak.nix`, `hosts/nix-denay/modules/home/applications.nix`.

## Flatpak sandbox and Discord IPC relay

- `flatpak.nix` installs `me.amankhanna.opendeck` with `shared=network` and `org.freedesktop.Flatpak=talk` (Run Command auto-wraps host commands in `flatpak-spawn --host`).
- A direct file grant like `xdg-run/discord-ipc-0` pins one socket inode at sandbox start and breaks across Discord restarts (and the plugin's IPC crate checks candidate paths in hash-set order without fallback).
- Instead, the `opendeck` unit revokes the file grant, grants directory `xdg-run/app/com.discordapp.Discord`, and runs socket-activated `opendeck-discord-ipc` (`systemd-socket-proxyd` → `$XDG_RUNTIME_DIR/discord-ipc-0`). Stopping/restarting the listener stops the proxy cleanly across activation. Sober gets both the relay dir and `xdg-run/discord-ipc-0` (its Rich Presence prompt checks the direct path).
- Inspect sandbox visibility via `flatpak run --command=sh me.amankhanna.opendeck` + `ls "$XDG_RUNTIME_DIR/app/com.discordapp.Discord"`, or verify socket inodes with `readlink /proc/<pid>/fd/*` + `ss -x -a -p`. Reload sandbox grants with `systemctl --user restart opendeck`.

## Profiles and native plugins

- **Profile JSON (`profiles/<serial>/Default.json`) is GUI-owned**: hand-written entries are silently reset to 15-null on startup because upstream omits the on-disk `DiskActionInstance` schema. Two unlisted built-in actions exist: `opendeck.multiaction` and `opendeck.toggleaction`.
- Flatpak mounts its own minimal `/nix/store`, NOT the host store: native plugins running inside the sandbox must be static or self-contained (Run Command executes on the host via `flatpak-spawn --host`, which is a host action).
