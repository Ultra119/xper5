#!/usr/bin/env bash
# boot.sh - Trigger on-device /data/kexec/boot_kexec.sh over USB ADB
#
# Usage:
#   bash boot.sh --rom                 # Boot installed Custom ROM standalone from /data/kexec_os/
#   bash boot.sh --rom --stage-only    # Dry-run verify Custom ROM staging (no reboot)
#   bash boot.sh --ufs                 # Boot Android GSI/ROM standalone from internal UFS
#   bash boot.sh --ufs --hold          # Pause in initrd telnet (192.168.7.2:2323) before switch_root
#   bash boot.sh --shell               # Boot minimal BusyBox USB-serial shell
#   bash boot.sh --android             # Boot Android GSI over PC USB-NBD (kexec/host/nbd_server.py)
#   bash boot.sh --diag                # 22s diagnostic warm-reset boot (ramoops capture)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ -n "${ADB:-}" ]; then
    ADB_BIN="$ADB"
elif command -v adb >/dev/null 2>&1; then
    ADB_BIN="adb"
elif command -v adb.exe >/dev/null 2>&1; then
    ADB_BIN="adb.exe"
elif [ -x "$REPO_ROOT/../platform-tools/adb.exe" ]; then
    ADB_BIN="$REPO_ROOT/../platform-tools/adb.exe"
else
    echo "[-] adb not found on PATH (set ADB=/path/to/adb)." >&2
    exit 1
fi

if [ $# -eq 0 ]; then
    echo "Usage: $0 [--rom|--ufs|--shell|--android] [--stage-only|--boot] [--hold] [--diag] [extra boot_kexec.sh args]"
    exit 0
fi

STAGE_ONLY=0
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --shell)      ARGS+=(--shell) ;;
        --stage-only) STAGE_ONLY=1; ARGS+=(--stage-only) ;;
        --boot)       STAGE_ONLY=0 ;;
        -h|--help)
            echo "Usage: $0 [--rom|--ufs|--shell|--android] [--stage-only|--boot] [--hold] [--diag] [extra boot_kexec.sh args]"
            exit 0 ;;
        *)            ARGS+=("$1") ;;
    esac
    shift
done

[ "$STAGE_ONLY" -eq 0 ] && ARGS+=(--boot)

CMD="/data/kexec/boot_kexec.sh ${ARGS[*]}"
echo "[*] Executing on device: su -c '$CMD'"
exec "$ADB_BIN" shell "su -c '$CMD'"
