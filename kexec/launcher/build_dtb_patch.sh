#!/usr/bin/env bash
# kexec/launcher/build_dtb_patch.sh - Build static ARM64 kexec_dtb_patch into prebuilt/kexec/
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
DEVICE="$REPO/device/sog05-5.4.210"
PREBUILT="$REPO/prebuilt/kexec"
FDT="${FDT_DIR:-/root/kexec-build/guest_kernel/scripts/dtc/libfdt}"
FDT_SRCS="$FDT/fdt.c $FDT/fdt_ro.c $FDT/fdt_rw.c $FDT/fdt_wip.c $FDT/fdt_sw.c $FDT/fdt_strerror.c $FDT/fdt_addresses.c"

mkdir -p "$PREBUILT"
aarch64-linux-gnu-gcc -static -Os -Wall -I"$FDT" "$DIR/src/kexec_dtb_patch.c" $FDT_SRCS -o "$PREBUILT/kexec_dtb_patch"
aarch64-linux-gnu-strip "$PREBUILT/kexec_dtb_patch"
ls -lh "$PREBUILT/kexec_dtb_patch"
file "$PREBUILT/kexec_dtb_patch"

SEC_PAGES="${HOST_SECURE_PAGES:-$REPO/../docs/host_secure_pages.txt}"
if [ -f "$SEC_PAGES" ]; then
    gcc -Os -Wall -I"$FDT" "$DIR/src/kexec_dtb_patch.c" $FDT_SRCS -o /tmp/kexec_dtb_patch_x86
    /tmp/kexec_dtb_patch_x86 "$DEVICE/live_pdx214.dtb" "$SEC_PAGES" /tmp/test_c_out.dtb
    if [ -x /root/kexec-build/kernel_tree/scripts/dtc/dtc ]; then
        /root/kexec-build/kernel_tree/scripts/dtc/dtc -I dtb -O dts /tmp/test_c_out.dtb 2>/dev/null > /tmp/test_c_out.dts
        echo "=== VERIFY MEMORY REG ==="
        grep -n -A 2 'device_type = "memory"' /tmp/test_c_out.dts
        echo "=== VERIFY ION14 ==="
        grep -n -A 7 'qcom,ion-heap@14 {' /tmp/test_c_out.dts
    fi
fi
