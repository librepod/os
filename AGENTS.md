# Agent Instructions

## Build & Check Commands

```bash
# Enter dev shell (provides `just`)
nix-shell

# Run flake checks (evaluates module list for syntax/import errors)
nix flake check

# Build a specific NixOS config (requires a consumer flake)
nixos-rebuild build --flake .#<hostname>

# Format check (nixfmt)
nix fmt -- --ci
```

## Architecture

### Flake Structure

- `flake.nix` — Exposes `nixosModules` (the module library), `lib.mkNixosConfig` (helper to create NixOS systems), and `checks` (smoke tests).
- Modules are listed individually in `nixosModules` — there is no auto-discovery.
- `lib.mkNixosConfig` injects `disko.nixosModules.disko` and passes `k3s-nixpkgs` via `specialArgs`.

### Module Conventions

- **Option-based modules** (`users`) define custom options under the `librepod.*` namespace and use `lib.mkIf cfg.enable` to conditionally enable config.
- **Direct-config modules** (`nfs`, `networking`, `ssh`, `nix`, `common`, `dns-server`) configure NixOS options directly with no custom option namespace — they activate on import.
- **Imports-based modules** (`duplicati`, `gobackup`, `gitolite`) are more complex, often defining multiple systemd services.

### Key Module Interactions

- **k3s** — Pinned to a specific nixpkgs commit via `k3s-nixpkgs` input; accepts `k3s-nixpkgs` via `specialArgs`.
- **os-agent** — `librepod-os-agent` (Go, `pkgs/librepod-os-agent`) serves `Device` (`os.librepod.org/v1alpha1`, CRD via `services.k3s.manifests`) on image devices: the Marketplace writes `spec`, the agent writes `status`. Contract: `docs/updates.md`.
- **nfs** — Exports `/exports/k3s` (bind-mounted from `/mnt/k3s`) for K3S persistent volumes, and turns off k3s's built-in local-storage (`services.k3s.disable`). A replacement storage module must carry that line too.
- **duplicati** — Uses a strategy pattern: `default.nix` imports either `per-pvc.nix` or `single.nix`. Has a `services.duplicati.k3sPostBackupReconcile` option supporting `argocd`, `snapshot`, or `fluxcd` reconciliation modes.
- **gobackup** — Self-packages GoBinary (`package.nix`), generates YAML config from NixOS options via `lib.generators.toYAML`, and creates per-model systemd services/timers.
- **onboarding** — `librepod-setup-code` logs `/var/lib/librepod/setup-code` (written by `librepod-install`; root-only, never in `/etc/nixos`, which flake builds copy into the store) with its `#code=` link and a QR code (root and wheel read the journal; marketplace-ui never logs it). The OS agent publishes the code's bcrypt hash in `Device.status.setupCodeHash`; there is no Secret. No file → no hash; marketplace-ui mints and logs a code.
- **gitolite** — Three chained systemd services: `gitolite-init` (keygen + setup) → `gitolite-user-setup` (SSH config + clone) → `gitolite-flux-k8s-secret` (provisions K8S secret for Flux).

### Device Profiles

A device is `lib.mkDevice { name, version, device, modules }`: the shared base stack (`applianceModules` in `flake.nix`), plus a hardware profile from `hw/<name>/` (boot loader, kernel, hardware facts) or any module path, plus the device's own modules (install-day facts like the disk layout and `stateVersion`, then identity). The device flake in `/etc/nixos` calls it. Nothing on the device updates it: the owner bumps the flake's `librepod` pin (`github:librepod/os/vX.Y.Z`, master or the `unstable` tag) and runs `nixos-rebuild switch`.

An image device is `lib.mkImage { device, version, modules }`: `imageModules` (the base stack without Nix, the flake updater, disko or per-device users; it includes `modules/image-updates`, the image's own updater) plus the same hardware profile, built as one A/B disk image by `modules/image`. Nothing per-device is in it; `modules/identity` lists what each device keeps outside the image. `librepod-install` (`pkgs/librepod-install`) writes the image to a device's OS disk, with its name, data disk and optional SSH keys on root, and registers the boot entry.

## Nix Style

- Uses `nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05"` (release channel, not unstable).
- All packages use `allowUnfree = false`.
- Scripts use `pkgs.writeShellApplication` with explicit `runtimeInputs` rather than `buildInputs` or ad-hoc PATH manipulation.
- `lib.mkDefault` is used for values that consumers should override (e.g., disk device in disko, hostname in networking).
- **Read the pinned source of any upstream module you're about to tweak** before writing config against it: resolve the exact `flake.lock` revision (k3s comes from the separate `k3s-nixpkgs` input) and fetch that file, e.g. `https://raw.githubusercontent.com/NixOS/nixpkgs/<rev>/nixos/modules/services/cluster/rancher/default.nix`. Prefer a dedicated first-class option over hand-rolling values into generic escape hatches (`extraKubeletConfig`, `extraFlags`), and check option names still exist — the release channel removes/renames them (e.g. `services.logind.extraConfig` → `services.logind.settings.Login`). Option docs alone lag and omit wiring; the source shows both.


> **Contributors:** the issue database lives on the maintainer's private Dolt server. If `bd` is not installed or cannot connect, skip every beads step in this file and track work however you normally would. Do not try to fix or set up the connection.

<!-- BEGIN BEADS INTEGRATION v:1 profile:minimal hash:1105d646 -->
## Beads Issue Tracker

This project uses **bd (beads)** for issue tracking. Run `bd prime` to see full workflow context and commands.

### Quick Reference

```bash
bd ready              # Find available work
bd show <id>          # View issue details
bd update <id> --claim  # Claim work
bd close <id>         # Complete work
```

### Rules

- Use `bd` for ALL task tracking — do NOT use TodoWrite, TaskCreate, or markdown TODO lists
- Run `bd prime` for detailed command reference and session close protocol
- Use `bd remember` for persistent knowledge — do NOT use MEMORY.md files

**Architecture in one line:** issues live on a central Dolt server (`bd dolt status` shows it), so every `bd` write is shared at once. Never run `bd sync`, `bd dolt push` or `bd dolt pull`; there is nothing to sync. `.beads/issues.jsonl` is a passive export.

## Agent Context Profiles

The managed Beads block is task-tracking guidance, not permission to override repository, user, or orchestrator instructions.

- **Conservative (default)**: Use `bd` for task tracking. Do not run git commits or git pushes unless explicitly asked. At handoff, report changed files, validation, and suggested next commands.
- **Minimal**: Keep tool instruction files as pointers to `bd prime`; use the same conservative git policy unless active instructions say otherwise.
- **Team-maintainer**: Only when the repository explicitly opts in, agents may close beads, run quality gates, commit, and push as part of session close. A current "do not commit" or "do not push" instruction still wins.

## Session Completion

This protocol applies when ending a Beads implementation workflow. It is subordinate to explicit user, repository, and orchestrator instructions.

1. **File issues for remaining work** - Create beads for anything that needs follow-up
2. **Run quality gates** (if code changed) - Tests, linters, builds
3. **Update issue status** - Close finished work, update in-progress items
4. **Handle git/sync by active profile**:
   ```bash
   # Conservative/minimal/default: report status and proposed commands; wait for approval.
   git status

   # Team-maintainer opt-in only, unless current instructions forbid it:
   git pull --rebase
   git push
   git status
   ```
5. **Hand off** - Summarize changes, validation, issue status, and any blocked sync/commit/push step

**Critical rules:**
- Explicit user or orchestrator instructions override this Beads block.
- Do not commit or push without clear authority from the active profile or the current user request.
- If a required sync or push is blocked, stop and report the exact command and error.
<!-- END BEADS INTEGRATION -->
