# Linux desktop packages (`nix-denay`)

Linux-only packages for host `nix-denay`. Reference: [docs/nix-denay.md](../../../docs/nix-denay.md).

- `overlay.nix` wires `tg-ws-proxy`, `strata.nix`, `openbot.nix`, and `discord` (`disableUpdater: true` + `localModulesRoot`). Package inventory and services belong in `modules/system/applications.nix`.
- For `appimageTools.wrapType2`, use `finalAttrs.contents` in `extraInstallCommands` (never extract twice).
- Flatpak mounts its own `/nix/store` ([opendeck reference](../../../docs/reference/opendeck.md)).
