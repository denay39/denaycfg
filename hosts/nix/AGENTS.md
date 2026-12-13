# Desktop host `nix`

Machine-specific `x86_64-linux` desktop (Ryzen 9 9950X3D, RTX 3090, MSI X870 Gaming Plus WiFi, user `ri`). References: [docs/nix.md](../../docs/nix.md), [docs/nix-security.md](../../docs/nix-security.md), [docs/nix-networking.md](../../docs/nix-networking.md).

## Ownership

- `default.nix` + `home.nix` — explicit system/Home Manager imports.
- `{hardware,boot,hardware-policy,storage,lighting}.nix` — machine-specific disks, boot, CPU, storage, RGB (never regenerate/generalize).
- `modules/system/` — Linux services, networking, security, gaming, applications, anticheat.
- Subtree rules: [modules/home/AGENTS.md](modules/home/AGENTS.md) · [dotfiles/ricing/AGENTS.md](dotfiles/ricing/AGENTS.md) · [pkgs/AGENTS.md](pkgs/AGENTS.md) · [common/AGENTS.md](../../common/AGENTS.md).

## Boot, Secure Boot, and auth ([docs/nix-security.md](../../docs/nix-security.md))

- Keep exactly one `cryptroot` LUKS mapping (backs `/persist`, tmpfs `/` via `impermanence.nix`); preserve USB/HID, passphrase slots, and password fallback; never add `headless`.
- `sudo`, `sudo-i`, and `greetd` (`pam://nix`, backing file `/persist/etc/u2f-mappings`) require `sufficient` `pam_u2f` with integer `=0` args (Nix omits boolean `false`) plus password/account/session checks; never use global U2F, `NOPASSWD`, `nouserok`, or `alwaysok`. Keep `greetd`'s explicit rule before `login` (`useDefaultRules = false`) and never restart `greetd` to test login.
- Desktop boots CachyOS-signed `linux-cachyos-eac` + signed `systemd-boot` via `nix-cachyos-kernel`'s `cachyos-eac` module (`modules/system/anticheat.nix`, pinned overlay without `follows`, inheriting `pkgs.linuxPackages.cpupower` and pinning `boot.initrd.systemd.package = pkgs.systemd` so initrd `dlopen` libs match host `pkgs`). Never `sbctl`-sign, patch, rebuild, or UKI-wrap them, and never enable unsigned out-of-tree modules (`v4l2loopback`). Stage kernel/NVIDIA changes with `nh os boot`.

## System and networking ([docs/reference/services-performance.md](../../docs/reference/services-performance.md))

- Keep login1 + PC/SC polkit grants narrowly scoped to `ri` and enumerated action IDs (UWSM runs outside logind session).
- Preserve XFS store durability (`fsync-store-paths = true`, `auto-optimise-store = false`).
- Keep `amd_x3d_mode=cache`, `amd_pstate=active` + `powersave` governor + `performance` EPP, default `libc` allocator, and no `sched_ext`.
- Prefer `systemd.packages` + explicit `wantedBy`; keep slow oneshots (`flatpak-bootstrap`) on bounded timers outside `default.target`, never hiding failures with `|| true`.
- For Mihomo changes, read [docs/reference/mihomo.md](../../docs/reference/mihomo.md).
