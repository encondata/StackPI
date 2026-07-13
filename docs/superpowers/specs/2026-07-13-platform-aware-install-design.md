# Platform-Aware Install (--pi / --ubuntu / --windows) — Design

**Date:** 2026-07-13
**Status:** Approved

## Goal

Extend the StackPI install/deploy scripts so one codebase installs correctly on
three platforms:

- **Raspberry Pi** (`--pi`) — the existing appliance. Behavior must remain
  exactly as today.
- **Ubuntu laptop** (`--ubuntu`) — full StackPI station on a stock Ubuntu
  desktop install.
- **Windows laptop** (`--windows`) — full StackPI station running inside a
  hardened WSL2 Ubuntu distro, provisioned by a new PowerShell wrapper.

Laptops are full stations: FX9600 readers POST scans to them on port 80, same
as the Pi.

## Decisions made (with rationale)

| Decision | Choice | Why |
|---|---|---|
| Windows runtime | WSL2 with hardening (not native, not Docker) | Keeps one bash/systemd codebase; hardening (below) addresses days-long-uptime concerns |
| Windows version floor | Windows 11 22H2+ (build ≥ 22621), enforced by the installer | Unlocks mirrored networking so readers can POST straight to the laptop's IP; Win10 is past end-of-support |
| Laptop database | Stock on-disk Postgres (no tmpfs/RAM cluster) | The RAM cluster + restore-on-boot exists only to protect Pi SD cards from write wear; laptops have SSDs and shouldn't inherit the 5-minute data-loss window |
| Laptop snapshots | Same 5-min `pg_dump` timer, but to a hard-drive folder | Snapshots become pure backups (nothing restores them at boot) |
| Laptop display | Auto-launch fullscreen browser at login; desktop retained | Appliance-like without locking down a general-purpose laptop; no sway/cage/plymouth on laptops |
| Service user | `csg` everywhere; installer creates it if missing | Zero changes to systemd unit files; uniform fleet |
| Script structure | Shared core + platform branches (one `install.sh` etc. with `--platform`) | Ubuntu ≈ Pi minus kiosk/plymouth/RAM-DB, so ~90% of logic is shared; per-platform scripts would drift |
| Default platform | No argument = `--pi` | Existing fleet and curl-pipe bootstrap instructions keep working unchanged |

## 1. CLI surface & platform detection

- `install.sh`, `bootstrap.sh`, and `deploy.sh` accept `--pi | --ubuntu |
  --windows` (also `--platform=X`). In the bash scripts, `--windows` means
  "running inside the StackPI WSL2 distro"; the PowerShell wrapper passes it.
- No argument defaults to `--pi`.
- Detection guard: if the resolved platform contradicts the environment, fail
  fast with a clear message rather than half-install:
  - platform `pi` but `/proc/device-tree/model` doesn't contain "Raspberry Pi"
  - `/proc/version` contains `microsoft` but platform isn't `windows`
- The resolved platform is persisted to `/etc/stackpi/platform` so `deploy.sh`
  and `stackpi-update.sh` (the in-app updater re-runs deploy as root) know the
  platform on later runs without a flag. A flag, if given, must match the
  persisted value or the script aborts (prevents accidentally converting a
  device).
- New `deploy/lib/platform.sh`, sourced by all deploy scripts:
  - arg parsing + `/etc/stackpi/platform` read/write
  - predicates: `is_pi`, `is_ubuntu`, `is_windows`, `is_laptop` (ubuntu ∨ windows)
  - the `info/ok/warn/fail` print helpers (currently copy-pasted into every
    script — consolidated here)

## 2. install.sh changes

- `PACKAGES` splits into:
  - `PACKAGES_COMMON`: python3, python3-venv, python3-pip, postgresql,
    postgresql-contrib, mosquitto-clients, alsa-utils, pulseaudio-utils,
    ffmpeg, curl, ca-certificates, gnupg, git, unzip
  - `PACKAGES_PI`: cage, sway, plymouth, plymouth-themes
  - chromium: installed on pi and ubuntu (kiosk display on Pi, fullscreen
    portal window on Ubuntu laptops); skipped on windows (the browser runs
    on the Windows side).
  - Laptops never install compositor or boot-splash packages.
- **pgweb arch fix:** `PGWEB_ARCH` is currently hardcoded `linux_arm64`.
  Becomes `uname -m`-based: `aarch64 → linux_arm64`, `x86_64 → linux_amd64`.
- NodeSource Node 20 section: unchanged (already platform-neutral).
- `systemctl enable --now postgresql`: unchanged for all platforms. On
  laptops the stock service *is* the database; on Pi the memcluster setup
  later disables it, as today.
- timesyncd NTP drop-in: applied on pi and ubuntu; **skipped on windows**
  (the Windows host owns the clock; systemd-timesyncd is not authoritative
  under WSL).

## 3. Database & snapshots (laptops)

- New `deploy/scripts/setup-pg-disk.sh` — laptop counterpart to
  `setup-pg-memcluster.sh`. Idempotent, run as root. It:
  1. ensures the stock `postgresql.service` is enabled + running
  2. creates the `csg` superuser role and `stackpi` database if missing
     (same SQL as `stackpi-pg-bootstrap.sh` uses today)
  3. creates the snapshot folder and writes `SNAP_DIR`/`SNAP_KEEP` into
     `/etc/stackpi/stackpi.env`
  4. installs `stackpi-pg-snapshot.sh` + its service/timer and enables the
     timer
  - It does **not** touch fstab, tmpfs, `stackpi-pg-bootstrap`, or
    `stackpi-postgresql.service`.
- `stackpi-pg-snapshot.sh` changes: reads `SNAP_DIR` and `KEEP` from
  `/etc/stackpi/stackpi.env` (falling back to today's values, so an
  un-migrated Pi still works). Per-platform values written at setup time:
  - pi: `SNAP_DIR=/mnt/stackpi-data`, `KEEP=12` (unchanged behavior)
  - ubuntu: `SNAP_DIR=/var/lib/stackpi/snapshots`, `KEEP=288` (~24 h)
  - windows: `SNAP_DIR=/mnt/c/StackPI/snapshots`, `KEEP=288` — on the
    Windows drive so backups survive a WSL distro reset/reinstall
- `setup-pg-memcluster.sh` (Pi) also writes `stackpi.env` with the Pi values
  so the snapshot script has one config mechanism everywhere.

## 4. Display & autostart (laptops)

- New `deploy/scripts/setup-autostart.sh` — laptop counterpart to
  `setup-kiosk.sh`. No sway/cage, no display-manager changes, no
  groups/DRM work, no plymouth.
- ubuntu: writes `~/.config/autostart/stackpi.desktop` (in the invoking
  operator user's home, not root's) launching
  `chromium --start-fullscreen http://localhost`. Chromium is in the
  ubuntu package set (section 2), so no browser-detection fallback is
  needed.
- windows: autostart lives on the Windows side (Startup-folder shortcut
  created by `install-windows.ps1`, section 5) — `setup-autostart.sh`
  is a no-op under `--windows` apart from printing where autostart is
  handled. Mirrored networking makes `http://localhost` on the Windows
  side reach the WSL services directly.
- Fullscreen (`--start-fullscreen`), not kiosk mode: appliance-like but
  Alt-Tab-able, per requirement.

## 5. Windows wrapper — deploy/install-windows.ps1

Run once as Administrator on each laptop:

1. **Version gate:** requires Windows 11 22H2+ (build ≥ 22621); refuses
   older builds with a clear message.
2. **WSL2 provisioning:** `wsl --install` with Ubuntu 24.04; creates the
   `csg` user inside the distro.
3. **WSL config:**
   - `%UserProfile%\.wslconfig`: `networkingMode=mirrored`,
     `vmIdleTimeout=-1`
   - distro `/etc/wsl.conf`: `systemd=true`; drvfs mount `metadata` option
     so the postgres user can own files under `/mnt/c/StackPI/snapshots`
4. **Keep-alive:** a scheduled task at machine boot (runs whether or not a
   user logs in) that starts the distro (`wsl -d <distro> --exec
   dbus-launch true` style no-op) so systemd and the StackPI services come
   up with the machine.
5. **Firewall:** inbound allow rules for TCP 80 (readers), plus 8000/8081
   for LAN admin.
6. **Power hardening:** `powercfg` — disable sleep/hibernate on AC, lid
   close = do nothing on AC. Without this a closed lid kills the services
   regardless of WSL settings.
7. **Bootstrap:** clones the repo inside WSL as `csg` and runs
   `bootstrap.sh --windows`, which handles everything else via the shared
   bash flow.
8. **Autostart:** drops a Startup-folder shortcut launching Edge/Chrome
   `--start-fullscreen http://localhost`.

Idempotent: safe to re-run; each step checks current state first.

## 6. bootstrap.sh / deploy.sh gating

- `bootstrap.sh`:
  - accepts + forwards the platform flag; sources `lib/platform.sh`
  - step 4 dispatch: `setup-pg-memcluster.sh` (pi) vs `setup-pg-disk.sh`
    (laptops). The "USB at /dev/sda1" precondition text becomes Pi-only.
  - step 6 dispatch: `setup-kiosk.sh` (pi) vs `setup-autostart.sh` (laptops)
  - final reboot: Pi only; laptops print a "services are live" summary
    instead.
- `deploy.sh`:
  - reads platform from `/etc/stackpi/platform`
  - Pi-only sections: plymouth splash install, kiosk assets
    (sway conf + kiosk launcher), `stackpi-kiosk` notes
  - common everywhere: venv/npm builds, systemd unit install, SQL
    migrations, sounds, settings helper + updater + sudoers drop-ins,
    service enable/restart loop, timers
  - Laptop service set: `stackpi-api`, `stackpi-engine`, `stackpi-portal`,
    `stackpi-pgweb`, `stackpi-pg-snapshot.timer`, `stackpi-rfid-poll.timer`,
    `stackpi-scan-upload.timer` — identical units, run by Ubuntu's or WSL's
    systemd.

## 7. Error handling

- Unknown platform flag, or flag conflicting with `/etc/stackpi/platform`:
  abort before any mutation.
- Detection guard mismatches (section 1): abort with an explanatory message.
- `install-windows.ps1` on Win10/old Win11: abort at the version gate.
- WSL snapshot dir on `/mnt/c` unavailable (drive mapping issue): the
  snapshot script logs the failure to the journal and exits non-zero so the
  timer's failure is visible in `systemctl list-timers`/journal, but no
  service crash-loops.

## 8. Testing

- `shellcheck` across all deploy scripts (including new lib + sub-scripts).
- Idempotency: every script run twice on the same machine; second run must
  be a no-op.
- Matrix:
  - fresh Pi — regression: must behave exactly as today (default platform
    = pi, no flag)
  - fresh Ubuntu laptop — full station via `bootstrap.sh --ubuntu`
  - fresh Win11 laptop — `install-windows.ps1` end-to-end
- Windows reboot-survival check: after reboot with no login, services are
  up and a reader-style POST to port 80 lands.

## Out of scope

- Native (non-WSL) Windows services, Docker packaging
- Parameterizing the `csg` user / install path
- Any change to app code (api/engine/portal) — the stack is already
  cross-platform under WSL
- Windows 10 support
