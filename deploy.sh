#!/usr/bin/env bash
# deploy.sh - Push kexec files (auto-downloading from GitHub Releases if missing locally) to Sony Xperia 5 III
#
# Usage:
#   bash deploy.sh                           # Push all /data/kexec/ files (downloads from GitHub Release if prebuilt/kexec/ is empty)
#   bash deploy.sh --download                # Force re-download latest release assets into prebuilt/kexec/
#   bash deploy.sh --kernel /path/to/Image   # Use a custom kernel Image
#   bash deploy.sh --gsi-dir /path/to/gsi    # Also push & F2FS-pin system/userdata/metadata/persist to /data/kexec_gsi/
#   bash deploy.sh --stage-ufs               # Deploy + dry-run verify internal-UFS kexec stage (no reboot)
#   bash deploy.sh --boot-ufs                # Deploy + boot LineageOS from internal UFS immediately
#   bash deploy.sh --boot-shell              # Deploy + boot minimal BusyBox USB-serial shell
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREBUILT="$REPO_ROOT/prebuilt/kexec"
DTB="$REPO_ROOT/device/sog05-5.4.210/live_pdx214.dtb"
LAUNCHER="$REPO_ROOT/kexec/launcher/boot_kexec.sh"
KERNEL_IMG=""
GSI_SRC_DIR=""
ACTION=""
FORCE_DL=0
RELEASE_TAG="${RELEASE_TAG:-latest}"
TMP_REMOTE="/data/local/tmp/kexec_stage"
TARGET="/data/kexec"
GSI_TARGET="/data/kexec_gsi"

while [ $# -gt 0 ]; do
    case "$1" in
        --download)   FORCE_DL=1 ;;
        --kernel)     KERNEL_IMG="$2"; shift ;;
        --gsi-dir)    GSI_SRC_DIR="$2"; shift ;;
        --stage-ufs)  ACTION="stage-ufs" ;;
        --boot-ufs)   ACTION="boot-ufs" ;;
        --boot-shell) ACTION="boot-shell" ;;
        -h|--help)
            echo "Usage: $0 [--download] [--kernel PATH] [--gsi-dir DIR] [--stage-ufs|--boot-ufs|--boot-shell]"
            exit 0 ;;
        *)
            KERNEL_IMG="$1" ;;
    esac
    shift
done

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

download_release_asset() {
    local asset="$1"
    local dest="$2"
    local slug url
    slug="$(detect_github_repo)"
    if [ "${RELEASE_TAG}" = "latest" ]; then
        url="https://github.com/${slug}/releases/latest/download/${asset}"
    else
        url="https://github.com/${slug}/releases/download/${RELEASE_TAG}/${asset}"
    fi
    echo "[*] Downloading ${asset} from ${slug} (${RELEASE_TAG} release)..."
    mkdir -p "$(dirname "$dest")"
    if ! curl -fL --retry 3 -o "$dest.tmp" "$url"; then
        rm -f "$dest.tmp"
        echo "[-] Failed to download $url" >&2
        echo "    Either build locally with 'bash build.sh --with-kernel' or set GITHUB_REPO=owner/repo." >&2
        exit 1
    fi
    mv -f "$dest.tmp" "$dest"
}

# Ensure all required kexec prebuilt binaries exist (download missing ones from GitHub Release)
mkdir -p "$PREBUILT"
REQUIRED_FILES=(busybox f2fs_pin_check initrd_android.img initrd_shell.img kexec kexec_dtb_patch kexec_mod.ko kexec_mod_arm64.ko redir.so)
for f in "${REQUIRED_FILES[@]}"; do
    if [ "$FORCE_DL" -eq 1 ] || [ ! -f "$PREBUILT/$f" ]; then
        download_release_asset "$f" "$PREBUILT/$f"
    fi
done

if [ -z "$KERNEL_IMG" ]; then
    KERNEL_IMG="$PREBUILT/Image.xperia"
    if [ "$FORCE_DL" -eq 1 ] || [ ! -f "$KERNEL_IMG" ]; then
        download_release_asset "Image.xperia" "$KERNEL_IMG"
    fi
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
echo "[*] Pushing kernel image: $KERNEL_IMG -> $TARGET/Image.xperia"
"$ADB_BIN" push "$(to_adb_path "$KERNEL_IMG")" "$TMP_REMOTE/Image.xperia" >/dev/null

"$ADB_BIN" shell "su -c '
mkdir -p $TARGET
cp -f $TMP_REMOTE/* $TARGET/
rm -rf $TMP_REMOTE
sed -i \"s/\r\$//\" $TARGET/boot_kexec.sh
chmod 755 $TARGET/boot_kexec.sh $TARGET/busybox $TARGET/f2fs_pin_check $TARGET/kexec $TARGET/kexec_dtb_patch
chmod 644 $TARGET/*.ko $TARGET/redir.so $TARGET/*.dtb $TARGET/*.img $TARGET/Image.xperia
ls -lh $TARGET
'"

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
    stage-ufs)  exec bash "$REPO_ROOT/boot.sh" --ufs --stage-only ;;
    boot-ufs)   exec bash "$REPO_ROOT/boot.sh" --ufs ;;
    boot-shell) exec bash "$REPO_ROOT/boot.sh" --shell ;;
    *)
        echo ""
        echo "[+] Deployed to $TARGET! Next steps:"
        echo "    Dry-run stage UFS GSI : bash boot.sh --ufs --stage-only"
        echo "    Boot UFS GSI          : bash boot.sh --ufs"
        echo "    Boot minimal shell    : bash boot.sh --shell"
        ;;
esac
