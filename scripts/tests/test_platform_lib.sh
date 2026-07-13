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
