# Linux desktop packages (`nix-denay`)

Linux-only packages for host `nix-denay`. Reference: [docs/nix-denay.md](../../../docs/nix-denay.md).

- `overlay.nix` wires `strata.nix`, `openbot.nix`, and `discord` (`withTTS = false`, `disableUpdater: true`, `localModulesRoot`, pinned to `amdgpu` iGPU via Mesa/VAAPI/Vulkan/CUDA env vars so it never holds RTX 3070). Package inventory and services belong in `modules/system/applications.nix`.
- For `appimageTools.wrapType2`, use `finalAttrs.contents` in `extraInstallCommands` (never extract twice).
- Flatpak mounts its own `/nix/store` ([opendeck reference](../../../docs/reference/opendeck.md)).
