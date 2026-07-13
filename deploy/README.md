# Deploy

Installation and deployment for all StackPI platforms.

## Platforms

One shared bash flow, selected with a platform flag (default: `--pi`):

| Flag | Target | Database | Display |
|---|---|---|---|
| `--pi` (default) | Raspberry Pi 5 appliance | tmpfs RAM cluster + USB snapshots (`/mnt/stackpi-data`) | sway+chromium kiosk, plymouth boot splash |
| `--ubuntu` | Ubuntu laptop station | stock on-disk Postgres + folder snapshots (`/var/lib/stackpi/snapshots`) | fullscreen portal at login (desktop kept) |
| `--windows` | Windows 11 laptop (inside the StackPI WSL2 distro) | stock on-disk Postgres + folder snapshots (`/mnt/c/StackPI/snapshots`) | Startup shortcut, Edge fullscreen (Windows side) |

The resolved platform persists to `/etc/stackpi/platform`; later runs (deploy.sh,
the in-app updater) read it — never pass a conflicting flag to a provisioned device.

## Fresh install

**Pi** (as the `csg` kiosk user) **/ Ubuntu laptop** (as your own sudo-capable
account — bootstrap creates the `csg` service user automatically):

    curl -fsSL https://raw.githubusercontent.com/encondata/StackPI/main/deploy/bootstrap.sh | bash -s -- --pi
    curl -fsSL https://raw.githubusercontent.com/encondata/StackPI/main/deploy/bootstrap.sh | bash -s -- --ubuntu

**Windows 11 laptop (22H2+)** — Administrator PowerShell:

    powershell -ExecutionPolicy Bypass -File install-windows.ps1

`install-windows.ps1` provisions a hardened WSL2 Ubuntu distro (mirrored
networking, systemd, boot keep-alive task, firewall, AC power hardening) and
runs `bootstrap.sh --windows` inside it.

**Installing a specific branch** (e.g. testing `alpha` before it merges):
fetch `bootstrap.sh` *from that branch* and set `BRANCH` so the clone matches:

    curl -fsSL https://raw.githubusercontent.com/encondata/StackPI/alpha/deploy/bootstrap.sh | BRANCH=alpha bash -s -- --ubuntu

The same `BRANCH` override works for the Pi flag; on Windows pass it through
the wrapper instead: `powershell -ExecutionPolicy Bypass -File install-windows.ps1 -Branch alpha`.

## Contents

- `bootstrap.sh` — one-shot fresh-device provisioning (curl-pipeable)
- `install.sh` — system packages, Node 20, pgweb (root)
- `install-windows.ps1` — Windows-side WSL2 provisioning wrapper
- `deploy.sh` — repeatable app deploy: pull, build, units, migrations
- `scripts/` — per-concern setup + runtime scripts (DB, kiosk/autostart, updater)
- `services/` — systemd unit files
- `lib/platform.sh` — shared platform flag parsing + helpers
