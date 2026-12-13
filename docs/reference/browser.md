# Browser Reference

Sources: `common/lib/chrome-policies.nix`, `hosts/nix/modules/system/applications.nix` (`programs.chromium`), `hosts/nix/modules/home/applications.nix`, `hosts/ne/home.nix`, `hosts/ne/modules/system/preferences.nix`, `common/modules/chrome-profile.nix`.

## Policy ownership and macOS vs Linux split

- Both `nix` and `ne` install `pkgs.google-chrome` and share mandatory Chrome policies + uBlock Origin Lite managed rulesets from `common/lib/chrome-policies.nix`. On `nix`, `programs.chromium` writes managed JSON to `/etc/opt/chrome/policies/managed/` (`3rdparty.extensions.<id>`). On `ne`, `/etc/nixcfg-chrome-default.mobileconfig` enforces those same mandatory policies (`com.google.Chrome` + `DefaultBrowserSettingEnabled`) and uBOL managed storage (`com.google.Chrome.extensions.<id>`), while `preferences.nix` keeps recommended user defaults as fallback. Verify via `chrome://policy`.
- Shared mandatory policies:
  - `AutofillSettings` blocks payment methods while leaving `AutofillAddressEnabled` off (keeping general form autocomplete).
  - `SavingBrowserHistoryDisabled` (also disables tab sync).
  - `RemoteDebuggingAllowed = false` (applies even to disposable profiles).
  - `DefaultWebBluetoothGuardSetting = 2`, plus `WebHidAskForUrls` exceptions for `https://wootility.io` and `https://control.openmouse.app` (`Default{WebHid,WebUsb,Serial}GuardSetting` cannot be recommended in Chromium, so they stay out of mandatory policies and rely on the user-changeable `chrome-profile.nix` seed).
  - `ExtensionSettings."*"` blocks all extensions except uBlock Origin Lite (`ddkjiahejlhfcafbddmgiahcphecmpfh`, `normal_installed` + managed storage `defaultFiltering = "complete"`, `annoyances-*`, `rus-0`, `rus-1`) and Bitwarden (`nngceckbapebfimnlniiiahkandclblb`, `allowed`). On macOS, the profile seed also drops `External Extensions/<id>.json` for first-run bootstrap before profile installation.
  - `NewTabPageLocation` serves a Nix-store solid-black HTML page.

## Profile seed (`common/modules/chrome-profile.nix`)

- Copies `Default` profile + `Local State` atomically (`<dir>.nix-seed` → rename) **only when the Chrome data directory does not exist** (`~/.config/google-chrome` on Linux, `~/Library/Application Support/Google/Chrome` on macOS). Never modifies existing profiles or seeds Widevine.
- Notable seeded keys (all user-changeable in Settings except `history.saving_disabled`, which has no UI toggle):
  - `ntp.shortcust_visible` (Chrome's intentional typo), `in_product_help.ntp_promos.disabled`, `vertical_tabs.enabled`, `https_only_mode_enabled = true`, `safebrowsing.enabled = false`, `profile.cookie_controls_mode = 1`, `webrtc.ip_handling_policy = "default_public_interface_only"`.
  - `browser.enabled_labs_experiments` in `Local State` enables `strict-origin-isolation` and `origin-keyed-processes-by-default` (verify in `chrome://version`). DNS over HTTPS stays default (desktop uses Mihomo).

## Window/launcher behavior

- `StartupWMClass` maps running-window icons; `Icon=` maps launcher icons. Measure the actual window class before editing.
- Chrome and GTK `GApplication` apps are single-instance (a second bare launch hands off to the running instance and exits immediately; use `--new-window` when binding a spawn key). Use disposable `--user-data-dir` for previews.
