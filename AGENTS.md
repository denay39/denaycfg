# AGENTS.md

Public repo `rikkichy/denaycfg`.

## Priorities (earlier wins ties)

1. **Secure** — preserve auth, least privilege, recovery boundaries.
2. **Reliable** — fail loudly, no silent/success-shaped fallbacks; handle interruption and partial state.
3. **Simple** — one native workflow over extra switches, wrappers, or settings.
4. **DRY** — reuse existing modules, helpers, authoritative config.
5. **Private** — no analytics, tracking SDKs, or telemetry; never expose secrets or personal data.
6. **Predictable** — explicit ownership, scoped changes.

## Host

1. `nix-denay` — x86_64 NixOS gaming desktop (`denay`) — [hosts/nix-denay/AGENTS.md](hosts/nix-denay/AGENTS.md)

## Coding rules

- One-line commands in the running shell's syntax (interactive shell = Fish).
- Nix-native only; no unnecessary Bash/Python wrappers.
- Smallest complete fix; no placeholder UI, TODO stubs, speculative abstractions, or unrequested visual/behavior changes.
- Edit authoritative source, never generated files or store copies.
- **No code comments** (only shebangs and `# shellcheck` directives). Put rationale, constraints, and attribution in docs or scoped `AGENTS.md`.

## Workflow

- Read applicable directory `AGENTS.md` + referenced docs before diagnosing/editing. Treat suggested diagnoses as hypotheses until verified in code.
- Use `ast-grep` for structural searches.
- Shared contract change: enumerate every affected layer and update all consumers together.
- Commit completed task changes locally (after checking for secrets) once a task finishes so edits can be cleanly reverted; push or deploy only on explicit request. On explicit commit requests, include all staged, unstaged, and non-ignored untracked changes unless narrowed.

## Security and operational boundaries

- Public repo: never expose plaintext credentials, private keys, or sensitive identifiers in Git, Nix store, argv, logs, scratch files, or docs.
- Never weaken auth, firewall, or least-privilege boundaries; never overwrite unreadable/corrupt state as empty; use atomic replacement for critical mutable files.
- Source edits never authorize activation, service restarts, reboot, enrollment, key changes, or destructive operations.
- Keep required third-party licenses/attribution when packaging or redistributing assets.

## Verification

- **Do not run verification unless the user explicitly requests it** (tests, linters, diagnostics, evals, builds, smoke checks, UI previews). A request to edit or commit is not permission to verify. This overrides verification instructions in scoped files and docs.
- When tests are requested, run them inline in the Python eval tool; never write test files.
- When verification runs, report what ran, what passed, and what remains unverified.

## Documentation

- Audience is agents, not end users. Current state only — never add changelogs, history, or tombstones for removed features.
- One canonical owner per fact; link source instead of copying inventories or UI geometry. Update affected docs in the same change.
- Scoped `AGENTS.md` files hold short subtree-specific invariants and pointers; do not repeat ancestor rules.

## Directory index

`AGENTS.md` files inherit along the working directory (changing a tool's cwd does not reload them). Read named files before working outside startup scope; pass relevant constraints explicitly to subagents.

| Scope | Instructions |
| --- | --- |
| Shared modules, packages, dotfiles | [common/AGENTS.md](common/AGENTS.md) |
| Desktop Linux (`nix-denay`) | [hosts/nix-denay/AGENTS.md](hosts/nix-denay/AGENTS.md) |
| Installers and recovery helpers | [scripts/AGENTS.md](scripts/AGENTS.md) |
| Documentation rules | [docs/AGENTS.md](docs/AGENTS.md) |

## Architecture

`flake.nix` owns inputs and host outputs; `hosts/nix-denay` imports modules explicitly. `nixcfgPath` = `/etc/nixos`.

- `hosts/nix-denay/{default,home}.nix` — identity, user `denay`, explicit imports
- `hosts/nix-denay/modules/{system,home}/` — system and Home Manager policy
- `hosts/nix-denay/{pkgs,dotfiles}/` — host packages and assets
- `hosts/nix-denay/{hardware,boot,hardware-policy,storage}.nix` — machine-specific desktop hardware, boot, GPU/CPU policy, and Btrfs storage
- `common/{modules,pkgs,dotfiles}/` — shared policy, packages, assets
- `install.nix`, `recover-mount.nix`, `secureboot-setup.nix`, `scripts/` — guided Btrfs installer, non-erasing recovery mounter, and desktop Secure Boot helper

## Docs

- [docs/install.md](docs/install.md) — Linux installer, offline recovery, checkout adoption
- [docs/nix-denay.md](docs/nix-denay.md) — Desktop apps, hardware, display, audio, rebuilds, subsystem index
- [docs/nix-denay-security.md](docs/nix-denay-security.md) — Bootloader, Secure Boot, EAC, sudo U2F, YubiKey udev/polkit
- [docs/shared.md](docs/shared.md) — Rebuild commands, shell, SSH, CI, packages
