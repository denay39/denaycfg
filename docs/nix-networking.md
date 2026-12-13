# nix — Networking

Engineering contract: [reference/mihomo.md](reference/mihomo.md) · Private inputs: [nix-security.md#mihomo-private-inputs](nix-security.md#mihomo-private-inputs).

## LAN ports (`hosts/nix/modules/system/networking.nix`)

Firewall allows LAN application ports (including VBridger iFacialMocap UDP `49983`) only on `enp11s0` and `wlp8s0`.

## VPN (Mihomo)

- Shared module `common/modules/nixos-mihomo.nix` + egress guard `common/modules/nixos-mihomo-killswitch.nix`; public routing template `common/dotfiles/mihomo.yaml`.
- Split routing by TUN DNS hijacking (`any:53`, `tcp://any:53`) with Mihomo `fake-ip` (`198.18.0.1/16`) plus TLS/QUIC SNI sniffing on port 443; unmatched traffic goes `MATCH,DIRECT`. Proxied domains resolve on the proxy exit (no local DNS lookup); `MATCH,DIRECT` and `fake-ip-filter` entries (LAN/mDNS, NTP, STUN, connectivity checks) resolve via `system` (LAN router Quad9 DNS). Traffic using literal IPs or bypassing port 53 (e.g. DoH with encrypted SNI) bypasses domain rules.
- Every scoped proxy rule is paired with a `REJECT` rule so failed proxies or unsupported UDP flows cannot fall through to `MATCH,DIRECT`.
- Egress guard (`inet mihomo_guard`) blocks non-TUN public IPv4 and non-loopback IPv6 (except the `mihomo` service UID) and deliberately survives `systemctl stop mihomo` and live rollbacks. Recover from a broken routing config by booting a known-good generation, not flushing nftables.
- Because the gVisor TUN accepts TCP connections locally, `common/modules/nixos-mihomo.nix` sets `nix.settings.stalled-download-timeout = lib.mkDefault 20` across `nix` and `nixos-server` so stalled substituters fail fast instead of waiting 300 s.
- Control surface: localhost `127.0.0.1:9090` with `curl --header @/run/mihomo-api.header` (no web dashboard, no runtime routing-mode/DIRECT toggle). Desktop picker: `SUPER + SHIFT + V` or `quickshell -c expressive ipc call desktop toggle vpn`. CLI: `vpn` / `chimera [-g <group>] [status|list|nodes|groups|doctor|refresh|mreload|dpimod|subscription [primary|quattro]|use <regex>|select <exact>|ip]`. Selection persists in `/var/lib/private/mihomo/cache.db`.
- Tunnel diagnosis: controller status is not tunnel proof; run `vpn doctor` or verify IPv4 address via `ip -br addr show mihomo` (`UP` with link-local IPv6 only is broken).

## Tailscale

- `services.tailscale` runs on `nix` (`hosts/nix/modules/system/networking.nix`: UDP `41641` open, upstream logging disabled, `tailscale0` untrusted, `tailscaled` ordered after `mihomo.service`).
- `/var/lib/tailscale` (`0700 root:root`) is persisted under `/persist` (`hosts/nix/modules/system/impermanence.nix`); `common/modules/nixos-mihomo{,-killswitch}.nix` automatically mark `tailscale0` unmanaged in NetworkManager and allow `tailscale0`, `100.64.0.0/10`, and `0x80000/0xff0000`-marked `tailscaled` transport egress in `mihomo_guard`.
- Join with `sudo tailscale up --login-server=https://hs.kror.net --accept-dns=false` (keeps Mihomo DNS hijacking and `hosts` mapping intact).

## Telegram proxy (`tg-ws-proxy`)

- `common/pkgs/tg-ws-proxy.nix` packages headless `Flowseal/tg-ws-proxy` (`flake = false` input; requires `httpx` + `h2`, GUI/tray deps stripped).
- User service `tg-ws-proxy` listens on `127.0.0.1:1443` with a generated secret persisted in `~/.local/state/tg-ws-proxy/secret` (`0600`, `StateDirectory` parent `0700`).
