# Shared configuration

Shared modules, packages, and dotfiles imported by `nix-denay`. Reference: [docs/shared.md](../docs/shared.md).

## Ownership

- `common/modules/nh.nix` — system-level `nh`, `NH_FLAKE=/etc/nixos`, flakes.
- `common/modules/shell.nix` — portable CLI packages (including `antigravity-cli`), Fish/Starship/zoxide/fzf/direnv, `micro`, `btop`, `fastfetch`, and session-local `larp` prompt themes.
- `common/modules/ssh.nix` — Home Manager `services.ssh-agent`, global SSH keepalives/`HashKnownHosts`/`ControlMaster`, and `~/.ssh` permissions enforcement.
- `common/modules/nixos-networking.nix` — IPv6 disable, NetworkManager (without `NetworkManager-wait-online`), and Avahi mDNS.
- `common/modules/nixos-yubikey.nix` — YubiKey udev rules (`69-yubikey.rules`), `pcscd`, `denay`-scoped PC/SC polkit rules, `sudo-rs` (`wheelNeedsPassword = true`), `pam_u2f` (`pam://nix-denay`, `/etc/u2f-mappings`) on `sudo`/`sudo-i`, and `yubikey-tool`.
- `common/pkgs/` — `filen.nix`, `tg-ws-proxy.nix`, `yubikey-tool.nix`, and `openbot/` (`disable-analytics.mjs` patch + pinned release metadata).
- `common/dotfiles/` — `btop.conf`, `fastfetch.jsonc`, `starship.toml`.

## Constraints

- Keep host-specific packages, overlays, and desktop integrations in `hosts/nix-denay/`.
- For YubiKey changes, preserve host-specific `pam://<hostname>`, integer `=0` PAM options, atomic `u2f-mappings` writes, and password fallback ([docs/nix-denay-security.md](../docs/nix-denay-security.md)).
