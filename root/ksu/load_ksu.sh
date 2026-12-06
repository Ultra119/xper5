#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
DEVICE_DIR="${WORKSPACE_DIR}/device/sog05-5.4.210"

adb_local_path() {
    if command -v wslpath >/dev/null 2>&1 && [[ "$(readlink -f "$(command -v adb)")" == *.exe ]]; then
        wslpath -w "$1"
    else
        printf '%s\n' "$1"
    fi
}

echo "=== Loading KernelSU LKM for Sony Xperia 5 III (SOG05) ==="

KSU_KO="${WORKSPACE_DIR}/prebuilt/root/kernelsu.ko"
if [ ! -f "$KSU_KO" ]; then
    SLUG="${GITHUB_REPO:-$(git -C "$WORKSPACE_DIR" remote get-url origin 2>/dev/null | sed -E 's#.*github\.com[:/]([^/]+/[^/.]+)(\.git)?$#\1#' || echo Ultra119/xper5)}"
    if [ "${RELEASE_TAG:-latest}" = "latest" ]; then
        BUNDLE_URL="https://github.com/${SLUG}/releases/latest/download/xper5-root-cli.zip"
    else
        BUNDLE_URL="https://github.com/${SLUG}/releases/download/${RELEASE_TAG}/xper5-root-cli.zip"
    fi
    echo "[*] Downloading xper5-root-cli.zip from ${SLUG} (${RELEASE_TAG:-latest} release)..."
    TMP_ZIP="$(mktemp /tmp/xper5_root_cli.XXXXXX.zip)"
    if curl -fL --retry 3 -o "$TMP_ZIP" "$BUNDLE_URL"; then
        if command -v unzip >/dev/null 2>&1; then
            unzip -oq "$TMP_ZIP" -d "$WORKSPACE_DIR"
        else
            python3 -m zipfile -e "$TMP_ZIP" "$WORKSPACE_DIR"
        fi
    fi
    rm -f "$TMP_ZIP"
    if [ ! -f "$KSU_KO" ]; then
        echo "[-] Error: $KSU_KO not found locally and release download failed!"
        exit 1
    fi
fi

echo "[*] Checking temporary root status..."
if ! adb shell "/data/local/tmp/su -c id" 2>/dev/null | grep -q "uid=0"; then
    echo "[-] Temporary root is not active! Running deploy_sog05.sh first..."
    bash "${WORKSPACE_DIR}/root/exploit/deploy_sog05.sh"
fi

echo "[*] Leaking current boot KASLR text base via hardware perf counter..."
LEAK_OUTPUT=$(adb shell "DIAG_LEAK_ONLY=1 /data/local/tmp/gl" 2>/dev/null || true)
LIVE_TEXT_BASE=$(echo "$LEAK_OUTPUT" | grep -o 'text_base=[0-9a-fA-F]*' | cut -d= -f2 || true)

if [ -n "$LIVE_TEXT_BASE" ]; then
    echo "[+] Live kernel text_base detected: 0x${LIVE_TEXT_BASE}"
    KALLSYMS_PATH="${DEVICE_DIR}/kallsyms.txt"
    if [ ! -f "$KALLSYMS_PATH" ] && [ -f "${DEVICE_DIR}/kallsyms.gz" ]; then
        KALLSYMS_PATH="${DEVICE_DIR}/kallsyms.gz"
    fi
    WORK_KSU="$(mktemp /tmp/kernelsu.XXXXXX.ko)"
    trap 'rm -f "$WORK_KSU"' EXIT
    cp "$KSU_KO" "$WORK_KSU"
    if ! python3 "${SCRIPT_DIR}/resolve_symbols.py" \
        "$WORK_KSU" \
        "$KALLSYMS_PATH" \
        "${DEVICE_DIR}/Module.symvers" \
        "0x${LIVE_TEXT_BASE}"; then
        echo "[-] Error: Failed to resolve kernel symbols! Aborting to avoid kernel crash."
        exit 1
    fi
else
    echo "[-] Error: Failed to leak live KASLR text_base via DIAG_LEAK_ONLY!"
    exit 1
fi

echo "[*] Transferring dynamically adapted kernelsu.ko to /data/local/tmp/..."
adb push "$(adb_local_path "$WORK_KSU")" /data/local/tmp/kernelsu.ko

echo "[*] Cleaning up legacy Magisk artifacts from device..."
adb shell "/data/local/tmp/su -c 'rm -rf /data/local/tmp/magisk* /data/adb/magisk'" 2>/dev/null || true

echo "[*] Preparing /data/adb/ksu directory on device..."
adb shell "/data/local/tmp/su -c 'mkdir -p /data/adb/ksu && chmod 755 /data/adb /data/adb/ksu'" 2>/dev/null || true

if adb shell "cat /proc/modules" 2>/dev/null | grep -q "kernelsu"; then
    echo "[*] Older kernelsu module detected in kernel. Unloading before inserting updated module..."
    adb shell "/data/local/tmp/su -c 'rmmod kernelsu'" 2>/dev/null || true
    sleep 1
fi

echo "[*] Starting real-time dmesg capture to live_kernel.log..."
adb shell "/data/local/tmp/su -c 'dmesg -w'" > "${WORKSPACE_DIR}/live_kernel.log" 2>&1 &
LOGGER_PID=$!
sleep 1

echo "[*] Inserting module into live kernel..."
adb shell "/data/local/tmp/su -c 'insmod /data/local/tmp/kernelsu.ko'" 2>&1 || true

sleep 2
kill $LOGGER_PID 2>/dev/null || true

echo "[*] Verifying module in live kernel..."
MODULE_STATUS=$(adb shell "/data/local/tmp/su -c 'cat /proc/modules'" 2>/dev/null | grep -i "kernelsu" || true)

if [ -n "$MODULE_STATUS" ]; then
    echo "[+] Found loaded module: $MODULE_STATUS"
    echo "[*] Auto-crowning manager app (BakaSU / OriginSU / KernelSU)..."
    # BakaSU retains com.resukisu.resukisu as its default applicationId for backward compatibility.
    for pkg in com.resukisu.resukisu org.bakasu.bakasu com.originsu.manager me.weishu.kernelsu com.sukisu.ultra; do
        M_LINE=$(adb shell "pm list packages -U 2>/dev/null | grep -m1 '^package:${pkg} ' || grep -m1 '^${pkg} ' /data/system/packages.list 2>/dev/null" 2>/dev/null || true)
        M_UID=$(echo "$M_LINE" | sed -nE 's/.*uid:([0-9]+).*/\1/p' | head -n1 || true)
        if [ -z "$M_UID" ]; then
            M_UID=$(echo "$M_LINE" | awk '{print $2}' | grep -E '^[0-9]+$' | head -n1 || true)
        fi
        if [ -n "$M_UID" ]; then
            echo "[+] Detected $pkg (UID $M_UID), crowning as manager in kernel..."
            adb shell "/data/local/tmp/su -c 'echo $M_UID > /sys/module/kernelsu/parameters/ksu_debug_manager_appid'"
            break
        fi
    done
    echo "[*] Checking KernelSU kernel initialization logs:"
    adb shell "/data/local/tmp/su -c 'dmesg | grep -i kernelsu | tail -n 20'" 2>/dev/null || true
    
    if adb shell "[ -f /data/adb/ksud ]" 2>/dev/null; then
        echo "[*] Configuring SELinux policies for LSPosed & userspace daemons..."
        adb shell "/data/local/tmp/su -c '/data/adb/ksud sepolicy patch \"permissive kernel\"'" 2>/dev/null || true
        adb shell "/data/local/tmp/su -c '/data/adb/ksud sepolicy patch \"allow kernel service_manager_type service_manager { add find }\"'" 2>/dev/null || true
        adb shell "/data/local/tmp/su -c '/data/adb/ksud sepolicy patch \"allow kernel default_android_service service_manager { add find }\"'" 2>/dev/null || true
        adb shell "/data/local/tmp/su -c '/data/adb/ksud sepolicy patch \"allow kernel serial_service service_manager { add find }\"'" 2>/dev/null || true
        adb shell "/data/local/tmp/su -c '/data/adb/ksud sepolicy patch \"allow kernel package_service service_manager { add find }\"'" 2>/dev/null || true
        adb shell "/data/local/tmp/su -c 'sed -i \"s/--propagation slave //g\" /data/adb/modules/zygisk_lsposed/service.sh 2>/dev/null || true'" 2>/dev/null || true

        echo "[*] Initializing KernelSU userspace daemon & modules..."
        adb shell "/data/local/tmp/su -c 'chmod 755 /data/adb/ksud && nohup /data/adb/ksud post-fs-data >/dev/null 2>&1 &'" 2>/dev/null || true
        sleep 2
        adb shell "/data/local/tmp/su -c 'nohup /data/adb/ksud services >/dev/null 2>&1 &'" 2>/dev/null || true
        adb shell "/data/local/tmp/su -c 'nohup /data/adb/ksud boot-completed >/dev/null 2>&1 &'" 2>/dev/null || true
    fi

    echo "=========================================================="
    echo "[+] SUCCESS! KernelSU is loaded into the kernel."
    echo "[+] You can now open BakaSU on your phone to manage root permissions."
else
    echo "[-] insmod failed! Module is not present in /proc/modules."
    echo "[*] Checking dmesg for kernel diagnostic logs:"
    adb shell "/data/local/tmp/su -c 'dmesg | grep -i -E \"(kernelsu|module)\" | tail -n 25'" 2>/dev/null || adb shell "dmesg | grep -i -E '(kernelsu|module)' | tail -n 25" || true
    exit 1
fi

