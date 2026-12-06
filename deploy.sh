#!/usr/bin/env bash
# deploy.sh - Push kexec files (auto-downloading from GitHub Releases if missing locally) to Sony Xperia 5 III
#
# Usage:
#   bash deploy.sh --rom /path/to/rom.zip    # Extract ROM .zip, create userdata/metadata/persist, push & F2FS-pin -> /data/kexec_os/
#   bash deploy.sh --rom /path/to/rom.zip --userdata-gb 8 --boot-rom
#   bash deploy.sh --profile los20-gsi --gsi-dir /path/to/gsi  # Deploy frozen LOS 20 GSI profile -> /data/kexec_gsi/
#   bash deploy.sh --download                # Force re-download latest release assets into prebuilt/kexec/
#   bash deploy.sh --kernel /path/to/Image   # Override kernel Image
#   bash deploy.sh --stage-rom|--boot-rom|--stage-ufs|--boot-ufs|--boot-shell
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREBUILT="$REPO_ROOT/prebuilt/kexec"
DTB="$REPO_ROOT/device/sog05-5.4.210/live_pdx214.dtb"
PROFILE="los24"
KERNEL_IMG=""
GSI_SRC_DIR=""
ROM_ZIP=""
USERDATA_GB=8
ACTION=""
FORCE_DL=0
RELEASE_TAG="${RELEASE_TAG:-latest}"
TMP_REMOTE="/data/local/tmp/kexec_stage"
TARGET="/data/kexec"
OS_TARGET="/data/kexec_os"
GSI_TARGET="/data/kexec_gsi"

while [ $# -gt 0 ]; do
    case "$1" in
        --download)    FORCE_DL=1 ;;
        --profile)     PROFILE="$2"; shift ;;
        --kernel)      KERNEL_IMG="$2"; shift ;;
        --rom)         ROM_ZIP="$2"; PROFILE="los24"; shift ;;
        --userdata-gb) USERDATA_GB="$2"; shift ;;
        --gsi-dir)     GSI_SRC_DIR="$2"; PROFILE="los20-gsi"; shift ;;
        --stage-rom)   ACTION="stage-rom" ;;
        --boot-rom)    ACTION="boot-rom" ;;
        --stage-ufs)   ACTION="stage-ufs" ;;
        --boot-ufs)    ACTION="boot-ufs" ;;
        --boot-shell)  ACTION="boot-shell" ;;
        -h|--help)
            echo "Usage: $0 [--profile los24|los20-gsi] [--rom ROM.zip [--userdata-gb 8]] [--gsi-dir DIR] [--download] [--kernel PATH] [--stage-rom|--boot-rom|--stage-ufs|--boot-ufs|--boot-shell]"
            exit 0 ;;
        *)
            KERNEL_IMG="$1" ;;
    esac
    shift
done

if [ "$PROFILE" = "los20-gsi" ]; then
    LAUNCHER="$REPO_ROOT/kexec/profiles/los20-gsi/boot_kexec.sh"
    DEFAULT_KERNEL_NAME="Image.los20gsi"
    DEFAULT_INITRD_NAME="initrd_los20gsi.img"
    PROFILE_BUNDLE="xper5-los20gsi.zip"
else
    LAUNCHER="$REPO_ROOT/kexec/profiles/los24/boot_kexec.sh"
    DEFAULT_KERNEL_NAME="Image.los24rom"
    DEFAULT_INITRD_NAME="initrd_los24rom.img"
    PROFILE_BUNDLE="xper5-los24rom.zip"
fi

detect_github_repo() {
    if [ -n "${GITHUB_REPO:-}" ]; then
        echo "$GITHUB_REPO"
        return
    fi
    local url
    url="$(git -C "$REPO_ROOT" remote get-url origin 2>/dev/null || true)"
    if echo "$url" | grep -qE 'github\.com[:/]'; then
        echo "$url" | sed -E 's#.*github\.com[:/]([^/]+/[^/.]+)(\.git)?$#\1#'
    else
        echo "Ultra119/xper5"
    fi
}

download_release_bundle() {
    local asset="$1"
    local slug url tmpzip
    slug="$(detect_github_repo)"
    if [ "${RELEASE_TAG}" = "latest" ]; then
        url="https://github.com/${slug}/releases/latest/download/${asset}"
    else
        url="https://github.com/${slug}/releases/download/${RELEASE_TAG}/${asset}"
    fi
    echo "[*] Downloading ${asset} from ${slug} (${RELEASE_TAG} release)..."
    tmpzip="$(mktemp /tmp/xper5_bundle.XXXXXX.zip)"
    if ! curl -fL --retry 3 -o "$tmpzip" "$url"; then
        rm -f "$tmpzip"
        echo "[-] Failed to download $url" >&2
        echo "    Either build locally with 'bash build.sh --with-kernel' or set GITHUB_REPO=owner/repo." >&2
        exit 1
    fi
    if command -v unzip >/dev/null 2>&1; then
        unzip -oq "$tmpzip" -d "$REPO_ROOT"
    else
        python3 -m zipfile -e "$tmpzip" "$REPO_ROOT"
    fi
    rm -f "$tmpzip"
}

# Ensure all required kexec prebuilt binaries exist (download missing bundles from GitHub Release)
mkdir -p "$PREBUILT"
CORE_FILES=(busybox f2fs_pin_check initrd_shell.img kexec kexec_dtb_patch kexec_mod.ko kexec_mod_arm64.ko redir.so)
if [ "$PROFILE" != "los20-gsi" ]; then
    CORE_FILES+=(ckb_key_fetch)
fi
NEED_CORE="$FORCE_DL"
for f in "${CORE_FILES[@]}"; do
    [ -f "$PREBUILT/$f" ] || NEED_CORE=1
done
if [ "$NEED_CORE" -eq 1 ]; then
    download_release_bundle "xper5-kexec-core.zip"
fi

NEED_PROFILE="$FORCE_DL"
[ -f "$PREBUILT/$DEFAULT_INITRD_NAME" ] || NEED_PROFILE=1
if [ -z "$KERNEL_IMG" ] && [ ! -f "$PREBUILT/$DEFAULT_KERNEL_NAME" ]; then
    NEED_PROFILE=1
fi
if [ "$NEED_PROFILE" -eq 1 ]; then
    download_release_bundle "$PROFILE_BUNDLE"
fi

REQUIRED_FILES=("${CORE_FILES[@]}" "$DEFAULT_INITRD_NAME")
if [ -z "$KERNEL_IMG" ]; then
    KERNEL_IMG="$PREBUILT/$DEFAULT_KERNEL_NAME"
fi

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

to_adb_path() {
    local real_adb
    real_adb="$(readlink -f "$(command -v "$ADB_BIN" 2>/dev/null || echo "$ADB_BIN")" 2>/dev/null || echo "$ADB_BIN")"
    case "$ADB_BIN:$real_adb" in
        *.exe:*|*:*.exe|*/mnt/*) wslpath -m "$1" 2>/dev/null || echo "$1" ;;
        *)                       echo "$1" ;;
    esac
}

echo "=== Deploying kexec platform to $TARGET ==="

if ! "$ADB_BIN" shell "su -c id" 2>/dev/null | grep -q "uid=0"; then
    echo "[-] Root (su) is not active on device. Enable root first (bash root.sh or APK)." >&2
    exit 1
fi

"$ADB_BIN" shell "rm -rf $TMP_REMOTE && mkdir -p $TMP_REMOTE"

for f in "${REQUIRED_FILES[@]}"; do
    "$ADB_BIN" push "$(to_adb_path "$PREBUILT/$f")" "$TMP_REMOTE/$f" >/dev/null
done

"$ADB_BIN" push "$(to_adb_path "$DTB")" "$TMP_REMOTE/live_pdx214.dtb" >/dev/null
"$ADB_BIN" push "$(to_adb_path "$LAUNCHER")" "$TMP_REMOTE/boot_kexec.sh" >/dev/null

if [ ! -f "$KERNEL_IMG" ]; then
    echo "[-] Kernel image not found: $KERNEL_IMG" >&2
    exit 1
fi
echo "[*] Pushing kernel image: $KERNEL_IMG -> $TARGET/$DEFAULT_KERNEL_NAME"
"$ADB_BIN" push "$(to_adb_path "$KERNEL_IMG")" "$TMP_REMOTE/$DEFAULT_KERNEL_NAME" >/dev/null

"$ADB_BIN" shell "su -c '
mkdir -p $TARGET
rm -f $TARGET/Image.rom $TARGET/initrd_rom.img $TARGET/Image.xperia $TARGET/initrd_android.img
cp -f $TMP_REMOTE/* $TARGET/
rm -rf $TMP_REMOTE
sed -i \"s/\r\$//\" $TARGET/boot_kexec.sh
chmod 755 $TARGET/boot_kexec.sh $TARGET/busybox $TARGET/f2fs_pin_check $TARGET/kexec $TARGET/kexec_dtb_patch
[ -f $TARGET/ckb_key_fetch ] && chmod 755 $TARGET/ckb_key_fetch || true
chmod 644 $TARGET/*.ko $TARGET/redir.so $TARGET/*.dtb $TARGET/*.img $TARGET/$DEFAULT_KERNEL_NAME
ls -lh $TARGET
'"

if [ -n "$ROM_ZIP" ]; then
    if [ ! -f "$ROM_ZIP" ]; then
        echo "[-] ROM zip not found: $ROM_ZIP" >&2
        exit 1
    fi
    case "$ADB_BIN" in
        *.exe) ROM_STAGE="$REPO_ROOT/prebuilt/.rom_stage_$$"; mkdir -p "$ROM_STAGE" ;;
        *)     ROM_STAGE="$(mktemp -d /tmp/xper5_rom_stage.XXXXXX)" ;;
    esac
    trap 'rm -rf "$ROM_STAGE"' EXIT
    echo ""
    echo "=== Extracting & F2FS-pinning Custom ROM from $(basename "$ROM_ZIP") -> $OS_TARGET ==="
    python3 "$REPO_ROOT/kexec/host/extract_rom_zip.py" "$ROM_ZIP" -o "$ROM_STAGE"

    # Create clean ext4 RW images (userdata, metadata, persist)
    echo "[*] Creating fresh ext4 userdata (${USERDATA_GB} GiB), metadata (16 MiB), persist (32 MiB)..."
    truncate -s "${USERDATA_GB}G" "$ROM_STAGE/userdata.img" && mke2fs -t ext4 -F -q -L userdata "$ROM_STAGE/userdata.img"
    truncate -s 16M "$ROM_STAGE/metadata.img" && mke2fs -t ext4 -F -q -L metadata "$ROM_STAGE/metadata.img"
    truncate -s 32M "$ROM_STAGE/persist.img"  && mke2fs -t ext4 -F -q -L persist  "$ROM_STAGE/persist.img"

    "$ADB_BIN" shell "su -c 'rm -rf /data/kexec_gsi $OS_TARGET && mkdir -p $OS_TARGET && chmod 700 $OS_TARGET'"
    RO_FOUND=""
    for img in system system_ext product vendor odm vendor_dlkm; do
        if [ -f "$ROM_STAGE/${img}.img" ]; then
            RO_FOUND="$RO_FOUND $img"
            echo "[*] Pushing & pinning RO ${img}.img..."
            "$ADB_BIN" push "$(to_adb_path "$ROM_STAGE/${img}.img")" "/data/local/tmp/${img}.img"
            "$ADB_BIN" shell "su -c '$TARGET/f2fs_pin_check copy /data/local/tmp/${img}.img $OS_TARGET/${img}.img 10 > /dev/null && rm -f /data/local/tmp/${img}.img'"
            echo "[+] Pinned $OS_TARGET/${img}.img"
        fi
    done
    RO_FOUND="${RO_FOUND# }"
    for img in userdata metadata persist; do
        echo "[*] Pushing & pinning RW ${img}.img..."
        "$ADB_BIN" push "$(to_adb_path "$ROM_STAGE/${img}.img")" "/data/local/tmp/${img}.img"
        "$ADB_BIN" shell "su -c '$TARGET/f2fs_pin_check copy /data/local/tmp/${img}.img $OS_TARGET/${img}.img 10 > /dev/null && rm -f /data/local/tmp/${img}.img'"
        echo "[+] Pinned $OS_TARGET/${img}.img"
    done
    ROM_NAME="$(basename "$ROM_ZIP" .zip)"
    "$ADB_BIN" shell "su -c 'cat << EOF > $OS_TARGET/os.conf
TYPE=rom
NAME=$ROM_NAME
KERNEL=$TARGET/$DEFAULT_KERNEL_NAME
INITRD=$TARGET/$DEFAULT_INITRD_NAME
RO_PARTS=\"$RO_FOUND\"
RW_PARTS=\"userdata metadata persist\"
EOF
chmod 600 $OS_TARGET/os.conf
ls -lh $OS_TARGET'"
fi

if [ -n "$GSI_SRC_DIR" ]; then
    echo ""
    echo "=== Staging & F2FS-pinning GSI images from $GSI_SRC_DIR -> $GSI_TARGET ==="
    "$ADB_BIN" shell "su -c 'mkdir -p $GSI_TARGET && chmod 700 $GSI_TARGET'"
    for img in system userdata metadata persist; do
        SRC="$GSI_SRC_DIR/${img}.img"
        if [ ! -f "$SRC" ]; then
            echo "[-] Missing GSI image: $SRC" >&2
            exit 1
        fi
        echo "[*] Pushing & pinning ${img}.img..."
        "$ADB_BIN" push "$(to_adb_path "$SRC")" "/data/local/tmp/${img}.img"
        "$ADB_BIN" shell "su -c '$TARGET/f2fs_pin_check copy /data/local/tmp/${img}.img $GSI_TARGET/${img}.img 10 > /dev/null && rm -f /data/local/tmp/${img}.img'"
        echo "[+] Pinned $GSI_TARGET/${img}.img"
    done
fi

case "$ACTION" in
    stage-rom)  exec bash "$REPO_ROOT/boot.sh" --rom --stage-only ;;
    boot-rom)   exec bash "$REPO_ROOT/boot.sh" --rom ;;
    stage-ufs)  exec bash "$REPO_ROOT/boot.sh" --ufs --stage-only ;;
    boot-ufs)   exec bash "$REPO_ROOT/boot.sh" --ufs ;;
    boot-shell) exec bash "$REPO_ROOT/boot.sh" --shell ;;
    *)
        echo ""
        echo "[+] Deployed to $TARGET! Next steps:"
        echo "    Dry-run stage Custom ROM : bash boot.sh --rom --stage-only"
        echo "    Boot Custom ROM          : bash boot.sh --rom"
        echo "    Boot minimal shell       : bash boot.sh --shell"
        ;;
esac
