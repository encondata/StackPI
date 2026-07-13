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
# shellcheck disable=SC2024  # intentional: root shell owns the redirect target (drvfs)
sudo -u postgres pg_dump -d stackpi -Fc > "$TMP"
sync
mv "$TMP" "$OUT"

# Rotation: keep only the most recent KEEP dumps.
# shellcheck disable=SC2012  # ls -t is the point here (mtime ordering); filenames are our own, no spaces
ls -1t "$SNAP_DIR"/stackpi-*.dump 2>/dev/null | tail -n +$((KEEP + 1)) | xargs -r rm -f

# Quick smoke: surface size so journalctl shows progress.
SIZE=$(stat -c %s "$OUT" 2>/dev/null || echo 0)
echo "[stackpi-pg-snapshot] wrote $OUT (${SIZE} bytes); kept $KEEP newest."
