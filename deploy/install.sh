#!/usr/bin/env bash
set -euo pipefail

# StackPI_v2 — Install Script
# Installs system-level dependencies on a fresh Raspberry Pi (Debian/Ubuntu).
# Run as root or with sudo.
#
# Usage:  sudo bash deploy/install.sh [--pi|--ubuntu|--windows]   (default: --pi)
#
# Add new entries to PACKAGES or the installer sections below as the
# project grows.

###############################################################################
# Platform + helpers
###############################################################################

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091  # sourced at runtime relative to this script
source "$SCRIPT_DIR/lib/platform.sh"
platform_init "$@"          # resolves STACKPI_PLATFORM (flag > persisted > pi)

if [[ $EUID -ne 0 ]]; then
  fail "This script must be run as root (use sudo)."
fi

platform_guard              # abort on host/platform mismatch
platform_persist            # record to /etc/stackpi/platform
info "Installing for platform: $STACKPI_PLATFORM"

###############################################################################
# System packages
###############################################################################

info "Updating apt package index"
apt-get update -y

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

###############################################################################
# Node.js 20 LTS  (for the portal — Next.js 16 needs Node >= 20.9)
###############################################################################
#
# Raspberry Pi OS / Debian Bookworm ships Node 18 in apt, which is too old to
# build the portal. Install Node 20 LTS from NodeSource (which bundles npm).
# Idempotent: skip only if a new-enough node AND npm are both present — some
# distro nodejs packages (e.g. Ubuntu 26.04's nodejs 22) ship WITHOUT npm.

info "Ensuring Node.js 20 LTS"

NODE_MAJOR_REQUIRED=20
node_major=0
if command -v node &>/dev/null; then
  node_major=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
fi

if [[ "$node_major" -ge "$NODE_MAJOR_REQUIRED" ]] && command -v npm &>/dev/null; then
  ok "Node.js $(node --version) + npm $(npm --version) already satisfy >= ${NODE_MAJOR_REQUIRED}"
else
  info "Provisioning NodeSource Node ${NODE_MAJOR_REQUIRED}.x apt repo (found: $(command -v node &>/dev/null && node --version || echo none))"
  # Deterministic, signature-verified install — we do NOT pipe a remote setup
  # script into a root shell. Instead, fetch the NodeSource signing key into a
  # dedicated keyring and pin the repo to it via signed-by, so apt itself
  # cryptographically verifies the nodejs package against that key. The only
  # network-trust step is the HTTPS key fetch; everything installed afterward
  # is apt-signature-verified.
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
  chmod 0644 /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_${NODE_MAJOR_REQUIRED}.x nodistro main" \
    > /etc/apt/sources.list.d/nodesource.list
  # Pin NodeSource above the distro archive. Without this, a distro nodejs
  # with a HIGHER version (Ubuntu 26.04 ships nodejs 22 — with no npm) beats
  # NodeSource 20 and the portal can't build. Priority > 1000 also lets apt
  # downgrade an already-installed distro nodejs to the NodeSource build.
  cat > /etc/apt/preferences.d/nodesource <<'EOF'
Package: nodejs
Pin: origin deb.nodesource.com
Pin-Priority: 1001
EOF
  chmod 0644 /etc/apt/preferences.d/nodesource
  apt-get update -y
  apt-get install -y --allow-downgrades nodejs
  command -v npm &>/dev/null \
    || fail "npm still missing after NodeSource install — check /etc/apt/preferences.d/nodesource pinning"
  ok "Node.js $(node --version) installed (npm $(npm --version))"
fi

###############################################################################
# pgweb  (lightweight PostgreSQL web UI)
###############################################################################

info "Installing pgweb"

PGWEB_VERSION="0.16.2"
case "$(uname -m)" in
  aarch64|arm64) PGWEB_ARCH="linux_arm64" ;;
  x86_64)        PGWEB_ARCH="linux_amd64" ;;
  *) fail "unsupported architecture for pgweb: $(uname -m)" ;;
esac
PGWEB_URL="https://github.com/sosedoff/pgweb/releases/download/v${PGWEB_VERSION}/pgweb_${PGWEB_ARCH}.zip"

# `pgweb --version` (not just command -v) so a binary for the wrong
# architecture — e.g. an arm64 pgweb left behind by a Pi-flavored install —
# is detected as broken and replaced instead of skipped.
if command -v pgweb &>/dev/null && pgweb --version &>/dev/null; then
  ok "pgweb already installed ($(pgweb --version))"
else
  TMP_DIR=$(mktemp -d)
  curl -fsSL "$PGWEB_URL" -o "${TMP_DIR}/pgweb.zip"
  unzip -o "${TMP_DIR}/pgweb.zip" -d "${TMP_DIR}"
  install -m 755 "${TMP_DIR}/pgweb_${PGWEB_ARCH}" /usr/local/bin/pgweb
  rm -rf "$TMP_DIR"
  ok "pgweb $(pgweb --version) installed"
fi

###############################################################################
# Enable + start system services
###############################################################################

info "Enabling system services"
systemctl enable --now postgresql
ok "postgresql enabled"

# --- NTP default: pool.ntp.org -------------------------------------------
# Under WSL the Windows host owns the clock — systemd-timesyncd is not
# authoritative there, so don't pretend to configure it.
if ! is_windows; then
  # Seed the StackPI timesyncd drop-in so fresh devices use pool.ntp.org rather
  # than the Debian pool. Skips if a drop-in already exists (operator override).
  TIMESYNCD_DROPIN_DIR=/etc/systemd/timesyncd.conf.d
  TIMESYNCD_DROPIN="$TIMESYNCD_DROPIN_DIR/stackpi.conf"
  if [[ ! -f "$TIMESYNCD_DROPIN" ]]; then
    mkdir -p "$TIMESYNCD_DROPIN_DIR"
    { printf '[Time]\n'; printf 'NTP=pool.ntp.org\n'; } > "$TIMESYNCD_DROPIN"
    chmod 0644 "$TIMESYNCD_DROPIN"
    systemctl restart systemd-timesyncd || true
    echo "[install] seeded NTP default pool.ntp.org"
  fi
fi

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

###############################################################################
# Summary
###############################################################################

info "Installed versions"
python3          --version
node             --version
npm              --version
psql             --version
pgweb            --version 2>/dev/null || echo "  pgweb: check manually"
# mosquitto_pub closes its help output as a stream — pipefail + head causes
# SIGPIPE (141) which would tank the script. Read with sed which fully drains.
{ mosquitto_pub --help 2>&1 || true; } | sed -n '1p'

info "Install complete"
