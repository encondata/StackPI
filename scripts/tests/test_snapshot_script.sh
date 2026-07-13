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
