#!/usr/bin/env bash
# kexec/profiles/los20-gsi/kernel/build.sh - Build the 5.4.229 SM8350 warm-kexec GSI guest kernel -> prebuilt/kexec/Image.los20gsi
#
# Usage:
#   bash kexec/profiles/los20-gsi/kernel/build.sh [--build-root DIR]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
PREBUILT="$REPO/prebuilt/kexec"

if [ -n "${BUILD_ROOT:-}" ]; then
    BROOT="$BUILD_ROOT"
elif [ -d /root/kexec-build/guest_kernel ]; then
    BROOT="/root/kexec-build"
else
    BROOT="$REPO/build/kexec"
fi

while [ $# -gt 0 ]; do
    case "$1" in
        --build-root) BROOT="$2"; shift ;;
        -h|--help)
            echo "Usage: $0 [--build-root DIR]"
            exit 0 ;;
        *)
            echo "[-] Unknown argument: $1" >&2
            exit 1 ;;
    esac
    shift
done

if [ -d "${CLANG_DIR:-/opt/clang-11/bin}" ]; then
    export PATH="${CLANG_DIR:-/opt/clang-11/bin}:$PATH"
fi

for tool in aarch64-linux-gnu-gcc clang ld.lld make; do
    command -v "$tool" >/dev/null 2>&1 || { echo "[-] Missing tool: $tool" >&2; exit 1; }
done

mkdir -p "$PREBUILT" "$BROOT"
JOBS="$(nproc)"
GUEST_SRC="$BROOT/guest_kernel"
GUEST_OUT="$BROOT/guest_out"
KERNEL_REPO_URL="${KERNEL_REPO_URL:-https://github.com/Skyler1n/android_kernel_sony_sm8350.git}"
KERNEL_REPO_BRANCH="${KERNEL_REPO_BRANCH:-master_qcom_a13}"

if [ ! -d "$GUEST_SRC" ]; then
    echo "[*] Cloning guest kernel tree into $GUEST_SRC..."
    git clone --depth=1 -b "$KERNEL_REPO_BRANCH" "$KERNEL_REPO_URL" "$GUEST_SRC"
    git -C "$GUEST_SRC" apply "$SCRIPT_DIR/guest-kernel-5.4-warm-kexec.patch"
fi

mkdir -p "$GUEST_OUT"
if [ ! -f "$GUEST_OUT/.config" ]; then
    make -C "$GUEST_SRC" O="$GUEST_OUT" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CC=clang LLVM=1 LLVM_IAS=1 sagami_defconfig
    bash "$SCRIPT_DIR/apply_guest_config.sh" "$GUEST_SRC" "$GUEST_OUT"
    make -C "$GUEST_SRC" O="$GUEST_OUT" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CC=clang LLVM=1 LLVM_IAS=1 olddefconfig
fi

make -C "$GUEST_SRC" O="$GUEST_OUT" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CC=clang LLVM=1 LLVM_IAS=1 \
    KCFLAGS="-Wno-error -Wno-declaration-after-statement" \
    -j"$JOBS" Image

cp -f "$GUEST_OUT/arch/arm64/boot/Image" "$PREBUILT/Image.los20gsi"
ls -lh "$PREBUILT/Image.los20gsi"
