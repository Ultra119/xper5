#!/usr/bin/env bash
# build.sh - Rebuild all kexec components into prebuilt/kexec/
#
# Usage:
#   bash build.sh                           # Rebuild shared core + both profile initrds (los20-gsi & los24)
#   bash build.sh --profile los24 --with-kernel     # Also rebuild Custom ROM 5.4.302 kernel + modules -> Image.los24rom
#   bash build.sh --profile los20-gsi --with-kernel # Also rebuild frozen LOS 20 GSI 5.4.229 kernel -> Image.los20gsi
#   bash build.sh --clean-mod               # Clean mod_src before building kexec_mod*.ko
#   bash build.sh --build-root /path        # Custom workspace for kernel source trees
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREBUILT="$REPO/prebuilt/kexec"

WITH_KERNEL=0
CLEAN_MOD=0
PROFILE="all"
if [ -n "${BUILD_ROOT:-}" ]; then
    BROOT="$BUILD_ROOT"
elif [ -d /root/kexec-build/kernel_tree ]; then
    BROOT="/root/kexec-build"
else
    BROOT="$REPO/build/kexec"
fi

while [ $# -gt 0 ]; do
    case "$1" in
        --with-kernel) WITH_KERNEL=1 ;;
        --clean-mod)   CLEAN_MOD=1 ;;
        --profile)     PROFILE="$2"; shift ;;
        --build-root)  BROOT="$2"; shift ;;
        -h|--help)
            echo "Usage: $0 [--profile all|los24|los20-gsi] [--with-kernel] [--clean-mod] [--build-root DIR]"
            exit 0 ;;
        *)
            echo "[-] Unknown argument: $1" >&2
            exit 1 ;;
    esac
    shift
done

export BUILD_ROOT="$BROOT"

echo "=== Xperia 5 III kexec rebuild (PROFILE=$PROFILE, BUILD_ROOT=$BROOT) ==="

echo ""
echo "=== [1/5] kexec_mod*.ko & redir.so ==="
MOD_ARGS=(--build-root "$BROOT")
[ "$CLEAN_MOD" -eq 1 ] && MOD_ARGS+=(--clean)
bash "$REPO/kexec/mod/build.sh" "${MOD_ARGS[@]}"

echo ""
echo "=== [2/5] kexec_dtb_patch ==="
FDT_DIR="$BROOT/kernel_tree/scripts/dtc/libfdt" bash "$REPO/kexec/launcher/build_dtb_patch.sh"

echo ""
echo "=== [3/5] Guest kernel(s) ==="
if [ "$WITH_KERNEL" -eq 1 ]; then
    if [ "$PROFILE" = "all" ] || [ "$PROFILE" = "los24" ]; then
        bash "$REPO/kexec/profiles/los24/kernel/build.sh" --build-root "$BROOT"
    fi
    if [ "$PROFILE" = "all" ] || [ "$PROFILE" = "los20-gsi" ]; then
        bash "$REPO/kexec/profiles/los20-gsi/kernel/build.sh" --build-root "$BROOT"
    fi
else
    echo "Skipping guest kernel build (pass --with-kernel to rebuild)"
fi

echo ""
echo "=== [4/5] f2fs_pin_check & profile initrd(s) ==="
if [ "$PROFILE" = "all" ] || [ "$PROFILE" = "los24" ]; then
    bash "$REPO/kexec/profiles/los24/build_initrd_android.sh"
fi
if [ "$PROFILE" = "all" ] || [ "$PROFILE" = "los20-gsi" ]; then
    bash "$REPO/kexec/profiles/los20-gsi/build_initrd_android.sh"
fi

echo ""
echo "=== [5/5] initrd_shell.img ==="
bash "$REPO/kexec/launcher/build_initrd_shell.sh"

echo ""
echo "[+] Build complete ($PREBUILT):"
ls -lh "$PREBUILT"
