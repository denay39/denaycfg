# Linux desktop Home Manager (`nix-denay`)

Owns host `nix-denay` user integrations for `denay`. References: [docs/nix-denay.md](../../../../docs/nix-denay.md) · [common/AGENTS.md](../../../../common/AGENTS.md).

## Application state

- `applications.nix` owns MIME defaults (`brave-origin.desktop`, `mpv.desktop`, `osu!.desktop`), absent-only osu!/Audacity seeds, `mpris-proxy`, `notify-failure@`, `trash-empty`, `session-health-check` (alerts on failed `btrfs-scrub@*` and `sbctl-cert-expiry-check`), and passive `fwupd-check`.
- Keep app-owned writable configs (`osu!` `game.ini`/`input.json`, `Audacity4.ini`) absent-only, never store symlinks; never seed `framework.ini`, `client.realm`, cookies, or credentials.
- Keep OpenDeck profile JSON GUI-owned and preserve its `opendeck-discord-ipc` socket-proxy grant ([opendeck reference](../../../../docs/reference/opendeck.md)).

## Display initialization

- `monitors.nix` runs one-time first-login `kde-display-init` via `kscreen-doctor` (gated on `~/.local/state/nixcfg/display-initialized`) to configure DP main (`1920x1080@240`, scale `1`, primary) and HDMI LG TV (`1920x1080@60`/preferred, scale `1`), leaving subsequent display adjustments user-owned in KDE System Settings.
