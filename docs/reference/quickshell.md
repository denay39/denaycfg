# Quickshell and Launcher Reference

Sources: `hosts/nix/dotfiles/ricing/quickshell/`, `hosts/nix/modules/home/{quickshell,desktop-tools}.nix`, `hosts/nix/pkgs/ricing/mignon-icon-theme.nix`.

## Deployment, IPC, and API boundaries

- `quickshell.nix` deploys QML + bundled licenses to the Nix store with the same store path in `Unit.X-Restart-Triggers`, runs config `expressive` at native compositor scale, and puts `/run/wrappers/bin` first on `PATH` (so launched tools like `sudo waydroid-nvidia-setup` and `nh` resolve setuid wrappers before `/run/current-system/sw/bin`) alongside `desktop-apps.py` + `foot.desktop` XDG terminal.
- `GlobalShortcut` delivers launcher (bare Meta release), Settings (Meta+Alt release), Sound, VPN, and emoji shortcuts; `desktop` IPC exposes `toggle`, `wallpaper`, `close`, `dismissAll`, `dnd`, `hide`, `reveal`, `status` (never name an IPC method `show` — CLI reserves it). Always pass external args as argv arrays, never interpolated shell strings.
- Inspect pinned `.qmltypes` rather than older upstream examples:
  - `workspace.activate()` works with Lua Hyprland; `Hyprland.dispatch()` requires `hl.dsp.*`.
  - Occupied workspaces filter `workspace.toplevels.values`; special workspace selection reads `lastIpcObject.specialWorkspace` refreshed on `activespecial`/`activespecialv2` (icons keyed by name, not ID).
  - Guard null pointers on transient workspace/monitor/audio/service objects; wait for `node.ready` on `PwObjectTracker` (volume is a fraction, not percentage).
  - Tray menus (`TrayMenu.qml` + `QsMenuOpener`): use `Popup.Window` (not rail-clipped `Popup.Item`); detach loader-owned entries with `takeItem`/`takeMenu`, never `removeItem`/`removeMenu`.
  - Notifications: set `tracked = true`, hold history/images with `RetainableLock`, treat D-Bus timeouts as ms (ignoring misleading upstream header comment); identical payloads emit no update signal. `NotificationPanel.Card` stays borderless except on critical urgency, clips app icons and previews with direct `ClippingRectangle` items carrying explicit `Layout.preferredWidth`/`Layout.preferredHeight` (avoiding `Loader` `0×0` layout lock on async image decodes; `64×64` right-side thumbnail on toasts, full-width banner in inbox, bare `/` paths normalized to `file://`), pauses toast expiration on pointer hover (`entry.setHeld`), and escapes body HTML before restoring only safe inline `<b>`/`<i>`/`<u>` tags for `Text.StyledText`.
  - QML JS lacks `flatMap` and object spread. A Quickshell `Process` that fails to start becomes stopped without emitting `exited`.
  - **Quickshell 0.3.2 `ScriptModel` crash**: launcher grid must use a plain array model because score-reordering moves crash `ScriptModel`'s delegate model; keep `ScriptModel` only for order-preserving lists (workspaces, notifications).
  - **Qt 6.12 fractional-scale `updatePixelRatioHelper` crash**: never bind `layer.enabled` to `Image.status` (or `visible` derived from it) on `MultiEffect` wrappers; DPR updates reload `Image` synchronously mid-walk and toggling `layer.enabled` frees the layer item underneath `QQuickWindow::physicalDpiChanged()`, segfaulting. Keep `layer.enabled: true` constant and toggle `visible` only.

## Focus, motion, and shared controls

- Rail reserves 72 scaled Qt logical pixels as three floating `56 px` (`radius: 28`) capsules with concentric `48×48` circular buttons: workspaces at top, solo clock centered, and an `OutCubic`-expanding system tray drawer (`trayCapsule` wrapping viewport + toggle) + notifications + single Control Center (`control`, accepting `sound`/`microphone`/`network`/`bluetooth` aliases to select its Audio/Internet/Bluetooth tabs) at bottom. The Control Center button runs a sequential, category-coalesced event morph queue (mic/output mute, Bluetooth connect/disconnect/toggle, network state) so concurrent events never overlap; clicking during an active event jumps straight to its tab. Popovers use top/left anchors, on-demand layer keyboard focus, and `HyprlandFocusGrab` (exclusive layer focus breaks outside-click dismissal); `ControlCenter` exposes unclamped `implicitHeight` so `shell.qml` owns the `screenHeight - 24` viewport clamp without clipping Audio + MPRIS cards, docks its Audio/Internet/Bluetooth segmented tabs at the bottom so they stay spatially fixed against the bottom-anchored sheet, and exposes per-tab external settings via the header sliders action.
- Hyprland alone animates `expressive-panel` (`popin 96%` + fade); `QS_REDUCED_MOTION=1` selects `expressive-panel-static`. Keep content rendered while hiding so closing snapshots don't blank.
- Use Basic style + `visualFocus` for keyboard-only focus rings (`focusReason` on `TextField`, which lacks `visualFocus`). Keep `Qt.StrongFocus`, Tab/Backtab, 48 px targets, accessible action labels, and reduced motion.
- `ExpressiveSlider.qml`: single `NumberAnimation` on displayed position + passive `PointHandler`; keep handle geometry fixed. Control Center's switch thumb geometry is adapted from [QmlMaterial `Switch.qml`](https://github.com/hypengw/QmlMaterial/blob/main/qml/control/Switch.qml) (MIT, `LICENSE.QmlMaterial`), and `WifiSignalIcon` splits Boxicons' `boxicons-wifi-filled.svg` paths into four signal-strength arcs (MIT, `LICENSE.Boxicons`). Keep the Wi-Fi header `PanelSwitch` (`wifiSwitch`) directly instantiated rather than inside a `Loader` so `wifiJoin`'s Cancel handler can restore keyboard focus to it.
- `Theme.qml`: `FileView` reloads writable `quickshell/colors.json` (never store-symlinked), morphing roles over 220 ms (`Behavior on color` disabled while `Theme.morphing`; `ExpressiveButton` shares `Theme.popScale` squeeze except first load / identical reload / `QS_REDUCED_MOTION=1`). Colour properties use `textOn*` (avoiding QML `on*` signal syntax); font family is `Google Sans Flex` with `Bold Rounded` for emphasis.
- `Launcher.qml` `GridView` smooth-scrolls discrete wheel events via a blocking `WheelHandler` + `OutCubic` `NumberAnimation` on `contentY` (disabled under `Theme.reducedMotion`, cancelled on scrollbar drag, keyboard navigation, and view reset). Keep the default OpenGL RHI backend on `nix`: Qt 6.12 + NVIDIA 620 already runs the `threaded` scene graph render loop with `<=4 ms` frames on OpenGL, whereas `QSG_RHI_BACKEND=vulkan` gave no throughput advantage and hit a `103 ms` frame spike during thumbnail scrolling.

## Launcher, GIO bridge, and desktop tools

- `desktop-apps.py` builds the GIO visibility snapshot at shell start and refreshes on desktop-entry changes (Quickshell 0.3.2 lacks full desktop visibility/exec support). Tool entries use `OnlyShowIn=X-DesktopTools;` without altering session desktop identity. Mode, exact desktop ID, and optional action ID pass as argv and are revalidated at launch.
- `UtilityPicker.qml` + `UtilityData.js` render VPN (`vpn select` with exact live TSV name, never regex `vpn use`; `vpn refresh`; and `vpn-edit-config` validating `common/dotfiles/mihomo.yaml` with `mihomo-config --check` + `mihomo -t` on save), night-light (`hyprctl hyprsunset`, requiring exit 0 + `ok`), power (`systemctl poweroff`/`reboot`), and pinned Unicode emoji (`wl-copy`).
- Wallpaper gallery (`wpp`/`awpp` → `desktop wallpaper MODE DIRECTORY`): 4 bounded thumbnail workers decode visible rows before prefetch (prefetch writes files only, not Qt `Image` items, to respect Qt's LIFO loader); revision guards drop stale completions; applies serialize one at a time.
- `desktop-tools.nix` defines held-Foot maintenance entries (`nh os switch ... --no-update-lock-file`, `nh os boot ... --update`, `nh clean all --keep 5 --keep-since 14d --ask`, `sudo waydroid-nvidia-setup`); `terminalEntry` takes trusted Exec fragments only. `mignon-icon-theme.nix` strips broken upstream aliases to preserve icon fallback.

## Native crash workaround (inactive)

Active package uses stock cached Nixpkgs Quickshell. If Hyprland IPC crashes (`delete requestSocket` during `readyRead` → freed sender in `channelReadyRead`), re-enable in `hosts/nix/pkgs/overlay.nix`:

```nix
quickshell = prev.quickshell.overrideAttrs (old: {
  postPatch = (old.postPatch or "") + ''
    substituteInPlace src/wayland/hyprland/ipc/connection.cpp \
      --replace-fail 'delete requestSocket;' 'requestSocket->deleteLater();'
  '';
});
```

## Preview isolation

Only one notification daemon may own the session bus. Previews require a nested Hyprland compositor + private D-Bus session. Because nested Hyprland can overwrite the live user-manager and D-Bus activation environment (`WAYLAND_DISPLAY`, `DISPLAY`, `HYPRLAND_INSTANCE_SIGNATURE`, cursor vars), snapshot those variables (including unset state) outside the checkout before starting and always restore them on exit/failure.
