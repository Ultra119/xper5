#!/usr/bin/env bash
# kexec/profiles/los24/build_initrd_android.sh - Build tools and pack prebuilt/kexec/initrd_los24rom.img
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../../.." && pwd)"
SRC_DIR="$REPO/kexec/launcher/src"
BIN_DIR="$REPO/prebuilt/kexec"
OUT="$BIN_DIR/initrd_los24rom.img"
WORK="$(mktemp -d /tmp/initrd_rom.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$BIN_DIR"
[ -f "$BIN_DIR/busybox" ] || bash "$REPO/kexec/launcher/build_busybox.sh"
mkdir -p "$WORK/bin" "$WORK/etc" \
         "$WORK/proc" "$WORK/sys" "$WORK/dev" \
         "$WORK/tmp" "$WORK/mnt" "$WORK/newroot" \
         "$WORK/sbin" "$WORK/usr/bin" "$WORK/usr/sbin"

aarch64-linux-gnu-gcc -O2 -static -Wall -Wextra -o "$WORK/bin/nbd_client"      "$SRC_DIR/nbd_client.c"
aarch64-linux-gnu-gcc -O2 -static -Wall -Wextra -o "$WORK/bin/dm_setup"        "$SRC_DIR/dm_setup.c"
aarch64-linux-gnu-gcc -O2 -static -Wall -Wextra -o "$WORK/bin/qmi_dsd_enable"  "$SRC_DIR/qmi_dsd_enable.c"
aarch64-linux-gnu-gcc -O2 -static -Wall -Wextra -o "$WORK/bin/patch_km_compat" "$SRC_DIR/patch_km_compat.c"
aarch64-linux-gnu-gcc -O2 -static -Wall -Wextra -o "$WORK/bin/patch_ckb"       "$SRC_DIR/patch_ckb.c"
aarch64-linux-gnu-gcc -O2 -static -Wall -Wextra -o "$BIN_DIR/f2fs_pin_check"   "$SRC_DIR/f2fs_pin_check.c"
aarch64-linux-gnu-strip "$WORK/bin/nbd_client" "$WORK/bin/dm_setup" "$WORK/bin/qmi_dsd_enable" "$WORK/bin/patch_km_compat" "$WORK/bin/patch_ckb" "$BIN_DIR/f2fs_pin_check"

# Build zero-NDK Bionic helper ckb_key_fetch (reads Stock secd camera CKB key into RAM overlay before kexec -e)
STUB_DIR="$WORK/bionic_stubs"
mkdir -p "$STUB_DIR"
cat << 'STUBEOF' > "$STUB_DIR/libdl.c"
void *dlopen(const char *f, int fl) { (void)f; (void)fl; return 0; }
void *dlsym(void *h, const char *s) { (void)h; (void)s; return 0; }
int dlclose(void *h) { (void)h; return 0; }
STUBEOF
cat << 'STUBEOF' > "$STUB_DIR/libc.c"
#include <stddef.h>
void __libc_init(void *a, void (*b)(void), int (*c)(int, char**, char**), void *d) { (void)a; (void)b; (void)c; (void)d; }
int open(const char *p, int f, unsigned int m) { (void)p; (void)f; (void)m; return -1; }
long write(int fd, const void *b, size_t n) { (void)fd; (void)b; (void)n; return -1; }
int close(int fd) { (void)fd; return 0; }
STUBEOF
aarch64-linux-gnu-gcc -shared -nostdlib -Wl,-soname,libdl.so -o "$STUB_DIR/libdl.so" "$STUB_DIR/libdl.c"
aarch64-linux-gnu-gcc -shared -nostdlib -Wl,-soname,libc.so  -o "$STUB_DIR/libc.so"  "$STUB_DIR/libc.c"
aarch64-linux-gnu-gcc -O2 -fno-builtin -Wall -Wextra -fPIE -pie -nostdlib \
    -Wl,--dynamic-linker=/system/bin/linker64 -L"$STUB_DIR" \
    "$SRC_DIR/ckb_key_fetch.c" -ldl -lc -o "$BIN_DIR/ckb_key_fetch"
aarch64-linux-gnu-strip "$BIN_DIR/ckb_key_fetch"
rm -rf "$STUB_DIR"

tr -d '\r' < "$DIR/boot_kexec.sh" > /tmp/boot_kexec_rom_lf.sh && mv /tmp/boot_kexec_rom_lf.sh "$DIR/boot_kexec.sh"

cp "$BIN_DIR/busybox" "$WORK/bin/busybox"
ln -sf busybox "$WORK/bin/sh"
tr -d '\r' < "$DIR/initrd/fstab.nbd"       > "$WORK/etc/fstab.nbd"
tr -d '\r' < "$DIR/initrd/fstab.ufs"       > "$WORK/etc/fstab.ufs"
tr -d '\r' < "$DIR/initrd/init_android.sh" > "$WORK/init"
if [ -f "$BIN_DIR/modules_los24rom.tar.gz" ]; then
    cp "$BIN_DIR/modules_los24rom.tar.gz" "$WORK/etc/rom_modules.tar.gz"
    echo "[*] Bundled matching ROM kernel modules ($BIN_DIR/modules_los24rom.tar.gz)"
elif [ -f "$BIN_DIR/rom_modules.tar.gz" ]; then
    cp "$BIN_DIR/rom_modules.tar.gz" "$WORK/etc/rom_modules.tar.gz"
    echo "[*] Bundled matching ROM kernel modules ($BIN_DIR/rom_modules.tar.gz)"
fi
chmod 755 "$WORK/init" "$WORK/bin/busybox" "$WORK/bin/nbd_client" "$WORK/bin/dm_setup" "$WORK/bin/qmi_dsd_enable" "$WORK/bin/patch_km_compat" "$WORK/bin/patch_ckb"

(cd "$WORK" && find . | cpio -o -H newc 2>/dev/null | gzip -9 > "$OUT")
ls -lh "$OUT" "$BIN_DIR/f2fs_pin_check" "$BIN_DIR/ckb_key_fetch"
