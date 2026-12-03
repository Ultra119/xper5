#!/usr/bin/env bash
# Apply required Kconfig options on top of pdx214_defconfig for 5.4.302 warm-kexec Custom ROM guest kernel
# Usage: bash kexec/profiles/los24/kernel/apply_guest_config.sh <kernel_source_dir> <out_dir>
set -euo pipefail
KSRC="${1:?Usage: $0 <kernel_source_dir> <out_dir>}"
KOUT="${2:?Usage: $0 <kernel_source_dir> <out_dir>}"

"$KSRC/scripts/config" --file "$KOUT/.config" \
  --set-str LOCALVERSION "-xperia-kexec" \
  --set-val PANIC_TIMEOUT 0 \
  --enable LTO_NONE \
  --disable LTO \
  --disable THINLTO \
  --disable LTO_CLANG \
  --disable CFI_CLANG \
  --disable CFI_CLANG_SHADOW \
  --enable SECTION_MISMATCH_WARN_ONLY \
  --enable USER_NS \
  --enable PID_NS \
  --enable DEVTMPFS \
  --enable DEVTMPFS_MOUNT \
  --enable TMPFS_XATTR \
  --enable TMPFS_POSIX_ACL \
  --enable SQUASHFS \
  --enable VT \
  --enable VT_CONSOLE \
  --enable FB \
  --enable FRAMEBUFFER_CONSOLE \
  --enable BLK_DEV_NBD \
  --enable DM_SNAPSHOT \
  --enable DM_DEFAULT_KEY \
  --enable BLK_INLINE_ENCRYPTION \
  --enable SCSI_UFS_CRYPTO \
  --enable SCSI_UFS_CRYPTO_QTI \
  --enable QTI_CRYPTO_COMMON \
  --enable EXT4_FS_SECURITY \
  --enable EXT4_FS_POSIX_ACL \
  --enable F2FS_FS_SECURITY \
  --enable F2FS_FS_POSIX_ACL \
  --enable EROFS_FS \
  --enable EROFS_FS_XATTR \
  --enable EROFS_FS_POSIX_ACL \
  --enable EROFS_FS_SECURITY \
  --enable EROFS_FS_ZIP \
  --enable MODULES \
  --disable MODULE_SIG \
  --disable MODULE_SIG_FORCE \
  --disable MODVERSIONS \
  --enable USB_CONFIGFS_ACM \
  --enable USB_CONFIGFS_NCM \
  --enable USB_CONFIGFS_F_FS \
  --enable USB_CONFIGFS_MASS_STORAGE \
  --disable UAPI_HEADER_TEST \
  --disable HEADERS_INSTALL \
  --disable KEXEC \
  --disable KEXEC_CORE

if grep -rq "config MACH_SONY_PDX214" "$KSRC/arch/arm64/" "$KSRC/drivers/"; then
  "$KSRC/scripts/config" --file "$KOUT/.config" --enable MACH_SONY_PDX214 --disable MACH_SONY_PDX215
fi
