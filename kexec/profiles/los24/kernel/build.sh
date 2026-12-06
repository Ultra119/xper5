#!/usr/bin/env bash
# kexec/profiles/los24/kernel/build.sh - Build the 5.4.302 SM8350 warm-kexec Custom ROM guest kernel + modules
# -> prebuilt/kexec/Image.los24rom + prebuilt/kexec/modules_los24rom.tar.gz
#
# Usage:
#   bash kexec/profiles/los24/kernel/build.sh [--build-root DIR]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
PREBUILT="$REPO/prebuilt/kexec"

if [ -n "${BUILD_ROOT:-}" ]; then
    BROOT="$BUILD_ROOT"
elif [ -d /root/kexec-build/rom_kernel ]; then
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
GUEST_SRC="$BROOT/rom_kernel"
GUEST_OUT="$BROOT/rom_out"
MOD_STAGE="$BROOT/rom_mods_stage"
KERNEL_REPO_URL="${KERNEL_REPO_URL:-https://github.com/BYZYB/android_kernel_sony_pdx214.git}"
KERNEL_REPO_BRANCH="${KERNEL_REPO_BRANCH:-master}"

if [ ! -d "$GUEST_SRC" ]; then
    echo "[*] Cloning ROM guest kernel tree into $GUEST_SRC..."
    git clone --depth=1 -b "$KERNEL_REPO_BRANCH" "$KERNEL_REPO_URL" "$GUEST_SRC"
    git -C "$GUEST_SRC" apply "$SCRIPT_DIR/guest-kernel-5.4-warm-kexec.patch"
fi

mkdir -p "$GUEST_OUT"
if [ ! -f "$GUEST_OUT/.config" ]; then
    make -C "$GUEST_SRC" O="$GUEST_OUT" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CC=clang LLVM=1 LLVM_IAS=1 pdx214_defconfig
    bash "$SCRIPT_DIR/apply_guest_config.sh" "$GUEST_SRC" "$GUEST_OUT"
    make -C "$GUEST_SRC" O="$GUEST_OUT" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CC=clang LLVM=1 LLVM_IAS=1 olddefconfig
fi

make -C "$GUEST_SRC" O="$GUEST_OUT" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
    CC=clang LD=ld.lld AR=llvm-ar NM=llvm-nm OBJCOPY=llvm-objcopy OBJDUMP=llvm-objdump STRIP=llvm-strip \
    KCFLAGS="-Wno-error -Wno-declaration-after-statement" \
    -j"$JOBS" Image modules

cp -f "$GUEST_OUT/arch/arm64/boot/Image" "$PREBUILT/Image.los24rom"

# Stage stripped flat modules directory + modules.dep/alias/softdep for /vendor_dlkm/lib/modules overlay
rm -rf "$MOD_STAGE"
mkdir -p "$MOD_STAGE/flat"
make -C "$GUEST_SRC" O="$GUEST_OUT" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
    CC=clang LD=ld.lld AR=llvm-ar NM=llvm-nm OBJCOPY=llvm-objcopy OBJDUMP=llvm-objdump STRIP=llvm-strip \
    INSTALL_MOD_PATH="$MOD_STAGE" INSTALL_MOD_STRIP=1 modules_install >/dev/null
KREL="$(make -s -C "$GUEST_SRC" O="$GUEST_OUT" ARCH=arm64 kernelrelease)"
find "$MOD_STAGE/lib/modules/$KREL" -name '*.ko' -exec cp -f {} "$MOD_STAGE/flat/" \;
# LineageOS init.target.rc modprobes qca_cld3_wlan (built in-tree as wlan.ko)
[ -f "$MOD_STAGE/flat/wlan.ko" ] && mv -f "$MOD_STAGE/flat/wlan.ko" "$MOD_STAGE/flat/qca_cld3_wlan.ko"
# Generate modules.dep/alias/softdep using depmod if available
if command -v depmod >/dev/null 2>&1; then
    mkdir -p "$MOD_STAGE/dep/lib/modules/$KREL"
    cp -f "$MOD_STAGE/flat/"*.ko "$MOD_STAGE/dep/lib/modules/$KREL/" 2>/dev/null || true
    depmod -b "$MOD_STAGE/dep" "$KREL" 2>/dev/null || true
    for mf in modules.dep modules.alias modules.softdep modules.order; do
        [ -f "$MOD_STAGE/dep/lib/modules/$KREL/$mf" ] && cp -f "$MOD_STAGE/dep/lib/modules/$KREL/$mf" "$MOD_STAGE/flat/"
    done
    # Normalize modules.dep paths to Android /vendor_dlkm/lib/modules/<name>.ko layout
    sed -i 's|kernel/[^: ]*/||g; s|extra/[^: ]*/||g; s|\([^: ]*\.ko\)|/vendor_dlkm/lib/modules/\1|g' "$MOD_STAGE/flat/modules.dep" 2>/dev/null || true
fi
tar -czf "$PREBUILT/modules_los24rom.tar.gz" -C "$MOD_STAGE/flat" .
ls -lh "$PREBUILT/Image.los24rom" "$PREBUILT/modules_los24rom.tar.gz"
