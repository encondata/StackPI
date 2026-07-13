#!/usr/bin/env bash
set -euo pipefail

# StackPI bootstrap — provision a fresh Raspberry Pi from scratch in one shot.
#
# Run as the kiosk user (csg), which has sudo. It will prompt for the sudo
# password where root is needed (sudo reads /dev/tty, so this works even when
# the script itself is piped from curl).
#
# Usage (recommended — fetch over HTTPS, then run):
#   curl -fsSL https://raw.githubusercontent.com/encondata/StackPI/main/deploy/bootstrap.sh | bash -s -- --pi
#   (platform flag: --pi [default] | --ubuntu | --windows; --windows is passed
#    automatically by deploy/install-windows.ps1, which runs this inside WSL)
#
# What it does:
#   1. ensure git is present
#   2. clone (or fast-forward) the repo into /home/csg/StackPI_v2
#      (laptops: creates the csg service user first; git runs as csg)
#   3. deploy/install.sh --<platform>          — system packages + Node 20 + pgweb (root)
#   4. pi: setup-pg-memcluster.sh (RAM Postgres + USB snapshots, needs USB at /dev/sda1)
#      laptops: setup-pg-disk.sh (stock on-disk Postgres + folder snapshots)
#   5. deploy/deploy.sh                        — build api/engine/portal, services, migrations
#   6. pi: setup-kiosk.sh (sway kiosk takeover)
#      laptops: setup-autostart.sh (fullscreen portal at login)
#
# Overridable via env: REPO_URL, BRANCH, TARGET_DIR, SKIP_DB=1 (skip step 4).

REPO_URL="${REPO_URL:-https://github.com/encondata/StackPI.git}"
BRANCH="${BRANCH:-main}"
TARGET_DIR="${TARGET_DIR:-/home/csg/StackPI_v2}"

info()  { printf '\n\033[1;34m>>> %s\033[0m\n' "$1"; }
ok()    { printf '\033[1;32m  ✓ %s\033[0m\n' "$1"; }
warn()  { printf '\033[1;33m  ! %s\033[0m\n' "$1"; }
fail()  { printf '\033[1;31m  ✗ %s\033[0m\n' "$1"; exit 1; }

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

# --- preconditions ---------------------------------------------------------
if [[ $EUID -eq 0 ]]; then
  fail "Run as the 'csg' kiosk user (not root) — this script uses sudo where it needs root."
fi

RUN_USER="$(id -un)"
if ! sudo -v; then
  fail "This user needs sudo. Add '$RUN_USER' to the sudo group and re-run."
fi

if [[ "$PLATFORM" == "pi" ]]; then
  if [[ "$RUN_USER" != "csg" ]]; then
    warn "Running as '$RUN_USER', but the systemd units are hardcoded to user 'csg'"
    warn "and ${TARGET_DIR}. Continue only if you've adjusted those, or set TARGET_DIR."
  fi
else
  # Laptops: the operator runs bootstrap as their own sudo user; the csg
  # service user (which owns the repo and runs the services) is created here.
  if ! id -u csg &>/dev/null; then
    info "Creating service user 'csg'"
    sudo useradd -m -s /bin/bash csg
    ok "csg user created"
  fi
fi

# --- 1. git ----------------------------------------------------------------
if ! command -v git &>/dev/null; then
  info "Installing git"
  sudo apt-get update -y
  sudo apt-get install -y git
fi
ok "git present"

# Pi: the operator IS csg, so plain git works. Laptops: the repo belongs to
# the csg service user — run git as csg so ownership stays correct.
if [[ "$PLATFORM" == "pi" ]]; then
  asrepo() { "$@"; }
else
  asrepo() { sudo -u csg "$@"; }
fi

# --- 2. clone or update ----------------------------------------------------
if [[ -d "$TARGET_DIR/.git" ]]; then
  info "Updating existing checkout at $TARGET_DIR"
  asrepo git -C "$TARGET_DIR" fetch --prune origin "$BRANCH"
  asrepo git -C "$TARGET_DIR" checkout "$BRANCH"
  asrepo git -C "$TARGET_DIR" pull --ff-only origin "$BRANCH"
else
  info "Cloning $REPO_URL ($BRANCH) → $TARGET_DIR"
  asrepo git clone --branch "$BRANCH" "$REPO_URL" "$TARGET_DIR"
fi
ok "Repository ready at $TARGET_DIR"

# --- 3. system install -----------------------------------------------------
info "Running install.sh (system packages, Node 20, pgweb)"
sudo bash "$TARGET_DIR/deploy/install.sh" "--$PLATFORM"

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

# --- 5. app deploy ---------------------------------------------------------
# We already synced the repo above, so tell deploy.sh not to git pull again.
info "Running deploy.sh (build api/engine/portal, install services, migrations)"
if [[ "$PLATFORM" == "pi" ]]; then
  SKIP_GIT_PULL=1 bash "$TARGET_DIR/deploy/deploy.sh"
else
  # Root mode: deploy.sh drops build/git steps to the repo owner (csg) via
  # runuser — the operator's own account never touches the csg-owned tree.
  sudo SKIP_GIT_PULL=1 bash "$TARGET_DIR/deploy/deploy.sh"
fi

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

# --- done ------------------------------------------------------------------
info "Bootstrap complete"
ok "StackPI is installed at $TARGET_DIR"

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
