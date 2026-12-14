# osu!stable, OpenTabletDriver, and 240 Hz Frame Pacing (`nix-denay`)

Sources: `flake.nix`, `hosts/nix-denay/hardware-policy.nix`, `hosts/nix-denay/modules/system/{gaming,nix}.nix`.

## `osu!stable` packaging (`flake.nix`, `gaming.nix`, `nix.nix`)

- Provided by `inputs.nix-gaming.packages.x86_64-linux.osu-stable` (`github:fufexan/nix-gaming`, `nixpkgs.follows = "nixpkgs"`, binary cache `https://nix-gaming.cachix.org?priority=46` below `cache.nixos.org` and `cache.lantian.pub?priority=45`).
- Bundles `proton-osu-bin`, `umu-launcher`, `gamemode`, and `osu-mime` (`share/mime/packages/osu.xml` + `osu!` icons). Do not add a separate inline `osu.xml` in `gaming.nix` or `system-path` collides with `osu-mime`.
- `gaming.nix` overrides `osu-stable` with `preCommands` exporting NVIDIA PRIME offload (`__NV_PRIME_RENDER_OFFLOAD=1`, `__NV_PRIME_RENDER_OFFLOAD_PROVIDER=NVIDIA-G0`, `__GLX_VENDOR_LIBRARY_NAME=nvidia`, `__VK_LAYER_NV_optimus=NVIDIA_only`) so `osu!.exe` renders on RTX 3070 rather than the RDNA2 iGPU.
- Prefix lives at `~/.osu` (`~/.osu/drive_c/osu/osu!.exe`, completion marker `~/.osu/.tricks-installed`). First launch silently installs `gdiplus` (Win7 SP1), `dotnet48`, and `meiryo` via `winetricks -q`; transient DrKonqi crash popups from `mscorsvw.exe` (`wine-preloader` / `wine64-preloader`) during `.NET` setup are normal and non-fatal.
- **KDE Kickoff search quirk:** Kickoff parses `!` in `osu!stable` as a Web Search bang. Maintain a user override `~/.local/share/applications/osu-stable.desktop` (`Name=osu! stable`, `Exec=/run/current-system/sw/bin/osu-stable %U`, `Categories=Game;`, `Keywords=osu;osu!stable;osu-stable;stable;rhythm;`). After `nh os switch`, Kickoff may hold a stale deleted `ksycoca6` mmap until `systemctl --user restart plasma-plasmashell.service` (or next login).

## OpenTabletDriver (`Wacom CTL-472`) on KDE Plasma 6 Wayland

- `hardware-policy.nix` enables `hardware.opentabletdriver = { enable = true; daemon.enable = true; }` (blacklists kernel `wacom`, adds `056a` udev `uaccess` rule, enables user `opentabletdriver.service`). When playing `osu!lazer` with `opentabletdriver.service` active, disable lazer's built-in `Tablet` input handler to avoid double input.
- **Output mode invariant (`~/.config/OpenTabletDriver/settings.json`):**
  - Under KDE Plasma 6 Wayland + XWayland fullscreen Wine (`osu!stable`), `AbsoluteMode` virtual pointer input is ignored inside fullscreen osu!. Use **`OpenTabletDriver.Desktop.Output.LinuxArtistMode`** (`Artist Mode`).
  - Because KDE Plasma maps `0–100%` of the virtual artist tablet directly onto a single assigned monitor (`~/.config/kcminputrc`: `[Libinput][0][0][OpenTabletDriver Virtual Artist Tablet]` pinned to ASUS `DP-1` via System Settings → Drawing Tablet, `[Tablet] SyncWithMouse=false`), OTD's `AbsoluteModeSettings.Display` **must** cover the full combined Wayland desktop (`Width: 3000`, `Height: 1920`, `X: 1500`, `Y: 960` for `DP-1` 1920×1080 + vertical `HDMI-A-1` 1080×1920). Setting OTD's display box to a single monitor causes double scaling (`1920/3000 = 64%`) and clamps the cursor past mid-screen.
  - Active CTL-472 tablet area: `Width: 58.0`, `Height: 45.24`, `X: 75.0`, `Y: 24.0`, `Rotation: 0`, `EnableClipping: true`, `DisablePressure: true`, `DisableTilt: true`, `DisableRotation: true`, `TipButton: null`.

## 240 Hz & zero-tearing frame pacing

- **KWin Wayland (`~/.config/kwinrc`):** set `[Compositing] AllowTearing=false` (System Settings → Display Configuration → uncheck *Allow tearing in fullscreen windows*). `osu-stable` exports `vblank_mode=0`, which triggers KWin's default fullscreen tearing unless disabled; disabling `AllowTearing` restores tear-free Wayland mailbox compositing matching GNOME.
- **osu! config (`~/.osu/drive_c/osu/osu!.denay.cfg`):**
  - `RefreshRate = 240` and `OverrideRefreshRate = 1` (prevents 60 Hz fallback caused by the secondary 60 Hz LG TV).
  - `Fullscreen = 1`, `WidthFullscreen = 1920`, `HeightFullscreen = 1080`, `FrameSync = Unlimited`, `CustomFrameLimit = 240`, `Letterboxing = 1`.
  - `RawInput = 0`, `MouseSpeed = 1`, `AbsoluteToOsuWindow = 0`, `ConfineMouse = Fullscreen`.
