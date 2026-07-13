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
# shellcheck disable=SC1091  # sourced at runtime relative to this script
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
