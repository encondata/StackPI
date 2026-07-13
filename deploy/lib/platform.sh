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

  if [[ -n "$persisted" && "$persisted" != "pi" && "$persisted" != "ubuntu" && "$persisted" != "windows" ]]; then
    fail "invalid platform '$persisted' in $STACKPI_PLATFORM_FILE — expected pi, ubuntu, or windows"
  fi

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
