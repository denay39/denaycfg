# Shared Configuration

Imported across `nix`, `nixos-server`, and `ne`.

## Rebuild commands (`common/modules/nh.nix`)

Sets `NH_FLAKE=/etc/nixos`, enables flakes, and installs `nh` from root `nixpkgs`:
- `nix`: `nh os switch` (or `nh os boot` when EAC kernel/NVIDIA changes)
- `nixos-server`: `nh os switch`
- `ne`: `nh darwin switch` (`NH_DARWIN_FLAKE=/etc/nixos#ne` in `hosts/ne/default.nix`)

Pass `--no-update-lock-file` to prevent implicit pin updates, or `path:/etc/nixos` to include untracked files.

## Shell and editor (`common/modules/{shell,neovim,lazyvim,language-servers}.nix`)

- `common/modules/shell.nix` (all 3 hosts): portable CLI packages including `antigravity-cli` (`agy`; turn off **Enable Telemetry** in `/config` after sign-in since [Google stores it per account](https://antigravity.google/docs/settings/#data-collection-settings), not locally; `matugen`, `nerd-fonts.departure-mono`, and fontconfig omitted on headless `nixos-server`), `omp.nix`, Fish abbreviations/aliases (host-aware `ns`/`nb`/`nu`/`nc`, `pic` = `omp --continue`, `pir` = `omp --resume`, `ls` = `eza`, `cd` = `zoxide`, `har` = `agy --dangerously-skip-permissions`), `deploy-server` helper on `nix`/`ne`, `direnv` + `nix-direnv`, `fzf`, `starship` (plus session-local `larp [soviet|deep-space]` theme switcher), `btop`, `fastfetch`, `micro`. Optional local Fish hooks go in `~/.config/fish/user-config.fish`.
- `common/modules/ssh.nix` (`nix` and `ne`): enables Home Manager `services.ssh-agent`, global keepalives + `HashKnownHosts` + `ControlMaster` (`ControlPersist = "no"`), `SetEnv = { TERM = "xterm-256color"; }` on `r1`/`r2`, and `AddKeysToAgent`/`ForwardAgent` scoped to `nixos-server`.
- `common/modules/neovim.nix` + `lazyvim.nix` (`nix` and `ne` only): default `nvim` runs LazyVim (plugins/parsers pinned in Nix; Mason, `.lazy.lua`, `change_detection`, and `checker` disabled; plugin dir basename must match `pname`; keep `plenary.job` while `todo-comments.nvim` uses it); `common/dotfiles/lazyvim/colors/matugen.lua` live-reloads `matugen.json` via a debounced `fs_event` watcher; `NVIM_APPNAME=nvim nvim` selects the plugin-free profile.
- `common/modules/language-servers.nix`: shared LSPs scoped to languages in this repo (`nixd` evaluates `nixcfgPath` system + host Home Manager options; `qmlls` on `nix` only; Darwin uses `rust-analyzer-unwrapped` with mutable Nix-managed `rustup`).
- `common/pkgs/filen.nix`: hash-pinned official Rust Filen CLI (`x86_64-unknown-linux-musl`, `aarch64-apple-darwin`, `--skip-update`). Sync services run with `--no-input` and `nixcfg-sync-pairs.json`, fail on missing roots, write `.filenignore`, and move local deletes to `.filen-sync-trash`.
- `common/pkgs/tg-ws-proxy.nix`: headless `Flowseal/tg-ws-proxy` (`httpx`, `h2`, MIT license via PEP 639, tray deps stripped, version parsed from `proxy/__init__.py`).

## CI and automated updates (`.github/`, `renovate.json`)

- `.github/workflows/ci.yml` (read-only permissions, pinned Action SHAs) evaluates all 3 host `toplevel.drvPath`s (`nix`, `nixos-server`, `ne`) and builds `checks.x86_64-linux.*` (`install`, `recover-mount`, `secureboot-setup`, `filen`, `mihomo-config`, `mihomo-template`, `vpn`, `yubikey-tool`, `tg-ws-proxy`, `waydroid-pinch`, `strata`, `openbot-asar`, `vault-sync`) on pushes to `main` and PRs.
- `renovate.json` runs daily (`* 0-5 * * *`, `automerge = false`) for `nix` (`flake.lock`, including `google-sans-rounded` and `mignon-icon-theme`), grouped `cargo` crates (`mihomo-config`, `secureboot-setup`, 7-day cooldown), and grouped `github-actions` (pinned SHAs, 7-day cooldown).
- `.github/workflows/update-pkgs.yml` + `.github/scripts/update-pkgs.py` run daily to open/update one PR (`chore/update-packages`, manual merge) for `filen`, `strata`, and coupled `openbot` (verifying `openbot-asar` builds with `disable-analytics.mjs` while keeping `seccomp.json` manual and posting any upstream diff in the PR body).

## OMP (`common/modules/omp.nix`, `.omp/`)

- Installs a shared `omp` launcher backed by Nix-managed Bun (`bun x --bun --package @oh-my-pi/pi-coding-agent@latest omp --config .omp/config.yml`) on all three hosts; `programs.fish.shellInit` prepends it ahead of Brew and `~/.bun/bin`. Settings, credentials, and sessions live in `~/.omp`.
- Project `.omp/config.yml` enables LSP diagnostics on edit/write, `astGrep`, `bash.gitGuard`, disables `worktree.clone`, `dev.autoqa`, and `telemetry.otlpExportEnabled`. Project `.omp/commands/` provides `/nixcfg-plan`, `/nixcfg-review`, and `/finish`.
- Deploys user-level files under `~/.omp/agent/`:
  - `rules/nixcfg-host.md` (`alwaysApply: true`): configured host, platform, primary user, configuration model, and desktop.
  - `rules/efficient-development.md` (`alwaysApply: true`, from `common/dotfiles/omp/rules/efficient-development.md`).
  - `rules/adhd.md` (`alwaysApply: true`, from `common/dotfiles/omp/rules/adhd.md`, adapted from `ayghri/i-have-adhd` [MIT]).
  - `AGENTS.md`: requires calling `system_load` before resource-heavy work.
  - `extensions/`:
    - `nixcfg-execution.js` (`before_agent_start`): SSH/container detection, CPU model/core count, total RAM.
    - `larp.js` (`/larp` command): cosmetic session model label picker (`Mythos 5.5`, `Selkie 1.6`, `Ivrie 1.6`, or restore).
    - `public-ip.js` (`tool_call` on `bash`): blocks literal `curl`/`wget`/DNS IP lookups including common command wrappers, `vpn ip`, and mutating `vpn` subcommands (`refresh`/`use`/`select`/`subscription <arg>`) while allowing read-only `vpn [-g <group>] status|list|nodes|groups|doctor`.
    - `system-load.js` (`system_load` tool): CPU, memory, GPU (`ioreg` on Darwin / `nvidia-smi` on Linux), and largest processes (`ps`).
    - `doc-check.js` (`session_stop`): scoped to `nixcfg` checkouts; continues on broken doc links/anchors or deleted-path references, and issues a one-shot doc freshness check when a turn modifies code/config without touching docs.
  - `skills/` (`recursive = true`): pinned `flake = false` input `mattpocock-skills`, with upstream license under `~/.omp/agent/licenses/mattpocock-skills-LICENSE`.
  - `lsp.json`: generated from `common/modules/language-servers.nix` with duplicate servers (`nil`, `pyright`, `pylsp`, `ty`, `typescript-native`) disabled.

## Discord

- Linux (`hosts/nix/modules/system/applications.nix`, `hosts/nix/pkgs/overlay.nix`) and macOS (`hosts/ne/modules/home/discord.nix`) install vanilla Nixpkgs Discord with `disableUpdater: true`.
- macOS additionally sets `standaloneModules: true`, moves `share/discord/modules` to `Resources/standalone_modules`, and links `bin/Discord` so Finder and terminal launches use the same pinned modules without runtime staging (avoids `Cannot find module 'discord_desktop_core'`). Profile stays app-owned.

## Spotify and Spicetify (`common/modules/spotify.nix`)

- `spicetify-nix` patches Spotify at build time with a color-only Wallpaper theme (no add-ons/custom JS/CSS beyond palette variables; native RTL kept; build checks verify single module loader + matching stylesheet classes).
- Both hosts render `common/dotfiles/matugen/templates/spotify-palette.css` into writable `~/.config/spicetify/colors.css` (seeded if absent). Linux links it in the package; Darwin links it post-`copyApps` in `hosts/ne/modules/home/spotify.nix`.
