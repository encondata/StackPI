# Platform-Aware Install (--pi / --ubuntu / --windows) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the StackPI install/deploy scripts install correctly on Raspberry Pi (unchanged), Ubuntu laptops, and Windows laptops (hardened WSL2), selected via a `--pi | --ubuntu | --windows` flag.

**Architecture:** Shared-core bash flow: a new `deploy/lib/platform.sh` provides flag parsing, a persisted platform file, predicates, and print helpers; existing scripts gain platform branches. Laptops get stock on-disk Postgres (new `setup-pg-disk.sh`) and a fullscreen-browser autostart (new `setup-autostart.sh`) instead of the RAM cluster and sway kiosk. Windows adds one PowerShell wrapper (`install-windows.ps1`) that provisions WSL2 + hardening and then runs the normal bash flow inside with `--windows`.

**Tech Stack:** bash, systemd, PostgreSQL, PowerShell 5.1 (Windows built-in), WSL2 (Ubuntu 24.04), shellcheck.

**Spec:** `docs/superpowers/specs/2026-07-13-platform-aware-install-design.md` — read it before starting.

## Global Constraints

- No argument = `--pi`. A fresh Pi with no flags must behave **exactly** as today.
- Valid platforms: `pi`, `ubuntu`, `windows`. In bash, `windows` means "inside the StackPI WSL2 distro".
- Resolution order: explicit flag > persisted `/etc/stackpi/platform` > default `pi`. Flag conflicting with persisted value = abort before any mutation.
- Windows host floor: Windows 11 22H2+ (build ≥ 22621), enforced by `install-windows.ps1`.
- Service user is `csg` everywhere; install path is `/home/csg/StackPI_v2`. Unit files are not modified.
- Snapshot dirs: pi `/mnt/stackpi-data` (KEEP=12), ubuntu `/var/lib/stackpi/snapshots` (KEEP=288), windows `/mnt/c/StackPI/snapshots` (KEEP=288). Config lives in `/etc/stackpi/stackpi.env` with keys `SNAP_DIR` and `SNAP_KEEP`.
- Laptops never install: cage, sway, plymouth, plymouth-themes. Laptops never touch: tmpfs, fstab, `stackpi-pg-bootstrap`, `stackpi-postgresql.service`, display manager, kernel cmdline.
- Chromium package name differs: Pi OS = `chromium`; Ubuntu = `chromium-browser` (Ubuntu's apt name; a transitional package to the snap — the launch command on Ubuntu is `chromium-browser`). Windows: no Linux browser (browser runs Windows-side). *(This refines spec section 2, which said "chromium" for both.)*
- All bash must pass `shellcheck` and `bash -n`. Unit tests are plain dependency-free bash scripts under `scripts/tests/` runnable on macOS or Linux.
- Every script must be idempotent — second run is a no-op.
- Commit after every task.

## File Structure

| File | Status | Responsibility |
|---|---|---|
| `deploy/lib/platform.sh` | create | platform flag parsing, persisted file, predicates, guard, print helpers |
| `scripts/tests/test_platform_lib.sh` | create | unit tests for the lib |
| `deploy/scripts/stackpi-pg-snapshot.sh` | modify | read `SNAP_DIR`/`SNAP_KEEP` from env file; dump via stdout redirect |
| `scripts/tests/test_snapshot_script.sh` | create | unit test for snapshot write/rotate with stubbed sudo/pg_dump |
| `deploy/services/stackpi-pg-snapshot.service` | modify | genericize (platform deps move to drop-ins) |
| `deploy/services/stackpi-pg-snapshot.timer` | modify | generic description |
| `deploy/scripts/setup-pg-memcluster.sh` | modify | write Pi `stackpi.env` + Pi service drop-in |
| `deploy/install.sh` | modify | platform flag, package split, pgweb arch fix, timesyncd/ufw gating |
| `deploy/scripts/setup-pg-disk.sh` | create | laptop DB: stock Postgres + role/db + snapshot timer |
| `deploy/scripts/setup-autostart.sh` | create | laptop login autostart (fullscreen browser); no-op on windows |
| `deploy/bootstrap.sh` | modify | platform flag (inline — curl-piped, can't source the lib), dispatch, reboot gating |
| `deploy/deploy.sh` | modify | platform read; gate plymouth + kiosk assets to Pi |
| `deploy/install-windows.ps1` | create | WSL2 provisioning + hardening + bootstrap + Startup shortcut |
| `docs/OPERATIONS.md`, `deploy/README.md` | modify | document the three install paths |

---

### Task 1: Platform library (`deploy/lib/platform.sh`)

**Files:**
- Create: `deploy/lib/platform.sh`
- Test: `scripts/tests/test_platform_lib.sh`

**Interfaces:**
- Consumes: nothing (leaf).
- Produces (every later bash task relies on these exact names):
  - `platform_init "$@"` — resolves and sets global `STACKPI_PLATFORM`; exit 2 on unknown args; exit 1 on flag/persisted conflict
  - `platform_persist` — writes `STACKPI_PLATFORM` to `$STACKPI_PLATFORM_FILE` (default `/etc/stackpi/platform`; root only)
  - `platform_guard` — aborts if `STACKPI_PLATFORM` contradicts the running host
  - predicates: `is_pi`, `is_ubuntu`, `is_windows`, `is_laptop`
  - print helpers: `info`, `ok`, `warn`, `fail` (fail exits 1)
  - env override for tests: `STACKPI_PLATFORM_FILE`

- [ ] **Step 1: Write the failing test**

Create `scripts/tests/test_platform_lib.sh`:

```bash
#!/usr/bin/env bash
# Unit tests for deploy/lib/platform.sh. Dependency-free; runs on macOS/Linux:
#   bash scripts/tests/test_platform_lib.sh
set -u
REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
LIB="$REPO_DIR/deploy/lib/platform.sh"
PASS=0; FAIL=0

t() {  # t <name> <expected-exit> <expected-platform-or-"-"> [args...]
  local name="$1" want_rc="$2" want_plat="$3"; shift 3
  local out rc
  out=$(
    STACKPI_PLATFORM_FILE="${TEST_PLATFORM_FILE:-/nonexistent/stackpi-platform}" bash -c '
      source "$1"; shift
      platform_init "$@"
      printf "%s" "$STACKPI_PLATFORM"
    ' _ "$LIB" "$@" 2>/dev/null
  ); rc=$?
  if [[ $rc -eq $want_rc && ( "$want_plat" == "-" || "$out" == "$want_plat" ) ]]; then
    PASS=$((PASS+1)); echo "ok   - $name"
  else
    FAIL=$((FAIL+1)); echo "FAIL - $name (rc=$rc out='$out')"
  fi
}

TEST_PLATFORM_FILE=""
t "default is pi"           0 pi
t "--pi flag"               0 pi      --pi
t "--ubuntu flag"           0 ubuntu  --ubuntu
t "--windows flag"          0 windows --windows
t "--platform=ubuntu form"  0 ubuntu  --platform=ubuntu
t "unknown flag exits 2"    2 -       --bogus

TMPF=$(mktemp); echo ubuntu > "$TMPF"
TEST_PLATFORM_FILE="$TMPF"
t "persisted file wins over default" 0 ubuntu
t "matching flag + persisted ok"     0 ubuntu --ubuntu
t "conflicting flag fails"           1 -      --pi
rm -f "$TMPF"; TEST_PLATFORM_FILE=""

out=$(bash -c 'source "'"$LIB"'"; STACKPI_PLATFORM=windows; is_laptop && echo yes')
if [[ "$out" == yes ]]; then PASS=$((PASS+1)); echo "ok   - is_laptop(windows)"
else FAIL=$((FAIL+1)); echo "FAIL - is_laptop(windows)"; fi
out=$(bash -c 'source "'"$LIB"'"; STACKPI_PLATFORM=pi; is_laptop || echo no')
if [[ "$out" == no ]]; then PASS=$((PASS+1)); echo "ok   - is_laptop(pi) is false"
else FAIL=$((FAIL+1)); echo "FAIL - is_laptop(pi)"; fi

echo; echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
```

- [ ] **Step 2: Run test to verify it fails**

Run: `bash scripts/tests/test_platform_lib.sh`
Expected: every case FAILs (the lib doesn't exist, `source` errors), non-zero exit.

- [ ] **Step 3: Write the library**

Create `deploy/lib/platform.sh`:

```bash
#!/usr/bin/env bash
# deploy/lib/platform.sh — shared platform selection + print helpers.
# Source it (don't execute):
#   source "$(cd "$(dirname "$0")" && pwd)/lib/platform.sh"
#
# Platform resolution order: explicit flag > persisted /etc/stackpi/platform
# > default "pi" (so the existing Pi fleet needs no flag). A flag that
# contradicts the persisted value aborts — prevents accidentally converting
# a device from one platform to another.

STACKPI_PLATFORM_FILE="${STACKPI_PLATFORM_FILE:-/etc/stackpi/platform}"
STACKPI_PLATFORM=""

info()  { printf '\n\033[1;34m>>> %s\033[0m\n' "$1"; }
ok()    { printf '\033[1;32m  ✓ %s\033[0m\n' "$1"; }
warn()  { printf '\033[1;33m  ! %s\033[0m\n' "$1"; }
fail()  { printf '\033[1;31m  ✗ %s\033[0m\n' "$1" >&2; exit 1; }

platform_usage() {
  echo "Platform options: --pi | --ubuntu | --windows (or --platform=<pi|ubuntu|windows>)" >&2
}

platform_init() {
  local flag="" arg
  for arg in "$@"; do
    case "$arg" in
      --pi)      flag=pi ;;
      --ubuntu)  flag=ubuntu ;;
      --windows) flag=windows ;;
      --platform=pi|--platform=ubuntu|--platform=windows) flag="${arg#--platform=}" ;;
      *) platform_usage; echo "unknown argument: $arg" >&2; exit 2 ;;
    esac
  done

  local persisted=""
  [[ -r "$STACKPI_PLATFORM_FILE" ]] && persisted="$(<"$STACKPI_PLATFORM_FILE")"

  if [[ -n "$flag" && -n "$persisted" && "$flag" != "$persisted" ]]; then
    fail "platform '$flag' conflicts with persisted '$persisted' in $STACKPI_PLATFORM_FILE — refusing to convert this device"
  fi
  STACKPI_PLATFORM="${flag:-${persisted:-pi}}"
}

is_pi()      { [[ "$STACKPI_PLATFORM" == pi ]]; }
is_ubuntu()  { [[ "$STACKPI_PLATFORM" == ubuntu ]]; }
is_windows() { [[ "$STACKPI_PLATFORM" == windows ]]; }
is_laptop()  { is_ubuntu || is_windows; }

# platform_persist — record the resolved platform (needs root).
platform_persist() {
  mkdir -p "$(dirname "$STACKPI_PLATFORM_FILE")"
  printf '%s\n' "$STACKPI_PLATFORM" > "$STACKPI_PLATFORM_FILE"
  chmod 0644 "$STACKPI_PLATFORM_FILE"
}

# platform_guard — abort if the resolved platform contradicts the host.
platform_guard() {
  local is_wsl=0
  if [[ -r /proc/version ]] && grep -qi microsoft /proc/version; then is_wsl=1; fi
  case "$STACKPI_PLATFORM" in
    pi)
      if ! { [[ -r /proc/device-tree/model ]] \
             && grep -qi "raspberry pi" /proc/device-tree/model; }; then
        fail "platform is 'pi' (the default) but this host is not a Raspberry Pi — pass --ubuntu or --windows"
      fi
      ;;
    ubuntu)
      if [[ $is_wsl -eq 1 ]]; then
        fail "platform 'ubuntu' but this looks like WSL — use install-windows.ps1 / --windows"
      fi
      ;;
    windows)
      if [[ $is_wsl -eq 0 ]]; then
        fail "platform 'windows' means 'inside the StackPI WSL2 distro' — this host is not WSL (pass --ubuntu for a native Ubuntu laptop)"
      fi
      ;;
  esac
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `bash scripts/tests/test_platform_lib.sh`
Expected: `11 passed, 0 failed`, exit 0.

- [ ] **Step 5: Lint**

Run: `shellcheck deploy/lib/platform.sh scripts/tests/test_platform_lib.sh` (if shellcheck is missing: `brew install shellcheck`)
Expected: no findings (SC2148 "no shebang" won't fire — both files have shebangs).

- [ ] **Step 6: Commit**

```bash
git add deploy/lib/platform.sh scripts/tests/test_platform_lib.sh
git commit -m "feat(deploy): shared platform lib (--pi/--ubuntu/--windows) with tests"
```

---

### Task 2: Configurable snapshot script + generic units + Pi env writeback

**Files:**
- Modify: `deploy/scripts/stackpi-pg-snapshot.sh` (whole file — it's 28 lines)
- Modify: `deploy/services/stackpi-pg-snapshot.service`, `deploy/services/stackpi-pg-snapshot.timer`
- Modify: `deploy/scripts/setup-pg-memcluster.sh:60-79`
- Test: `scripts/tests/test_snapshot_script.sh`

**Interfaces:**
- Consumes: nothing from Task 1 (the snapshot script is installed standalone to `/usr/local/sbin` and must not depend on the repo lib).
- Produces: `/etc/stackpi/stackpi.env` contract — `SNAP_DIR=<abs path>`, `SNAP_KEEP=<int>`; script env override `STACKPI_ENV_FILE` (used by tests and available for debugging). Task 4 (setup-pg-disk.sh) writes the same env file for laptops and installs the same units + a laptop drop-in.

- [ ] **Step 1: Write the failing test**

Create `scripts/tests/test_snapshot_script.sh`:

```bash
#!/usr/bin/env bash
# Unit test for deploy/scripts/stackpi-pg-snapshot.sh with stubbed
# sudo/pg_dump. Dependency-free; runs on macOS/Linux:
#   bash scripts/tests/test_snapshot_script.sh
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$REPO_DIR/deploy/scripts/stackpi-pg-snapshot.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/snaps"

cat > "$WORK/bin/sudo" <<'EOF'
#!/usr/bin/env bash
# test stub: drop "-u postgres" and exec the rest (finds our fake pg_dump)
shift 2
exec "$@"
EOF
cat > "$WORK/bin/pg_dump" <<'EOF'
#!/usr/bin/env bash
echo "FAKEDUMP $$"
EOF
chmod +x "$WORK/bin/sudo" "$WORK/bin/pg_dump"

cat > "$WORK/stackpi.env" <<EOF
SNAP_DIR=$WORK/snaps
SNAP_KEEP=2
EOF

run() { PATH="$WORK/bin:$PATH" STACKPI_ENV_FILE="$WORK/stackpi.env" bash "$SCRIPT" >/dev/null; }

run; sleep 1; run; sleep 1; run   # sleeps: filenames are second-granular

count=$(find "$WORK/snaps" -name 'stackpi-*.dump' | wc -l | tr -d ' ')
if [[ "$count" != "2" ]]; then
  echo "FAIL: expected 2 dumps after SNAP_KEEP=2 rotation, got $count"; exit 1
fi
if find "$WORK/snaps" -name '*.partial' | grep -q .; then
  echo "FAIL: leftover .partial file"; exit 1
fi
for f in "$WORK/snaps"/stackpi-*.dump; do
  if [[ ! -s "$f" ]]; then echo "FAIL: empty dump $f"; exit 1; fi
done
echo "ok - snapshot writes, rotates to SNAP_KEEP=2, no partial files"
```

- [ ] **Step 2: Run test to verify it fails**

Run: `bash scripts/tests/test_snapshot_script.sh`
Expected: FAIL — the current script ignores `STACKPI_ENV_FILE` and tries to write `/mnt/stackpi-data` (mkdir fails or 3 dumps land in the wrong place). Any non-zero exit counts.

- [ ] **Step 3: Rewrite the snapshot script**

Replace the full contents of `deploy/scripts/stackpi-pg-snapshot.sh` with:

```bash
#!/usr/bin/env bash
# StackPI Postgres snapshot — runs every 5 minutes via timer. Dumps the
# stackpi database to the snapshot folder and rotates older dumps. Custom
# format (-Fc) is faster to restore than plain SQL and is what
# stackpi-pg-bootstrap.sh expects to find (Pi restore-on-boot).
#
# Config comes from /etc/stackpi/stackpi.env (SNAP_DIR, SNAP_KEEP), written
# by setup-pg-memcluster.sh (pi) / setup-pg-disk.sh (laptops). The defaults
# below match the original Pi behavior so an un-migrated device keeps
# snapshotting to USB. Override the env file path with STACKPI_ENV_FILE.

set -euo pipefail

ENV_FILE="${STACKPI_ENV_FILE:-/etc/stackpi/stackpi.env}"
# shellcheck disable=SC1090
[[ -f "$ENV_FILE" ]] && source "$ENV_FILE"
SNAP_DIR="${SNAP_DIR:-/mnt/stackpi-data}"
KEEP="${SNAP_KEEP:-12}"

mkdir -p "$SNAP_DIR"

TS=$(date -u +%Y%m%dT%H%M%SZ)
OUT="$SNAP_DIR/stackpi-${TS}.dump"
TMP="${OUT}.partial"

# Dump via stdout redirect (not pg_dump -f): the invoking shell owns the
# file write, so this also works where the postgres user can't write to the
# snapshot folder (drvfs /mnt/c on WSL).
sudo -u postgres pg_dump -d stackpi -Fc > "$TMP"
sync
mv "$TMP" "$OUT"

# Rotation: keep only the most recent KEEP dumps.
ls -1t "$SNAP_DIR"/stackpi-*.dump 2>/dev/null | tail -n +$((KEEP + 1)) | xargs -r rm -f

# Quick smoke: surface size so journalctl shows progress.
SIZE=$(stat -c %s "$OUT" 2>/dev/null || echo 0)
echo "[stackpi-pg-snapshot] wrote $OUT (${SIZE} bytes); kept $KEEP newest."
```

- [ ] **Step 4: Run test to verify it passes**

Run: `bash scripts/tests/test_snapshot_script.sh`
Expected: `ok - snapshot writes, rotates to SNAP_KEEP=2, no partial files`, exit 0.

- [ ] **Step 5: Genericize the service + timer units**

Replace the full contents of `deploy/services/stackpi-pg-snapshot.service` with (platform-specific `Requires`/`After`/`RequiresMountsFor` move to drop-ins installed by the setup scripts):

```ini
[Unit]
Description=Snapshot the stackpi database to the snapshot folder

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/stackpi-pg-snapshot.sh
```

In `deploy/services/stackpi-pg-snapshot.timer` change only the description line:

```ini
Description=Periodic snapshot of the stackpi database
```

- [ ] **Step 6: Pi writeback in setup-pg-memcluster.sh**

In `deploy/scripts/setup-pg-memcluster.sh`, after the "Installing scripts to /usr/local/sbin" block (after line 65 `ok "Scripts installed"`), insert:

```bash
info "Writing /etc/stackpi/stackpi.env (snapshot config)"
mkdir -p /etc/stackpi
{ echo "SNAP_DIR=$USB_MOUNT"; echo "SNAP_KEEP=12"; } > /etc/stackpi/stackpi.env
chmod 0644 /etc/stackpi/stackpi.env
ok "stackpi.env written"
```

And in the "Installing systemd units" block, after the four `install -m 0644` lines and before `systemctl daemon-reload`, insert the Pi drop-in (restores the dependencies removed from the base unit in Step 5):

```bash
install -d -m 0755 /etc/systemd/system/stackpi-pg-snapshot.service.d
cat > /etc/systemd/system/stackpi-pg-snapshot.service.d/stackpi-pi.conf <<EOF
[Unit]
Requires=stackpi-postgresql.service
After=stackpi-postgresql.service
RequiresMountsFor=$USB_MOUNT
EOF
```

- [ ] **Step 7: Lint + regression**

Run: `shellcheck deploy/scripts/stackpi-pg-snapshot.sh deploy/scripts/setup-pg-memcluster.sh scripts/tests/test_snapshot_script.sh && bash scripts/tests/test_platform_lib.sh && bash scripts/tests/test_snapshot_script.sh`
Expected: no shellcheck findings; both test suites pass.

- [ ] **Step 8: Commit**

```bash
git add deploy/scripts/stackpi-pg-snapshot.sh deploy/services/stackpi-pg-snapshot.service \
        deploy/services/stackpi-pg-snapshot.timer deploy/scripts/setup-pg-memcluster.sh \
        scripts/tests/test_snapshot_script.sh
git commit -m "feat(deploy): env-configurable pg snapshots; platform deps via unit drop-ins"
```

---

### Task 3: install.sh platform support

**Files:**
- Modify: `deploy/install.sh` (touches lines 20-30, 33-77, 123-125, 146-157; adds a ufw section)

**Interfaces:**
- Consumes: `platform_init` / `platform_guard` / `platform_persist` / `is_pi` / `is_ubuntu` / `is_windows` / `is_laptop` and print helpers from `deploy/lib/platform.sh` (Task 1).
- Produces: `/etc/stackpi/platform` persisted on every successful run (bootstrap runs install.sh first, so this file exists before deploy.sh needs it).

- [ ] **Step 1: Wire in the lib (top of file)**

In `deploy/install.sh`, replace the whole `Helpers` section (lines 13-23: the three `info/ok/fail` definitions and the EUID check) with:

```bash
###############################################################################
# Platform + helpers
###############################################################################

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/platform.sh
source "$SCRIPT_DIR/lib/platform.sh"
platform_init "$@"          # resolves STACKPI_PLATFORM (flag > persisted > pi)

if [[ $EUID -ne 0 ]]; then
  fail "This script must be run as root (use sudo)."
fi

platform_guard              # abort on host/platform mismatch
platform_persist            # record to /etc/stackpi/platform
info "Installing for platform: $STACKPI_PLATFORM"
```

Also update the usage comment at the top (line 8) to:

```bash
# Usage:  sudo bash deploy/install.sh [--pi|--ubuntu|--windows]   (default: --pi)
```

- [ ] **Step 2: Split the package list**

Replace the single `PACKAGES=(...)` array (lines 33-74) and the install call (lines 76-78) with:

```bash
# Packages installed on every platform.
PACKAGES_COMMON=(
  # Python
  python3
  python3-venv
  python3-pip

  # Node / npm for the portal are installed separately below (NodeSource
  # Node 20 LTS) — distro apt nodejs is too old for Next.js 16.

  # PostgreSQL — on the Pi this Debian cluster is later disabled by
  # setup-pg-memcluster.sh in favor of the tmpfs cluster; on laptops the
  # stock service IS the database (setup-pg-disk.sh).
  postgresql
  postgresql-contrib

  # MQTT (clients only — broker is hosted elsewhere)
  mosquitto-clients

  # Audio feedback (app/audio.py): players for the alert/error/info sounds
  # and ffmpeg to transcode uploaded mp3/ogg to WAV.
  alsa-utils          # aplay
  pulseaudio-utils    # paplay (PipeWire pulse-compat)
  ffmpeg

  # General utilities
  curl
  ca-certificates
  gnupg
  git
  unzip
)

# Pi-only: kiosk compositor + boot splash. Laptops keep their desktop and
# have no boot-image support — never install these there.
PACKAGES_PI=(
  # Kiosk display (Wayland compositor). Sway gives us multi-output support
  # (PITFT50 + secondary HDMI). Cage stays installed as a fallback for
  # single-output debugging.
  cage
  sway

  # Boot splash — plymouth replaces console text with our logo between
  # kernel handoff and userland services. `plymouth-themes` ships the
  # base themes; our custom 'stackpi' theme is installed by deploy.sh.
  plymouth
  plymouth-themes
)

PACKAGES=("${PACKAGES_COMMON[@]}")
if is_pi; then
  PACKAGES+=("${PACKAGES_PI[@]}" chromium)          # Pi OS package name
elif is_ubuntu; then
  PACKAGES+=(chromium-browser)                      # Ubuntu package name (snap-backed)
fi
# windows: no Linux browser — the fullscreen window runs on the Windows side.

info "Installing system packages (${STACKPI_PLATFORM})"
apt-get install -y "${PACKAGES[@]}"
ok "System packages installed"
```

- [ ] **Step 3: Fix the pgweb architecture**

Replace `PGWEB_ARCH="linux_arm64"` (line 124) with:

```bash
case "$(uname -m)" in
  aarch64|arm64) PGWEB_ARCH="linux_arm64" ;;
  x86_64)        PGWEB_ARCH="linux_amd64" ;;
  *) fail "unsupported architecture for pgweb: $(uname -m)" ;;
esac
```

- [ ] **Step 4: Gate the timesyncd drop-in to non-WSL**

Wrap the existing NTP block (lines 146-157, from `TIMESYNCD_DROPIN_DIR=` through the closing `fi`) in:

```bash
# Under WSL the Windows host owns the clock — systemd-timesyncd is not
# authoritative there, so don't pretend to configure it.
if ! is_windows; then
  ... existing block unchanged ...
fi
```

- [ ] **Step 5: Add a ufw section (ubuntu only)**

After the NTP block and before the `Summary` section, insert:

```bash
###############################################################################
# Firewall (ubuntu laptops)
###############################################################################
# Readers POST scans to this device on port 80; 8000/8081 are LAN admin
# (api / pgweb). Ubuntu desktops may ship with ufw enabled — open our ports.
# Pi images don't run ufw, and on windows the firewall is Windows-side
# (install-windows.ps1).

if is_ubuntu && command -v ufw &>/dev/null && ufw status | grep -q "Status: active"; then
  info "Opening firewall ports (ufw)"
  ufw allow 80/tcp
  ufw allow 8000/tcp
  ufw allow 8081/tcp
  ok "ufw rules added (80, 8000, 8081)"
fi
```

- [ ] **Step 6: Verify parse-before-root ordering and lint**

Run (on the dev Mac, as a non-root user):

```bash
bash -n deploy/install.sh
shellcheck deploy/install.sh
bash deploy/install.sh --bogus; echo "rc=$?"        # expect usage + rc=2
bash deploy/install.sh --ubuntu; echo "rc=$?"       # expect "must be run as root" + rc=1
```

Expected: syntax + lint clean; `--bogus` exits 2 **before** the root check; `--ubuntu` reaches the root check (proves parsing runs first).

- [ ] **Step 7: Commit**

```bash
git add deploy/install.sh
git commit -m "feat(deploy): platform-aware install.sh (package split, pgweb arch, ufw, WSL clock)"
```

---

### Task 4: Laptop database setup (`setup-pg-disk.sh`)

**Files:**
- Create: `deploy/scripts/setup-pg-disk.sh`

**Interfaces:**
- Consumes: lib functions (Task 1); env-file contract + generic snapshot units (Task 2); the same role/db SQL used by `stackpi-pg-bootstrap.sh:81-91`.
- Produces: running stock Postgres with `csg` role + `stackpi` db; `/etc/stackpi/stackpi.env` (laptop values); enabled `stackpi-pg-snapshot.timer`. `bootstrap.sh` (Task 6) calls this as step 4 on laptops.

- [ ] **Step 1: Write the script**

Create `deploy/scripts/setup-pg-disk.sh`:

```bash
#!/usr/bin/env bash
# Laptop (ubuntu / windows-WSL) Postgres setup — stock on-disk cluster.
# Counterpart to setup-pg-memcluster.sh: laptops have SSDs, so they skip the
# tmpfs RAM cluster + restore-on-boot entirely and run normal durable
# Postgres. Snapshots become plain scheduled backups to a folder.
#
# Idempotent. Run as root:
#   sudo bash deploy/scripts/setup-pg-disk.sh --ubuntu   (or --windows)

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=../lib/platform.sh
source "$REPO_DIR/deploy/lib/platform.sh"
platform_init "$@"

if [[ $EUID -ne 0 ]]; then
  fail "Run as root (sudo bash deploy/scripts/setup-pg-disk.sh --ubuntu|--windows)"
fi
is_laptop || fail "setup-pg-disk.sh is for --ubuntu/--windows; the Pi uses setup-pg-memcluster.sh"

if is_windows; then
  # On the Windows drive so backups survive a WSL distro reset/reinstall.
  SNAP_DIR=/mnt/c/StackPI/snapshots
else
  SNAP_DIR=/var/lib/stackpi/snapshots
fi
SNAP_KEEP=288   # 288 × 5 min ≈ 24 h of history — disk is plentiful on laptops

info "Enabling stock postgresql service"
systemctl enable --now postgresql
ok "postgresql enabled + running"

info "Creating csg role + stackpi database (if missing)"
sudo -u postgres psql -v ON_ERROR_STOP=0 <<'SQL'
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'csg') THEN
    CREATE ROLE csg WITH LOGIN PASSWORD 'csg' SUPERUSER;
  END IF;
END $$;
SQL
sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='stackpi'" \
  | grep -q 1 \
  || sudo -u postgres createdb -O csg stackpi
ok "csg role + stackpi database present"

info "Preparing snapshot folder: $SNAP_DIR"
mkdir -p "$SNAP_DIR"
# The snapshot script writes dumps as root (stdout redirect), so folder
# ownership is not load-bearing. chown can fail on drvfs — warn, don't die.
chown postgres:postgres "$SNAP_DIR" 2>/dev/null \
  || warn "could not chown $SNAP_DIR (expected on /mnt/c) — snapshots still work"
ok "snapshot folder ready"

info "Writing /etc/stackpi/stackpi.env (snapshot config)"
mkdir -p /etc/stackpi
{ echo "SNAP_DIR=$SNAP_DIR"; echo "SNAP_KEEP=$SNAP_KEEP"; } > /etc/stackpi/stackpi.env
chmod 0644 /etc/stackpi/stackpi.env
ok "stackpi.env written"

info "Installing snapshot script + units"
install -m 0755 "$REPO_DIR/deploy/scripts/stackpi-pg-snapshot.sh" /usr/local/sbin/
install -m 0644 "$REPO_DIR/deploy/services/stackpi-pg-snapshot.service" /etc/systemd/system/
install -m 0644 "$REPO_DIR/deploy/services/stackpi-pg-snapshot.timer"   /etc/systemd/system/
# Laptop drop-in: snapshot depends on the stock cluster (the Pi drop-in,
# installed by setup-pg-memcluster.sh, points at stackpi-postgresql instead).
install -d -m 0755 /etc/systemd/system/stackpi-pg-snapshot.service.d
cat > /etc/systemd/system/stackpi-pg-snapshot.service.d/stackpi-laptop.conf <<'EOF'
[Unit]
Requires=postgresql.service
After=postgresql.service
EOF
systemctl daemon-reload
systemctl enable --now stackpi-pg-snapshot.timer
ok "snapshot timer enabled"

info "Sanity check"
sudo -u postgres psql -d stackpi -c "SELECT current_database(), current_user, version();" || true

info "Laptop DB setup complete"
```

- [ ] **Step 2: Lint + parse check**

Run:

```bash
bash -n deploy/scripts/setup-pg-disk.sh
shellcheck deploy/scripts/setup-pg-disk.sh
bash deploy/scripts/setup-pg-disk.sh --bogus; echo "rc=$?"    # expect rc=2
bash deploy/scripts/setup-pg-disk.sh --ubuntu; echo "rc=$?"   # expect root error, rc=1
```

Expected: clean lint; rc values as annotated.

- [ ] **Step 3: Commit**

```bash
git add deploy/scripts/setup-pg-disk.sh
git commit -m "feat(deploy): setup-pg-disk.sh — stock on-disk Postgres + folder snapshots for laptops"
```

---

### Task 5: Laptop autostart (`setup-autostart.sh`)

**Files:**
- Create: `deploy/scripts/setup-autostart.sh`

**Interfaces:**
- Consumes: lib functions (Task 1). Chromium on Ubuntu is installed by Task 3 as `chromium-browser`.
- Produces: `~<operator>/.config/autostart/stackpi.desktop` on ubuntu; explanatory no-op on windows. `bootstrap.sh` (Task 6) calls this as step 6 on laptops.

- [ ] **Step 1: Write the script**

Create `deploy/scripts/setup-autostart.sh`:

```bash
#!/usr/bin/env bash
# Laptop display setup — opens the StackPI portal fullscreen at login.
# Counterpart to setup-kiosk.sh: laptops keep their normal desktop (no sway,
# no display-manager changes, no plymouth). Fullscreen, not kiosk mode, so
# the operator can Alt-Tab to other work.
#
# Idempotent. Run as root:
#   sudo bash deploy/scripts/setup-autostart.sh --ubuntu   (or --windows)

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=../lib/platform.sh
source "$REPO_DIR/deploy/lib/platform.sh"
platform_init "$@"

if [[ $EUID -ne 0 ]]; then
  fail "Run as root (sudo bash deploy/scripts/setup-autostart.sh --ubuntu|--windows)"
fi
is_laptop || fail "setup-autostart.sh is for --ubuntu/--windows; the Pi uses setup-kiosk.sh"

if is_windows; then
  info "Windows platform: autostart lives on the Windows side"
  echo "  install-windows.ps1 drops a Startup shortcut (Edge fullscreen to http://localhost)."
  echo "  Nothing to do inside WSL."
  exit 0
fi

# The desktop session belongs to the human operator (whoever ran sudo), not
# to the csg service user — csg never logs into the desktop.
AUTOSTART_USER="${SUDO_USER:-csg}"
HOME_DIR="$(getent passwd "$AUTOSTART_USER" | cut -d: -f6)"
[[ -n "$HOME_DIR" ]] || fail "cannot resolve home directory for user '$AUTOSTART_USER'"
AUTOSTART_DIR="$HOME_DIR/.config/autostart"

info "Installing login autostart entry for '$AUTOSTART_USER'"
install -d -o "$AUTOSTART_USER" -g "$AUTOSTART_USER" -m 0755 \
  "$HOME_DIR/.config" "$AUTOSTART_DIR"
cat > "$AUTOSTART_DIR/stackpi.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=StackPI
Comment=StackPI portal (fullscreen at login)
Exec=chromium-browser --start-fullscreen http://localhost
X-GNOME-Autostart-enabled=true
EOF
chown "$AUTOSTART_USER:$AUTOSTART_USER" "$AUTOSTART_DIR/stackpi.desktop"
chmod 0644 "$AUTOSTART_DIR/stackpi.desktop"
ok "autostart entry: $AUTOSTART_DIR/stackpi.desktop"

info "Autostart setup complete (takes effect at next login)"
```

- [ ] **Step 2: Lint + parse check**

Run:

```bash
bash -n deploy/scripts/setup-autostart.sh
shellcheck deploy/scripts/setup-autostart.sh
bash deploy/scripts/setup-autostart.sh --pi; echo "rc=$?"   # expect root error rc=1 (root check precedes laptop check)
```

Expected: clean lint; rc=1.

- [ ] **Step 3: Commit**

```bash
git add deploy/scripts/setup-autostart.sh
git commit -m "feat(deploy): setup-autostart.sh — fullscreen portal at login on laptops"
```

---

### Task 6: bootstrap.sh platform dispatch

**Files:**
- Modify: `deploy/bootstrap.sh` (header comment 1-20; adds arg parsing after line 29; changes steps 3, 4, 6, and the reboot block)

**Interfaces:**
- Consumes: nothing from the lib — **bootstrap.sh is curl-piped before the repo exists, so it cannot source `deploy/lib/platform.sh`**; it inlines its own minimal parsing and keeps its existing print helpers. Calls: `install.sh --<platform>` (Task 3), `setup-pg-disk.sh --<platform>` (Task 4), `setup-autostart.sh --<platform>` (Task 5).
- Produces: fully installed device; the flag convention `curl ... | bash -s -- --ubuntu`.

- [ ] **Step 1: Add platform parsing**

In `deploy/bootstrap.sh`, insert after the helper definitions (after line 29, before the preconditions comment):

```bash
# --- platform ----------------------------------------------------------------
# bootstrap.sh is curl-piped before the repo exists, so it can't source
# deploy/lib/platform.sh — this minimal parser must stay in sync with it.
PLATFORM=pi
for arg in "$@"; do
  case "$arg" in
    --pi)        PLATFORM=pi ;;
    --ubuntu)    PLATFORM=ubuntu ;;
    --windows)   PLATFORM=windows ;;
    --platform=pi|--platform=ubuntu|--platform=windows) PLATFORM="${arg#--platform=}" ;;
    *) echo "unknown argument: $arg (expected --pi | --ubuntu | --windows)" >&2; exit 2 ;;
  esac
done
```

Update the usage comment (lines 10-11) to:

```bash
# Usage (recommended — fetch over HTTPS, then run):
#   curl -fsSL https://raw.githubusercontent.com/encondata/StackPI/main/deploy/bootstrap.sh | bash -s -- --pi
#   (platform flag: --pi [default] | --ubuntu | --windows; --windows is passed
#    automatically by deploy/install-windows.ps1, which runs this inside WSL)
```

- [ ] **Step 2: Pass the platform to install.sh (step 3)**

Change line 68 from `sudo bash "$TARGET_DIR/deploy/install.sh"` to:

```bash
sudo bash "$TARGET_DIR/deploy/install.sh" "--$PLATFORM"
```

- [ ] **Step 3: Dispatch the database step (step 4)**

Replace the whole step-4 block (lines 70-78) with:

```bash
# --- 4. database -------------------------------------------------------------
# pi:      RAM mem-cluster + USB snapshots (needs the USB drive at /dev/sda1)
# laptops: stock on-disk Postgres + folder snapshots
if [[ "${SKIP_DB:-0}" == "1" ]]; then
  warn "SKIP_DB=1 — skipping database setup. The 'stackpi' database will not"
  warn "exist yet, so deploy.sh migrations and the API won't be functional"
  if [[ "$PLATFORM" == "pi" ]]; then
    warn "until you run: sudo bash $TARGET_DIR/deploy/scripts/setup-pg-memcluster.sh"
  else
    warn "until you run: sudo bash $TARGET_DIR/deploy/scripts/setup-pg-disk.sh --$PLATFORM"
  fi
elif [[ "$PLATFORM" == "pi" ]]; then
  info "Setting up RAM Postgres mem-cluster (needs the USB snapshot drive at /dev/sda1)"
  sudo bash "$TARGET_DIR/deploy/scripts/setup-pg-memcluster.sh"
else
  info "Setting up on-disk Postgres + folder snapshots"
  sudo bash "$TARGET_DIR/deploy/scripts/setup-pg-disk.sh" "--$PLATFORM"
fi
```

- [ ] **Step 4: Dispatch the display step (step 6)**

Replace the step-6 block (lines 86-92) with:

```bash
# --- 6. display --------------------------------------------------------------
if [[ "${SKIP_KIOSK:-0}" == "1" ]]; then
  warn "SKIP_KIOSK=1 — not setting up the display. Set up later with:"
  if [[ "$PLATFORM" == "pi" ]]; then
    warn "  sudo bash $TARGET_DIR/deploy/scripts/setup-kiosk.sh"
  else
    warn "  sudo bash $TARGET_DIR/deploy/scripts/setup-autostart.sh --$PLATFORM"
  fi
elif [[ "$PLATFORM" == "pi" ]]; then
  info "Setting up the kiosk display (groups, multi-user target, disable desktop, enable sway)"
  sudo KIOSK_USER="$RUN_USER" bash "$TARGET_DIR/deploy/scripts/setup-kiosk.sh"
else
  info "Setting up login autostart (fullscreen portal)"
  sudo bash "$TARGET_DIR/deploy/scripts/setup-autostart.sh" "--$PLATFORM"
fi
```

- [ ] **Step 5: Gate the reboot to Pi**

Replace the reboot block (lines 98-112) with:

```bash
# Pi only: reboot for the cleanest first start of the kiosk display. Laptops
# don't take over the display, so their services are simply live now (and a
# reboot inside WSL would be meaningless anyway).
if [[ "$PLATFORM" != "pi" ]]; then
  ok "Services are live — open http://localhost (portal) to verify."
elif [[ "${SKIP_REBOOT:-0}" == "1" ]]; then
  cat <<EOF

SKIP_REBOOT=1 — not rebooting. Reboot when ready for the cleanest kiosk start:
  sudo reboot
EOF
else
  # Refresh the sudo timestamp so the reboot doesn't prompt after a long build.
  sudo -v || true
  warn "Rebooting in 10s for a clean kiosk start — press Ctrl-C to cancel."
  sleep 10
  sudo reboot
fi
```

- [ ] **Step 6: Lint + parse check**

Run:

```bash
bash -n deploy/bootstrap.sh
shellcheck deploy/bootstrap.sh
bash deploy/bootstrap.sh --bogus; echo "rc=$?"   # expect rc=2 (parse precedes all checks)
```

Expected: clean; rc=2.

- [ ] **Step 7: Commit**

```bash
git add deploy/bootstrap.sh
git commit -m "feat(deploy): bootstrap.sh platform dispatch (db, display, reboot gating)"
```

---

### Task 7: deploy.sh platform gating

**Files:**
- Modify: `deploy/deploy.sh` (helpers 21-23; kiosk assets 133-144; plymouth 146-195)

**Interfaces:**
- Consumes: lib functions (Task 1); persisted `/etc/stackpi/platform` (written by install.sh, Task 3 — always present before deploy.sh runs, on all platforms, because bootstrap runs install first; existing Pis get it on their next `install.sh`/flag-free run, and until then the lib defaults to `pi`, which is correct for them).
- Produces: platform-correct deploys, including via the in-app updater (`stackpi-update.sh` invokes this same file with no flags — the persisted file carries the platform).

- [ ] **Step 1: Wire in the lib**

Replace the `Helpers` section's three print functions (lines 21-23) with:

```bash
# shellcheck source=lib/platform.sh
source "$REPO_DIR/deploy/lib/platform.sh"
platform_init "$@"   # no flag normally — reads /etc/stackpi/platform (default pi)
```

(The `info/ok/fail` helpers now come from the lib. Keep the `asuser` block that follows unchanged.) Update the usage comment (line 7) to:

```bash
# Usage:  bash deploy/deploy.sh [--pi|--ubuntu|--windows]
#         (flag optional — normally read from /etc/stackpi/platform)
```

- [ ] **Step 2: Gate the kiosk assets, keep sounds common**

The current "Install kiosk assets" section (lines 133-144) mixes Pi kiosk files with the audio sounds every platform needs. Replace it with:

```bash
###############################################################################
# Install kiosk assets (sway config + launcher) — Pi only
###############################################################################

if is_pi; then
  info "Installing kiosk assets"
  sudo install -d -m 0755 /etc/stackpi
  sudo install -m 0644 "$REPO_DIR/deploy/sway/sway-kiosk.conf" /etc/stackpi/sway-kiosk.conf
  sudo install -m 0644 "$REPO_DIR/deploy/assets/stackpi-logo.png" /etc/stackpi/stackpi-logo.png
  sudo install -m 0755 "$REPO_DIR/deploy/scripts/stackpi-kiosk-launch.sh" /usr/local/bin/
  ok "kiosk assets installed"
fi

###############################################################################
# Install audio-feedback sounds (all platforms)
###############################################################################
# Played by the API's app/audio.py. Owned by the API service user (csg) so
# the Audio config page's drag-and-drop upload can write here.

info "Installing sounds"
sudo install -d -m 0755 /etc/stackpi/sounds
sudo install -m 0644 "$REPO_DIR/deploy/assets/sounds/"*.wav /etc/stackpi/sounds/
sudo chown -R csg:csg /etc/stackpi/sounds
ok "sounds installed"
```

- [ ] **Step 3: Gate the plymouth section**

Wrap the entire plymouth section body (lines 160-195, from `info "Installing plymouth boot splash"` through the closing `fi` of the `PLYMOUTH_SET` check) in a Pi gate, and add a comment:

```bash
# Boot splash is Pi-only: laptops don't support our boot images and keep
# their stock boot experience.
if is_pi; then
  ... existing plymouth block unchanged ...
fi
```

- [ ] **Step 4: Lint + parse check**

Run:

```bash
bash -n deploy/deploy.sh
shellcheck deploy/deploy.sh
bash deploy/deploy.sh --bogus; echo "rc=$?"   # expect rc=2
```

Expected: clean; rc=2. (Don't run deploy.sh for real on the Mac — it would try git pull + venv builds; the rc=2 exit happens at parse time, before any of that.)

- [ ] **Step 5: Commit**

```bash
git add deploy/deploy.sh
git commit -m "feat(deploy): platform-gate plymouth + kiosk assets in deploy.sh"
```

---

### Task 8: Windows wrapper (`deploy/install-windows.ps1`)

**Files:**
- Create: `deploy/install-windows.ps1`

**Interfaces:**
- Consumes: `bootstrap.sh --windows` (Task 6) inside the distro; repo URL convention from bootstrap.sh (`https://github.com/encondata/StackPI.git`).
- Produces: a laptop where the WSL distro + services start at machine boot, port 80 is reachable from the LAN, and Edge opens the portal fullscreen at login.

- [ ] **Step 1: Write the script**

Create `deploy/install-windows.ps1`:

```powershell
#Requires -RunAsAdministrator
<#
StackPI Windows installer — provisions a hardened WSL2 Ubuntu distro and
installs StackPI inside it, then wires up boot/keep-alive/firewall/power so
the station stays up for days.

Windows 11 22H2+ (build 22621) only — older builds lack mirrored WSL
networking, which is how the FX9600 readers reach port 80 on this laptop.

Idempotent: safe to re-run (and a re-run IS required if `wsl --install`
asks for a reboot on first run).

Usage (Administrator PowerShell, from the repo or a downloaded copy):
  powershell -ExecutionPolicy Bypass -File install-windows.ps1
#>
[CmdletBinding()]
param(
    [string]$Distro  = "Ubuntu-24.04",
    [string]$RepoUrl = "https://github.com/encondata/StackPI.git",
    [string]$Branch  = "main"
)

$ErrorActionPreference = "Stop"
function Info($m) { Write-Host ""; Write-Host ">>> $m" -ForegroundColor Blue }
function Ok($m)   { Write-Host "  + $m" -ForegroundColor Green }
function Fail($m) { Write-Host "  x $m" -ForegroundColor Red; exit 1 }

# --- 1. Version gate --------------------------------------------------------
Info "Checking Windows version"
$build = [int](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuildNumber
if ($build -lt 22621) {
    Fail "Windows 11 22H2+ (build 22621) required; this is build $build. Mirrored WSL networking needs it."
}
Ok "Windows build $build"

# --- 2. .wslconfig: mirrored networking + never idle-terminate ---------------
Info "Configuring .wslconfig (mirrored networking, no idle shutdown)"
$wslConfigPath = Join-Path $env:USERPROFILE ".wslconfig"
$desired = "[wsl2]`nnetworkingMode=mirrored`nvmIdleTimeout=-1`n"
if (Test-Path $wslConfigPath) {
    $existing = Get-Content $wslConfigPath -Raw
    if ($existing -notmatch 'networkingMode\s*=\s*mirrored') {
        Fail ".wslconfig exists but lacks StackPI settings. Merge these lines into it, then re-run:`n$desired"
    }
    Ok ".wslconfig already configured"
} else {
    Set-Content -Path $wslConfigPath -Value $desired -Encoding ascii
    Ok ".wslconfig written"
}

# --- 3. WSL2 + distro ---------------------------------------------------------
Info "Ensuring WSL2 distro '$Distro'"
$installed = @()
try { $installed = (wsl.exe --list --quiet) -replace "`0", "" | Where-Object { $_ } } catch {}
if ($installed -notcontains $Distro) {
    Info "Installing $Distro — if Windows asks to reboot, reboot and RE-RUN this script"
    wsl.exe --install -d $Distro --no-launch
    if ($LASTEXITCODE -ne 0) { Fail "wsl --install failed (rc=$LASTEXITCODE). Reboot and re-run if WSL was just enabled." }
    # --no-launch skips the interactive first-run user-creation prompt; we
    # create the csg user ourselves below and set it as default via wsl.conf.
}
Ok "$Distro present"

# --- 4. csg user + wsl.conf (systemd, default user, drvfs metadata) ----------
Info "Configuring distro (csg user, systemd, drvfs metadata)"
wsl.exe -d $Distro -u root -- bash -c "id -u csg >/dev/null 2>&1 || (useradd -m -s /bin/bash csg && usermod -aG sudo csg)"
if ($LASTEXITCODE -ne 0) { Fail "could not create csg user in $Distro" }
# Passwordless sudo: bootstrap.sh needs sudo and there's no interactive TTY here.
wsl.exe -d $Distro -u root -- bash -c "printf 'csg ALL=(ALL) NOPASSWD:ALL\n' > /etc/sudoers.d/csg && chmod 0440 /etc/sudoers.d/csg"
$wslConfScript = @'
cat > /etc/wsl.conf <<'EOF'
[boot]
systemd=true

[user]
default=csg

[automount]
options="metadata"
EOF
'@
wsl.exe -d $Distro -u root -- bash -c $wslConfScript
if ($LASTEXITCODE -ne 0) { Fail "could not write /etc/wsl.conf" }
Ok "distro configured"

Info "Restarting WSL to apply systemd + mirrored networking"
wsl.exe --shutdown
Start-Sleep -Seconds 3
wsl.exe -d $Distro -u root -- systemctl is-system-running --wait | Out-Null
Ok "systemd is up inside $Distro"

# --- 5. Keep-alive scheduled task at machine boot -----------------------------
Info "Registering boot-time keep-alive task"
$action    = New-ScheduledTaskAction -Execute "wsl.exe" -Argument "-d $Distro --exec /bin/true"
$trigger   = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType S4U -RunLevel Highest
Register-ScheduledTask -TaskName "StackPI WSL keep-alive" -Action $action -Trigger $trigger `
    -Principal $principal -Force | Out-Null
Ok "task 'StackPI WSL keep-alive' registered (starts the distro at boot; vmIdleTimeout=-1 keeps it up)"

# --- 6. Firewall ---------------------------------------------------------------
Info "Opening firewall (80 readers; 8000/8081 LAN admin)"
foreach ($port in 80, 8000, 8081) {
    $name = "StackPI $port"
    if (-not (Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $name -Direction Inbound -Action Allow `
            -Protocol TCP -LocalPort $port | Out-Null
    }
}
# Mirrored mode routes inbound through the Hyper-V firewall too — allow it.
Set-NetFirewallHyperVVMSetting -Name '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}' `
    -DefaultInboundAction Allow
Ok "firewall rules in place"

# --- 7. Power hardening ---------------------------------------------------------
Info "Disabling sleep/hibernate on AC (a sleeping laptop is a dead station)"
powercfg /change standby-timeout-ac 0
powercfg /change hibernate-timeout-ac 0
powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 0   # lid close on AC: do nothing
powercfg /setactive SCHEME_CURRENT
Ok "power settings hardened (AC)"

# --- 8. Bootstrap StackPI inside the distro -------------------------------------
Info "Running StackPI bootstrap inside $Distro (this builds everything — takes a while)"
$bootstrap = "set -e; sudo apt-get update -y >/dev/null; sudo apt-get install -y git curl >/dev/null; " +
             "if [ ! -d /home/csg/StackPI_v2/.git ]; then git clone --branch $Branch $RepoUrl /home/csg/StackPI_v2; fi; " +
             "bash /home/csg/StackPI_v2/deploy/bootstrap.sh --windows"
wsl.exe -d $Distro -u csg --cd /home/csg -- bash -c $bootstrap
if ($LASTEXITCODE -ne 0) { Fail "bootstrap failed inside $Distro (rc=$LASTEXITCODE) — see output above" }
Ok "StackPI installed inside $Distro"

# --- 9. Fullscreen portal at login ----------------------------------------------
Info "Installing Startup shortcut (Edge fullscreen portal)"
$startupDir = [Environment]::GetFolderPath('Startup')
Set-Content -Path (Join-Path $startupDir "StackPI.cmd") `
    -Value 'start "" msedge --start-fullscreen http://localhost' -Encoding ascii
Ok "Startup shortcut written"

Info "Install complete"
Write-Host ""
Write-Host "Verify: reboot the laptop, do NOT log in, wait ~2 min, then from another"
Write-Host "machine:  curl http://<this-laptop-ip>/  — the portal should answer."
```

- [ ] **Step 2: Syntax check**

On the Mac, if PowerShell is available (`command -v pwsh`), run:

```bash
pwsh -NoProfile -Command '[void][System.Management.Automation.Language.Parser]::ParseFile("deploy/install-windows.ps1", [ref]$null, [ref]$errs); $errs | ForEach-Object { $_.Message }; exit ($errs.Count)'
```

Expected: no output, exit 0. If `pwsh` is not installed, note it in the commit message and rely on the Windows-laptop matrix test (Task 10); do not skip silently.

- [ ] **Step 3: Commit**

```bash
git add deploy/install-windows.ps1
git commit -m "feat(deploy): install-windows.ps1 — hardened WSL2 provisioning for laptop stations"
```

---

### Task 9: Documentation

**Files:**
- Modify: `deploy/README.md` (whole file — currently a stale "Planned contents" stub)
- Modify: `docs/OPERATIONS.md` (the install section, around lines 15-38)

**Interfaces:**
- Consumes: the finished flag/flow conventions from Tasks 1-8.
- Produces: operator-facing install instructions per platform.

- [ ] **Step 1: Rewrite deploy/README.md**

Replace its full contents with:

```markdown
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

**Pi / Ubuntu laptop** (as the `csg`-equivalent sudo user):

    curl -fsSL https://raw.githubusercontent.com/encondata/StackPI/main/deploy/bootstrap.sh | bash -s -- --pi
    curl -fsSL https://raw.githubusercontent.com/encondata/StackPI/main/deploy/bootstrap.sh | bash -s -- --ubuntu

**Windows 11 laptop (22H2+)** — Administrator PowerShell:

    powershell -ExecutionPolicy Bypass -File install-windows.ps1

`install-windows.ps1` provisions a hardened WSL2 Ubuntu distro (mirrored
networking, systemd, boot keep-alive task, firewall, AC power hardening) and
runs `bootstrap.sh --windows` inside it.

## Contents

- `bootstrap.sh` — one-shot fresh-device provisioning (curl-pipeable)
- `install.sh` — system packages, Node 20, pgweb (root)
- `install-windows.ps1` — Windows-side WSL2 provisioning wrapper
- `deploy.sh` — repeatable app deploy: pull, build, units, migrations
- `scripts/` — per-concern setup + runtime scripts (DB, kiosk/autostart, updater)
- `services/` — systemd unit files
- `lib/platform.sh` — shared platform flag parsing + helpers
```

- [ ] **Step 2: Update docs/OPERATIONS.md install section**

Read the current section first (`docs/OPERATIONS.md` lines 1-60), then: keep the Pi content, add the two laptop paths (the bootstrap flags and `install-windows.ps1` usage exactly as in the README above), and note the snapshot locations per platform. Where the doc says the USB drive is required, scope that sentence to the Pi.

- [ ] **Step 3: Commit**

```bash
git add deploy/README.md docs/OPERATIONS.md
git commit -m "docs: platform-aware install instructions (pi/ubuntu/windows)"
```

---

### Task 10: Full verification sweep

**Files:**
- No new files — verification only.

**Interfaces:**
- Consumes: everything above.
- Produces: evidence the change is safe to roll out; a written device-matrix checklist for the parts that need real hardware.

- [ ] **Step 1: Lint everything**

```bash
shellcheck deploy/lib/platform.sh deploy/install.sh deploy/bootstrap.sh deploy/deploy.sh \
  deploy/scripts/*.sh scripts/tests/*.sh
```

Expected: zero findings.

- [ ] **Step 2: Run the unit suites**

```bash
bash scripts/tests/test_platform_lib.sh && bash scripts/tests/test_snapshot_script.sh
```

Expected: all pass.

- [ ] **Step 3: Arg-parse smoke on every entry point**

```bash
for s in deploy/install.sh deploy/bootstrap.sh deploy/deploy.sh \
         deploy/scripts/setup-pg-disk.sh deploy/scripts/setup-autostart.sh; do
  bash "$s" --bogus >/dev/null 2>&1; [[ $? -eq 2 ]] && echo "ok $s" || echo "FAIL $s"
done
```

Expected: five `ok` lines.

- [ ] **Step 4: Pi regression via test_deploy.sh (needs the test Pi)**

If the test Pi from `scripts/.env.test_deploy` is reachable: run `bash scripts/test_deploy.sh` (it invokes install.sh with **no flags** — this is exactly the backward-compat path). Expected: completes as before; on the Pi, `cat /etc/stackpi/platform` prints `pi`, and `systemctl list-timers | grep snapshot` still shows the timer. If no Pi is reachable, record that this step is pending hardware.

- [ ] **Step 5: Record the hardware matrix as a checklist in the plan**

The remaining verification needs real devices; check them off as hardware becomes available:

- [ ] Fresh Pi, flag-free bootstrap — byte-for-byte behavior match with today (kiosk, splash, USB snapshots)
- [ ] Fresh Ubuntu laptop, `bash -s -- --ubuntu` — services up, snapshots in `/var/lib/stackpi/snapshots`, fullscreen portal at next login, reader POST to :80 lands
- [ ] Fresh Win11 laptop, `install-windows.ps1` — reboot with **no login**, wait 2 min, `curl http://<ip>/` from another machine answers; snapshots appear in `C:\StackPI\snapshots`; Edge fullscreen portal at login
- [ ] Idempotency: re-run every script a second time on each device — all no-ops
- [ ] In-app updater on a laptop (Config → Update) — deploy.sh picks platform from `/etc/stackpi/platform`, skips plymouth/kiosk

- [ ] **Step 6: Final commit**

```bash
git add -A
git commit -m "chore(deploy): verification sweep for platform-aware install"
```
