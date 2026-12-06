#!/system/bin/sh
# Standalone on-device kexec launcher for Sony Xperia 5 III (SOG05 / pdx214)
# 100% volatile RAM operation - zero writes to /dev/block/*
#
# Usage:
#   su -c "/data/kexec/boot_kexec.sh"                 # Safe default: stage in RAM only
#   su -c "/data/kexec/boot_kexec.sh --boot"          # Stage + execute kexec -e (stay-alive)
#   su -c "/data/kexec/boot_kexec.sh --diag --boot"   # 22s auto-warm-reset ramoops capture
#   su -c "/data/kexec/boot_kexec.sh --kernel /data/kexec/Image.los24rom --initrd /data/kexec/initrd_shell.img --boot"

set -e

KDIR="/data/kexec"
OS_DIR="/data/kexec_os"
KERNEL="$KDIR/Image.los24rom"
INITRD="$KDIR/initrd_los24rom.img"
STOCK_DTB="$KDIR/live_pdx214.dtb"
PATCHED_DTB="$KDIR/live_pdx214_kexec.dtb"
EXTRA_CMD="console=pstore-1 panic=0 nokaslr ignore_loglevel printk.devkmsg=on"
DO_BOOT=0
DIAG_MODE=0
DISABLE_QMP=0
FORCE_BAT=0
ANDROID_MODE=1
UFS_MODE=1
UFS_HOLD=0
USER_SET_KERNEL=0
USER_SET_INITRD=0

while [ $# -gt 0 ]; do
    case "$1" in
        --boot)        DO_BOOT=1 ;;
        --stage-only)  DO_BOOT=0 ;;
        --diag)        DIAG_MODE=1 ;;
        --shell)       ANDROID_MODE=0; UFS_MODE=0; INITRD="$KDIR/initrd_shell.img"; USER_SET_INITRD=1 ;;
        --android)     ANDROID_MODE=1; UFS_MODE=0; INITRD="$KDIR/initrd_los24rom.img"; USER_SET_INITRD=1 ;;
        --ufs|--rom)   UFS_MODE=1; ANDROID_MODE=1 ;;
        --hold)        UFS_HOLD=1 ;;
        --os-dir|--gsi-dir) OS_DIR="$2"; shift ;;
        --disable-qmp) DISABLE_QMP=1 ;;
        --force-bat)   FORCE_BAT=1 ;;
        --kernel)      KERNEL="$2"; USER_SET_KERNEL=1; shift ;;
        --initrd)      INITRD="$2"; USER_SET_INITRD=1; shift ;;
        --extra-cmd)   EXTRA_CMD="$2"; shift ;;
        -h|--help)
            echo "Usage: $0 [--stage-only|--boot] [--diag] [--rom|--ufs [--hold] [--os-dir DIR]] [--shell] [--disable-qmp] [--force-bat]"
            exit 0 ;;
        *)
            echo "[-] Unknown arg: $1" >&2; exit 1 ;;
    esac
    shift
done

# Load os.conf from OS_DIR when in UFS/ROM mode (auto-fallback to /data/kexec_gsi if present)
OS_TYPE="rom"
RO_PARTS="system system_ext product vendor odm vendor_dlkm"
RW_PARTS="userdata metadata persist"
if [ "$UFS_MODE" -eq 1 ]; then
    if [ ! -d "$OS_DIR" ] && [ -d /data/kexec_gsi ]; then
        OS_DIR="/data/kexec_gsi"
    fi
    if [ -f "$OS_DIR/os.conf" ]; then
        CLI_KERNEL="$KERNEL"
        CLI_INITRD="$INITRD"
        # shellcheck disable=SC1090
        . "$OS_DIR/os.conf"
        [ -n "${TYPE:-}" ] && OS_TYPE="$TYPE"
        if [ "$USER_SET_KERNEL" -eq 1 ]; then
            KERNEL="$CLI_KERNEL"
        elif [ -z "${KERNEL:-}" ] || [ ! -f "$KERNEL" ]; then
            [ -f "$KDIR/Image.los24rom" ] && KERNEL="$KDIR/Image.los24rom"
        fi
        if [ "$USER_SET_INITRD" -eq 1 ]; then
            INITRD="$CLI_INITRD"
        elif [ -z "${INITRD:-}" ] || [ ! -f "$INITRD" ]; then
            [ -f "$KDIR/initrd_los24rom.img" ] && INITRD="$KDIR/initrd_los24rom.img"
        fi
    elif [ ! -f "$OS_DIR/vendor.img" ]; then
        OS_TYPE="gsi"
        RO_PARTS="system"
        if [ "$USER_SET_KERNEL" -eq 0 ]; then
            if [ -f "$KDIR/Image.los20gsi" ]; then KERNEL="$KDIR/Image.los20gsi"
            elif [ -f "$KDIR/Image.xperia" ]; then KERNEL="$KDIR/Image.xperia"; fi
        fi
        if [ "$USER_SET_INITRD" -eq 0 ]; then
            if [ -f "$KDIR/initrd_los20gsi.img" ]; then INITRD="$KDIR/initrd_los20gsi.img"
            elif [ -f "$KDIR/initrd_android.img" ]; then INITRD="$KDIR/initrd_android.img"; fi
        fi
    fi
    echo "[*] Guest OS: dir=$OS_DIR type=$OS_TYPE kernel=$KERNEL initrd=$INITRD"
fi

if [ "$(id -u)" != "0" ]; then
    echo "[-] Must run as root (su -c '$0 ...')" >&2
    exit 1
fi

# 1. Battery & thermal safety pre-flight (SD888 rule: > 50% battery, < 42 C)
BAT_CAP=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null || echo 100)
BAT_TEMP=$(cat /sys/class/power_supply/battery/temp 2>/dev/null || echo 250)
echo "[*] Pre-flight: Battery=${BAT_CAP}%, Temp=${BAT_TEMP} (0.1C)"
if [ "$FORCE_BAT" -eq 0 ] && [ "$BAT_CAP" -lt 50 ]; then
    echo "[-] ABORT: Battery ${BAT_CAP}% < 50% safety floor (pass --force-bat to override)" >&2
    exit 1
fi
if [ "$BAT_TEMP" -gt 420 ]; then
    echo "[-] ABORT: Battery temp ${BAT_TEMP} > 42.0C; let SD888 cool down first" >&2
    exit 1
fi

# 2. Verify required files exist
for f in "$KERNEL" "$INITRD" "$STOCK_DTB" "$KDIR/kexec" "$KDIR/redir.so" "$KDIR/kexec_dtb_patch" "$KDIR/kexec_mod_arm64.ko" "$KDIR/kexec_mod.ko"; do
    if [ ! -e "$f" ]; then
        echo "[-] Missing required file: $f" >&2
        exit 1
    fi
done

# 3. Load kexec modules if not already loaded
lsmod | grep -q '^kexec_mod_arm64 ' || insmod "$KDIR/kexec_mod_arm64.ko"
lsmod | grep -q '^kexec_mod '       || insmod "$KDIR/kexec_mod.ko"

# Configure Gunyah watchdog handover mode
if [ "$DIAG_MODE" -eq 1 ]; then
    echo 22 > /sys/module/kexec_mod_arm64/parameters/wdt_diag_secs
    echo "[*] Mode: DIAGNOSTIC (22s auto-warm-reset WDT for console-ramoops-0)"
else
    echo 0 > /sys/module/kexec_mod_arm64/parameters/wdt_diag_secs
    echo "[*] Mode: STAY-ALIVE (Gunyah WDT disabled for permanent guest boot)"
fi

# 3a. Fetch ephemeral Sony camera CKB key into RAM-only staging BEFORE snapshotting secure pages
# (calling Stock secd@1.1 here guarantees /proc/kexec_secure_pages does not change during staging)
UFS_TMP="/dev/.kexec_ufs_stage"
rm -rf "$UFS_TMP"
if [ "$UFS_MODE" -eq 1 ] && [ -x "$KDIR/ckb_key_fetch" ]; then
    mkdir -p "$UFS_TMP/etc/kexec_ufs"
    chmod 700 "$UFS_TMP"
    if LD_LIBRARY_PATH=/vendor/lib64 "$KDIR/ckb_key_fetch" "$UFS_TMP/etc/kexec_ufs/ckb.bin" >/dev/null 2>&1; then
        echo "[+] Fetched ephemeral camera CKB key into RAM-only overlay (0 bytes on disk)"
        sleep 1
    else
        rm -f "$UFS_TMP/etc/kexec_ufs/ckb.bin"
        echo "[!] WARN: ckb_key_fetch failed (camera AI plugins may be unavailable)"
    fi
fi

# 3b. Blank stock display before snapshotting secure pages when booting
# Prevents active SDE MDP DMA (qsmmuv500-tbu mnoc_hf_0_tbu) & late display secure allocs!
if [ "$DO_BOOT" -eq 1 ]; then
    echo "[*] Putting stock display to sleep (KEYCODE_SLEEP) so SDE MDP DMA idles cleanly..."
    input keyevent 223 2>/dev/null || true
    sleep 1
fi

# 4. Snapshot live Stage-2 non-HLOS pages & patch DTB on-device
SEC_SNAP="/data/local/tmp/kexec_sec_snap.txt"
cat /proc/kexec_secure_pages > "$SEC_SNAP"
MD5_BEFORE=$(md5sum "$SEC_SNAP" | awk '{print $1}')

DTB_FLAGS=""
[ "$DIAG_MODE" -eq 1 ] && DTB_FLAGS="$DTB_FLAGS --diag-wdt"
[ "$DISABLE_QMP" -eq 1 ] && DTB_FLAGS="$DTB_FLAGS --disable-qmp"

"$KDIR/kexec_dtb_patch" "$STOCK_DTB" "$SEC_SNAP" "$PATCHED_DTB" $DTB_FLAGS

# 4b. Internal-UFS mode (--ufs): verify pinned FIEMAP extents & stage ephemeral HWKM key in RAM tmpfs only
STAGE_INITRD="$INITRD"
if [ "$UFS_MODE" -eq 1 ]; then
    echo "[*] Internal-UFS mode ($OS_TYPE): verifying pinned images in $OS_DIR and staging RAM-only overlay..."
    for req in "$KDIR/f2fs_pin_check" "$KDIR/busybox" /proc/kexec_dm_key; do
        if [ ! -e "$req" ]; then
            echo "[-] Missing required internal-UFS prerequisite: $req" >&2
            exit 1
        fi
    done
    mkdir -p "$UFS_TMP/etc/kexec_ufs"
    chmod 700 "$UFS_TMP"
    grep '^dm-' /proc/kexec_dm_key | head -n 1 > "$UFS_TMP/etc/kexec_ufs/dm_key.txt"
    if [ ! -s "$UFS_TMP/etc/kexec_ufs/dm_key.txt" ]; then
        echo "[-] ABORT: /proc/kexec_dm_key returned no valid default-key target!" >&2
        rm -rf "$UFS_TMP"
        exit 1
    fi
    DM_MAX_SEC=$(awk '{print $2}' "$UFS_TMP/etc/kexec_ufs/dm_key.txt")
    DM_HW_WRAP=$(awk '{print $7}' "$UFS_TMP/etc/kexec_ufs/dm_key.txt")
    DM_KEY_SZ=$(awk '{print $8}' "$UFS_TMP/etc/kexec_ufs/dm_key.txt")
    if [ "$DM_HW_WRAP" != "1" ] || [ "$DM_KEY_SZ" != "68" ]; then
        echo "[-] ABORT: unexpected dm-default-key format (hw=$DM_HW_WRAP size=$DM_KEY_SZ)!" >&2
        rm -rf "$UFS_TMP"
        exit 1
    fi
    sync
    for img in $RO_PARTS $RW_PARTS; do
        IMG_PATH="$OS_DIR/${img}.img"
        if [ ! -f "$IMG_PATH" ]; then
            echo "[-] ABORT: missing $IMG_PATH" >&2
            rm -rf "$UFS_TMP"
            exit 1
        fi
        if ! "$KDIR/f2fs_pin_check" verify "$IMG_PATH" "$DM_MAX_SEC" > "$UFS_TMP/etc/kexec_ufs/${img}.ext"; then
            echo "[-] ABORT: FIEMAP/pin verification failed on $IMG_PATH!" >&2
            rm -rf "$UFS_TMP"
            exit 1
        fi
    done
    cat << OSCONF > "$UFS_TMP/etc/kexec_ufs/os.conf"
TYPE=$OS_TYPE
RO_PARTS="$RO_PARTS"
RW_PARTS="$RW_PARTS"
OSCONF
    [ "$UFS_HOLD" -eq 1 ] && touch "$UFS_TMP/etc/kexec_ufs/hold"
    (cd "$UFS_TMP" && "$KDIR/busybox" find etc | "$KDIR/busybox" cpio -o -H newc 2>/dev/null | "$KDIR/busybox" gzip -9 > "$UFS_TMP/overlay.cpio.gz")
    cat "$INITRD" "$UFS_TMP/overlay.cpio.gz" > "$UFS_TMP/initrd_combined.img"
    STAGE_INITRD="$UFS_TMP/initrd_combined.img"
    echo "[+] Internal-UFS RAM overlay built ($(wc -c < "$UFS_TMP/overlay.cpio.gz") bytes, zero key bytes on disk)"
fi

# 5. Stage kernel + DTB + initrd in RAM (keep full stock cmdline; COMMAND_LINE_SIZE=4096)
BASE_CMD=$(cat /proc/cmdline | sed -E 's/ramoops\.[^ ]+//g')
if [ "$ANDROID_MODE" -eq 1 ]; then
    BASE_CMD=$(echo "$BASE_CMD" | sed \
        -e 's/androidboot\.verifiedbootstate=green/androidboot.verifiedbootstate=orange/g' \
        -e 's/androidboot\.vbmeta\.device_state=locked/androidboot.vbmeta.device_state=unlocked/g' \
        -e 's/androidboot\.veritymode=enforcing/androidboot.veritymode=disabled/g' \
        -e 's/androidboot\.vbmeta\.invalidate_on_error=yes/androidboot.vbmeta.invalidate_on_error=no/g')
    BASE_CMD="$BASE_CMD androidboot.selinux=permissive"
fi
FULL_CMD="$BASE_CMD $EXTRA_CMD"
echo "[*] Cmdline length: $(echo -n "$FULL_CMD" | wc -c) bytes"
LD_PRELOAD="$KDIR/redir.so" "$KDIR/kexec" -l "$KERNEL" \
    --dtb="$PATCHED_DTB" \
    --initrd="$STAGE_INITRD" \
    --command-line="$FULL_CMD"
rm -rf "$UFS_TMP"

LOADED=$(cat /sys/kernel/kexec_loaded 2>/dev/null || echo 0)
MD5_AFTER=$(cat /proc/kexec_secure_pages | md5sum | awk '{print $1}')
echo "[+] Staged: LOADED=$LOADED, SEC_MD5=$MD5_AFTER"

if [ "$LOADED" != "1" ]; then
    echo "[-] kexec_loaded != 1, aborting!" >&2
    exit 1
fi
if [ "$MD5_BEFORE" != "$MD5_AFTER" ]; then
    echo "[!] Secure page map changed during staging ($MD5_BEFORE -> $MD5_AFTER); re-run script!" >&2
    exit 1
fi

if [ "$DO_BOOT" -eq 1 ]; then
    echo "[!] Executing kexec -e now (volatile RAM handover)..."
    sync
    LD_PRELOAD="$KDIR/redir.so" "$KDIR/kexec" -e
else
    echo "[+] Dry-run staging complete! Run '$0 --boot' to execute handover."
fi
