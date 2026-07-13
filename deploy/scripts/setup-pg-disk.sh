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
# shellcheck disable=SC1091  # sourced at runtime relative to this script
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
