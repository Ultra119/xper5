#!/usr/bin/env bash
# build_initrd_android.sh - Build f2fs_pin_check, nbd_client, dm_setup and pack prebuilt/kexec/initrd_los20gsi.img
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../../.." && pwd)"
SRC_DIR="$REPO/kexec/launcher/src"
BIN_DIR="$REPO/prebuilt/kexec"
OUT="$BIN_DIR/initrd_los20gsi.img"
WORK="$(mktemp -d /tmp/initrd_and.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$BIN_DIR"
[ -f "$BIN_DIR/busybox" ] || bash "$REPO/kexec/launcher/build_busybox.sh"
mkdir -p "$WORK/bin" "$WORK/etc" \
         "$WORK/proc" "$WORK/sys" "$WORK/dev" \
         "$WORK/tmp" "$WORK/mnt" "$WORK/newroot" \
         "$WORK/sbin" "$WORK/usr/bin" "$WORK/usr/sbin"

aarch64-linux-gnu-gcc -O2 -static -Wall -Wextra -o "$WORK/bin/nbd_client"     "$SRC_DIR/nbd_client.c"
aarch64-linux-gnu-gcc -O2 -static -Wall -Wextra -o "$WORK/bin/dm_setup"       "$SRC_DIR/dm_setup.c"
aarch64-linux-gnu-gcc -O2 -static -Wall -Wextra -o "$WORK/bin/qmi_dsd_enable" "$SRC_DIR/qmi_dsd_enable.c"
aarch64-linux-gnu-gcc -O2 -static -Wall -Wextra -o "$BIN_DIR/f2fs_pin_check"  "$SRC_DIR/f2fs_pin_check.c"
aarch64-linux-gnu-strip "$WORK/bin/nbd_client" "$WORK/bin/dm_setup" "$WORK/bin/qmi_dsd_enable" "$BIN_DIR/f2fs_pin_check"

tr -d '\r' < "$DIR/boot_kexec.sh" > /tmp/boot_kexec_lf.sh && mv /tmp/boot_kexec_lf.sh "$DIR/boot_kexec.sh"

cp "$BIN_DIR/busybox" "$WORK/bin/busybox"
ln -sf busybox "$WORK/bin/sh"
tr -d '\r' < "$DIR/initrd/fstab.nbd"       > "$WORK/etc/fstab.nbd"
tr -d '\r' < "$DIR/initrd/fstab.ufs"       > "$WORK/etc/fstab.ufs"
tr -d '\r' < "$DIR/initrd/init_android.sh" > "$WORK/init"
chmod 755 "$WORK/init" "$WORK/bin/busybox" "$WORK/bin/nbd_client" "$WORK/bin/dm_setup" "$WORK/bin/qmi_dsd_enable"

(cd "$WORK" && find . | cpio -o -H newc 2>/dev/null | gzip -9 > "$OUT")
ls -lh "$OUT" "$BIN_DIR/f2fs_pin_check"
