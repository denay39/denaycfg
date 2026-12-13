# Shared Configuration

Reusable modules, packages, and CI automation backing `nix-denay`.

## Rebuild commands (`common/modules/nh.nix`)

Sets `NH_FLAKE=/etc/nixos`, enables flakes, and installs `nh` from root `nixpkgs`:
- `nh os switch` (`ns`) — switch running desktop configuration
- `nh os boot` (`nb`) — stage kernel/NVIDIA updates for next boot

Pass `--no-update-lock-file` to prevent implicit pin updates, or `path:/etc/nixos` to include untracked files.

## Shell, SSH, and shared packages (`common/modules/`, `common/pkgs/`)

- `common/modules/shell.nix`: portable CLI packages including `antigravity-cli` (`agy`; disable **Enable Telemetry** in `/config` after sign-in since [Google stores it per account](https://antigravity.google/docs/settings/#data-collection-settings), not locally), Fish abbreviations/aliases (`ns`/`nb`/`nu`/`nc`, `ls` = `eza`, `cd` = `zoxide`, `har` = `agy --dangerously-skip-permissions`), `direnv` + `nix-direnv`, `fzf`, `starship` (plus session-local `larp [soviet|deep-space]` prompt theme switcher), `btop`, `fastfetch`, `micro` (`EDITOR`/`VISUAL`). Optional local Fish hooks go in `~/.config/fish/user-config.fish`.
- `common/modules/ssh.nix`: enables Home Manager `services.ssh-agent`, global keepalives + `HashKnownHosts` + `ControlMaster` (`ControlPersist = "no"`), and enforces `0700` on `~/.ssh`.
- `common/pkgs/filen.nix`: hash-pinned official Rust Filen CLI (`--skip-update`).
- `common/pkgs/tg-ws-proxy.nix`: headless `Flowseal/tg-ws-proxy` (`httpx`, `h2`, MIT license via PEP 639, tray deps stripped, version parsed from `proxy/__init__.py`).
- `common/pkgs/openbot/`: pinned OpenBot desktop release metadata and `disable-analytics.mjs` patch consumed by `hosts/nix-denay/pkgs/openbot.nix`.
- `hosts/nix-denay/pkgs/overlay.nix`: patches Nixpkgs `discord` with `disableUpdater: true` and `localModulesRoot`.

## CI and automated updates (`.github/`, `renovate.json`)

- `.github/workflows/ci.yml` (read-only permissions, pinned Action SHAs) evaluates `nixosConfigurations.nix-denay.config.system.build.toplevel.drvPath` and builds `checks.x86_64-linux.{install,recover-mount,secureboot-setup,filen,yubikey-tool,tg-ws-proxy,strata,openbot}` on pushes to `main` and PRs.
- `renovate.json` runs daily (`* 0-5 * * *`, `automerge = false`) for `nix` (`flake.lock`) and grouped `github-actions` (pinned SHAs, 7-day cooldown).
- `.github/workflows/update-pkgs.yml` + `.github/scripts/update-pkgs.py` run daily to open/update one PR (`chore/update-packages`, manual merge) for `filen`, `strata`, and `openbot` (building `.#checks.x86_64-linux.{filen,strata,openbot}` so `disable-analytics.mjs` is verified on every OpenBot release).
