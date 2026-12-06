#!/bin/sh
BB=/bin/busybox
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PS1='xperia-gsi-init# '

$BB mkdir -p /proc /sys /dev /tmp /newroot /sbin /usr/bin /usr/sbin
$BB --install -s /bin 2>/dev/null || true

$BB mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
log() {
    $BB echo "<0>[KEXEC-GSI] $*" > /dev/kmsg 2>/dev/null || true
}

M_PROC=$($BB mount -t proc proc /proc 2>&1); RC_PROC=$?
M_SYS=$($BB mount -t sysfs sysfs /sys 2>&1); RC_SYS=$?
$BB mkdir -p /dev/socket /dev/block /dev/block/by-name /dev/input /dev/graphics /dev/selinux /dev/pts /dev/shm /dev/mapper /dev/.kexec_bin /dev/.kexec_ovl /dev/.kexec_empty_mods
$BB chmod 755 /dev/socket /dev/block /dev/input /dev/graphics /dev/selinux
# Pre-create /dev/device-mapper (10:236) before switch_root: kernel devtmpfs only creates
# /dev/mapper/control, so without /dev/device-mapper ueventd's DeviceMapper::Instance() singleton
# fails open() during /sys/block/dm-0 coldboot and caches fd_=-1 forever, leaving
# /dev/block/mapper/by-uuid/* missing and stalling apexd --unmount-all ~142s on reboot!
[ -c /dev/device-mapper ] || $BB mknod -m 600 /dev/device-mapper c 10 236 2>/dev/null || true
$BB mount -t devpts devpts /dev/pts 2>/dev/null || true
$BB mkdir -p /sys/kernel/config
M_CFG=$($BB mount -t configfs none /sys/kernel/config 2>&1); RC_CFG=$?
M_SEL=$($BB mount -t selinuxfs selinuxfs /sys/fs/selinux 2>&1); RC_SEL=$?

# Copy static tools into devtmpfs (keep filename "busybox" so applet dispatch works!)
KBB=/dev/.kexec_bin/busybox
$BB cp /bin/busybox "$KBB" && $BB chmod 755 "$KBB"
$BB ln -sf busybox /dev/.kexec_bin/sh
$BB cp /bin/nbd_client /dev/.kexec_bin/nbd_client && $BB chmod 755 /dev/.kexec_bin/nbd_client
$BB cp /bin/qmi_dsd_enable /dev/.kexec_bin/qmi_dsd_enable && $BB chmod 755 /dev/.kexec_bin/qmi_dsd_enable
$BB cp /etc/fstab.nbd /dev/.kexec_ovl/fstab.default
$BB touch /dev/.kexec_ovl/empty.rc

led() {
    $BB echo "$1" > /sys/class/leds/red/brightness 2>/dev/null || true
    $BB echo "$2" > /sys/class/leds/green/brightness 2>/dev/null || true
    $BB echo "$3" > /sys/class/leds/blue/brightness 2>/dev/null || true
}

# Solid BLUE = initrd_android started
led 0 0 255
log "========================================================"
log "XPERIA 5 III KEXEC ANDROID (LINEAGEOS 20 OVER USB-NBD)"
log "UNAME: $($BB uname -a)"
log "MOUNTS rc: proc=$RC_PROC($M_PROC) sys=$RC_SYS($M_SYS) cfg=$RC_CFG($M_CFG) selinux=$RC_SEL($M_SEL)"
log "SYS_LS: $($BB ls /sys 2>&1 | $BB tr '\n' ' ')"
log "UDC_LS: $($BB ls -la /sys/class/udc 2>&1 | $BB tr '\n' ' ')"
log "SSUSB:  $($BB ls /sys/devices/platform/soc/a600000.ssusb/mode 2>&1)"
log "========================================================"

# Detect Internal-UFS mode (/etc/kexec_ufs/ injected in RAM-only CPIO overlay by boot_kexec.sh --ufs)
UFS_MODE=0
HOLD_UFS=0
NATIVE_USB=0
if [ -f /etc/kexec_ufs/dm_key.txt ] && [ -f /etc/kexec_ufs/system.ext ] && \
   [ -f /etc/kexec_ufs/userdata.ext ] && [ -f /etc/kexec_ufs/metadata.ext ] && \
   [ -f /etc/kexec_ufs/persist.ext ]; then
    UFS_MODE=1
    [ -f /etc/kexec_ufs/hold ] && HOLD_UFS=1
    # In hands-free --ufs mode (without --hold), hand USB gadget control to Android for native MTP + ADB!
    [ "$HOLD_UFS" -eq 0 ] && NATIVE_USB=1
fi

# 0.5. SAFETY HARDWARE LOCK + Early ADSP warm-kexec bring-up BEFORE USB gadget / NBD!
# Lock ALL physical /dev/sd* strictly READ-ONLY (BLKROSET=1), except in UFS_MODE where
# /dev/sda (whole-disk) and /dev/sda84 stay writable ONLY for pinned dm-linear extents inside
# /data/kexec_gsi/ (every other sda1..83, sda85.., sdb*..sdf* remains kernel-locked READ-ONLY!).
w=0
while [ "$w" -lt 30 ] && [ ! -b /dev/sda57 ]; do
    w=$((w + 1))
    $BB usleep 100000 2>/dev/null || $BB sleep 1
done
lock_ufs_ro() {
    if [ "$UFS_MODE" -eq 1 ]; then
        for d in /dev/sd*; do
            [ -b "$d" ] || continue
            case "$d" in
                /dev/sda|/dev/sda84) continue ;;
            esac
            $BB blockdev --setro "$d" 2>/dev/null || true
        done
        log "SAFETY LOCK (UFS_MODE=1): All /dev/sd* EXCEPT /dev/sda84 locked READ-ONLY (BLKROSET)"
    else
        for d in /dev/sd*; do
            [ -b "$d" ] && $BB blockdev --setro "$d" 2>/dev/null || true
        done
        log "IRON RULE: All /dev/sd* UFS devices locked READ-ONLY (BLKROSET)"
    fi
}
lock_ufs_ro

# Unpack matching ROM kernel modules early so adsp_loader_dlkm can boot ADSP before switch_root
if [ -f /etc/rom_modules.tar.gz ]; then
    $BB mkdir -p /dev/.kexec_mods
    $BB tar -xzf /etc/rom_modules.tar.gz -C /dev/.kexec_mods 2>/dev/kmsg || log "WARN: unpack rom_modules failed"
    $BB chmod 644 /dev/.kexec_mods/*.ko /dev/.kexec_mods/modules.* 2>/dev/null || true
    log "Unpacked matching ROM kernel modules into /dev/.kexec_mods"
fi

$BB mkdir -p /mnt_fw /lib
if [ -b /dev/sda57 ] && $BB mount -t vfat -o ro,shortname=lower /dev/sda57 /mnt_fw 2>/dev/kmsg; then
    $BB ln -sfn /mnt_fw/image /lib/firmware
    # Load adsp_loader_dlkm (+ dependencies) if boot_adsp sysfs is modular
    if [ ! -e /sys/kernel/boot_adsp/boot ] && [ -f /dev/.kexec_mods/adsp_loader_dlkm.ko ]; then
        for m in q6_pdr_dlkm.ko q6_notifier_dlkm.ko snd_event_dlkm.ko apr_dlkm.ko adsp_loader_dlkm.ko; do
            [ -f "/dev/.kexec_mods/$m" ] && $BB insmod "/dev/.kexec_mods/$m" 2>/dev/kmsg || true
        done
        $BB usleep 200000 2>/dev/null || $BB sleep 1
    fi
    SLPI_SUBSYS=""
    CDSP_SUBSYS=""
    for s in /sys/bus/msm_subsys/devices/subsys*; do
        sname="$($BB cat "$s/name" 2>/dev/null)"
        if [ "$sname" = "adsp" ] || [ "$sname" = "slpi" ] || [ "$sname" = "cdsp" ] || [ "$sname" = "modem" ]; then
            $BB echo related > "$s/restart_level" 2>/dev/null || true
            log "Set $s ($sname) restart_level=$($BB cat "$s/restart_level" 2>/dev/null)"
            [ "$sname" = "slpi" ] && SLPI_SUBSYS="$s"
            [ "$sname" = "cdsp" ] && CDSP_SUBSYS="$s"
        fi
    done
    log "Early ADSP warm-kexec boot starting..."
    $BB echo 1 > /sys/kernel/boot_adsp/boot 2>/dev/kmsg || true
    w=0
    while [ "$w" -lt 30 ] && [ ! -d /sys/class/power_supply/battery ]; do
        w=$((w + 1))
        $BB usleep 200000 2>/dev/null || $BB sleep 1
    done
    if [ ! -d /sys/class/power_supply/battery ] && [ -w /sys/kernel/boot_adsp/ssr ]; then
        log "Syncing ADSP GLINK-SMEM via RELATED SSR..."
        $BB echo 1 > /sys/kernel/boot_adsp/ssr 2>/dev/kmsg || true
        w=0
        while [ "$w" -lt 30 ] && [ ! -d /sys/class/power_supply/battery ]; do
            w=$((w + 1))
            $BB usleep 200000 2>/dev/null || $BB sleep 1
        done
    fi
    if [ -d /sys/class/power_supply/battery ]; then
        log "ADSP + pmic_glink UP! battery=$($BB cat /sys/class/power_supply/battery/capacity 2>/dev/null)% status=$($BB cat /sys/class/power_supply/battery/status 2>/dev/null) uV=$($BB cat /sys/class/power_supply/battery/voltage_now 2>/dev/null)"
        # Let ucsi_glink finish its initial DWC3 LPM transition before UDC bind
        $BB usleep 500000 2>/dev/null || $BB sleep 1
    else
        log "WARN: /sys/class/power_supply/battery not ready after early ADSP boot"
    fi
    if [ -w /sys/kernel/boot_slpi/boot ] && [ -n "$SLPI_SUBSYS" ]; then
        log "Early SLPI warm-kexec boot starting..."
        $BB echo 1 > /sys/kernel/boot_slpi/boot 2>/dev/kmsg || true
        w=0
        while [ "$w" -lt 15 ] && [ "$($BB cat "$SLPI_SUBSYS/state" 2>/dev/null)" != "ONLINE" ]; do
            w=$((w + 1))
            $BB usleep 200000 2>/dev/null || $BB sleep 1
        done
        log "SLPI state=$($BB cat "$SLPI_SUBSYS/state" 2>/dev/null)"
    fi
    if [ -w /sys/kernel/boot_cdsp/boot ] && [ -n "$CDSP_SUBSYS" ]; then
        log "Early CDSP warm-kexec boot starting..."
        $BB echo 1 > /sys/kernel/boot_cdsp/boot 2>/dev/kmsg || true
        w=0
        while [ "$w" -lt 15 ] && [ "$($BB cat "$CDSP_SUBSYS/state" 2>/dev/null)" != "ONLINE" ]; do
            w=$((w + 1))
            $BB usleep 200000 2>/dev/null || $BB sleep 1
        done
        log "CDSP state=$($BB cat "$CDSP_SUBSYS/state" 2>/dev/null)"
    fi
    $BB rm -f /lib/firmware
    $BB umount /mnt_fw 2>/dev/null || true
else
    log "WARN: could not mount /dev/sda57 RO for early ADSP firmware"
fi

# 1. USB Gadget setup:
#    - NATIVE_USB=1 (--ufs hands-free): leave configfs clean for Android init (native MTP + USB ADB!),
#      only ensure a600000.ssusb is in peripheral mode so USB works even if UCSI/ADSP is offline.
#    - NATIVE_USB=0 (USB-NBD or --ufs --hold): bring up Composite ACM (COMx) + NCM (426 Mbps Ethernet).
USB_IF=""
if [ "$NATIVE_USB" -eq 1 ]; then
    MODE_ERR=$($BB echo peripheral > /sys/devices/platform/soc/a600000.ssusb/mode 2>&1); MODE_RC=$?
    log "NATIVE_USB=1: Leaving configfs clean for Android MTP+ADB (SSUSB mode=peripheral rc=$MODE_RC $MODE_ERR)"
    $BB ip link set lo up 2>/dev/null || $BB ifconfig lo 127.0.0.1 up 2>/dev/null || true
    $BB umount /sys/kernel/config 2>/dev/null || true
else
    G=/sys/kernel/config/usb_gadget/g1
    $BB mkdir -p $G $G/strings/0x409 $G/configs/c.1/strings/0x409
    $BB echo 0x1d6b > $G/idVendor
    $BB echo 0x0105 > $G/idProduct
    $BB echo 0x0200 > $G/bcdUSB
    $BB echo 0xef > $G/bDeviceClass
    $BB echo 0x02 > $G/bDeviceSubClass
    $BB echo 0x01 > $G/bDeviceProtocol
    $BB echo "XperiaKexec" > $G/strings/0x409/manufacturer
    $BB echo "Xperia5III-Linux-ACM+NCM" > $G/strings/0x409/product
    $BB echo "PDX214KEXEC2" > $G/strings/0x409/serialnumber
    $BB echo "ACM+NCM" > $G/configs/c.1/strings/0x409/configuration
    $BB echo 250 > $G/configs/c.1/MaxPower

    $BB mkdir -p $G/functions/acm.usb0 $G/functions/ncm.usb0
    $BB ln -s $G/functions/acm.usb0 $G/configs/c.1/ 2>/dev/null || true
    $BB ln -s $G/functions/ncm.usb0 $G/configs/c.1/ 2>/dev/null || true

    UDC=$($BB ls /sys/class/udc 2>/dev/null | $BB grep -v dummy | $BB head -n 1)
    [ -z "$UDC" ] && UDC="a600000.dwc3"
    BIND_ERR=$($BB echo "$UDC" > $G/UDC 2>&1); BIND_RC=$?
    log "UDC bind [$UDC] rc=$BIND_RC ($BIND_ERR)"
    MODE_ERR=$($BB echo peripheral > /sys/devices/platform/soc/a600000.ssusb/mode 2>&1); MODE_RC=$?
    $BB echo on > /sys/devices/platform/soc/a600000.ssusb/power/control 2>/dev/null || true
    $BB echo on > /sys/devices/platform/soc/a600000.ssusb/a600000.dwc3/power/control 2>/dev/null || true
    log "SSUSB mode=peripheral rc=$MODE_RC ($MODE_ERR)"

    # Wait up to 3s for usb0 netdev to appear, then configure 192.168.7.2/24 + udhcpd
    w=0
    while [ "$w" -lt 6 ]; do
        for cand in usb0 ncm0; do
            if [ -d "/sys/class/net/$cand" ]; then
                USB_IF="$cand"
                break
            fi
        done
        [ -n "$USB_IF" ] && break
        w=$((w + 1))
        $BB usleep 500000 2>/dev/null || $BB sleep 1
    done

    log "Netdevs: $($BB ls /sys/class/net 2>/dev/null | $BB tr '\n' ' ') | USB_IF=[$USB_IF] | UDC_STATE=$($BB cat /sys/class/udc/$UDC/state 2>/dev/null)"
    $BB ip link set lo up 2>/dev/null || $BB ifconfig lo 127.0.0.1 up 2>/dev/null || true
    if [ -n "$USB_IF" ]; then
        $BB ip addr flush dev "$USB_IF" 2>/dev/null || true
        $BB ip addr add 192.168.7.2/24 dev "$USB_IF" 2>/dev/kmsg || true
        $BB ip link set "$USB_IF" up 2>/dev/kmsg || true
        $BB ifconfig "$USB_IF" 192.168.7.2 netmask 255.255.255.0 up 2>/dev/kmsg || true
        # Pin 192.168.7.0/24 + 192.168.7.1/32 in RT_TABLE_LOCAL (255, matched by rule 0 before netd!)
        # and add pref 100/101 ip rules above Android netd's 10000..32000 unreachable policy rules!
        $BB echo 0 > /proc/sys/net/ipv4/conf/all/rp_filter 2>/dev/null || true
        $BB echo 0 > "/proc/sys/net/ipv4/conf/$USB_IF/rp_filter" 2>/dev/null || true
        $BB ip route replace 192.168.7.1/32 dev "$USB_IF" src 192.168.7.2 table 255 2>/dev/kmsg || true
        $BB ip route replace 192.168.7.0/24 dev "$USB_IF" src 192.168.7.2 table 255 2>/dev/kmsg || true
        $BB ip rule add pref 100 to 192.168.7.0/24 lookup 254 2>/dev/kmsg || true
        $BB ip rule add pref 101 from 192.168.7.0/24 lookup 254 2>/dev/kmsg || true
        log "IF_ADDR: $($BB ip -4 addr show dev "$USB_IF" 2>/dev/null | $BB tr '\n' ' ')"
        cat << DHCPEOF > /dev/.kexec_udhcpd.conf
start 192.168.7.1
end 192.168.7.1
interface $USB_IF
opt subnet 255.255.255.0
opt lease 86400
lease_file /dev/.kexec_udhcpd.leases
DHCPEOF
        $BB touch /dev/.kexec_udhcpd.leases
        "$KBB" udhcpd -f /dev/.kexec_udhcpd.conf >/dev/kmsg 2>&1 &
        log "USB_IF=$USB_IF configured at 192.168.7.2/24 (table 255 pinned) + udhcpd offering 192.168.7.1"
        # Live /dev/kmsg stream to PC kmsg_receiver:10810 (from t=0.000s, survives switch_root; backs off cleanly if no receiver)
        (
            kmsg_fails=0
            while [ "$kmsg_fails" -lt 20 ]; do
                if "$KBB" nc -z -w 1 192.168.7.1 10810 2>/dev/null; then
                    kmsg_fails=0
                    "$KBB" cat /dev/kmsg 2>/dev/null | "$KBB" nc 192.168.7.1 10810 2>/dev/null || true
                else
                    kmsg_fails=$((kmsg_fails + 1))
                fi
                "$KBB" sleep 3
            done
        ) &
    else
        log "ERROR: No usb0/ncm0 interface appeared!"
    fi

    # Spawn persistent debug root shells (pre-switch_root COM4 + telnet :2323)
    (
        $BB sleep 1
        "$KBB" telnetd -p 2323 -l /dev/.kexec_bin/sh 2>/dev/null || true
        if [ ! -c /dev/ttyGS0 ] && [ -r /sys/class/tty/ttyGS0/dev ]; then
            DEVNUM=$($BB cat /sys/class/tty/ttyGS0/dev)
            $BB mknod -m 666 /dev/ttyGS0 c "${DEVNUM%:*}" "${DEVNUM#*:}" 2>/dev/null || true
        fi
        if [ -c /dev/ttyGS0 ]; then
            $BB echo $$ > /dev/.kexec_tty_pid
            while [ ! -f /dev/.kexec_go ]; do
                "$KBB" stty -F /dev/ttyGS0 115200 cs8 -cstopb -parenb echo icrnl onlcr 2>/dev/null || true
                "$KBB" setsid /dev/.kexec_bin/sh -i </dev/ttyGS0 >/dev/ttyGS0 2>&1
                "$KBB" sleep 1
            done
        fi
    ) &
fi

# 2. Re-apply hardware RO lock on physical UFS partitions
lock_ufs_ro

# 3. Attach multi-partition Custom ROM (or GSI) via Internal-UFS (dm-default-key + pinned dm-linear)
#    OR fallback to PC USB-NBD (192.168.7.1:10809)
OS_TYPE="rom"
RO_PARTS="system system_ext product vendor odm vendor_dlkm"
RW_PARTS="userdata metadata persist"
if [ "$UFS_MODE" -eq 1 ]; then
    if [ -f /etc/kexec_ufs/os.conf ]; then
        . /etc/kexec_ufs/os.conf
        [ -n "${TYPE:-}" ] && OS_TYPE="$TYPE"
    elif [ ! -f /etc/kexec_ufs/vendor.ext ]; then
        OS_TYPE="gsi"
        RO_PARTS="system"
    fi
    log "INTERNAL-UFS MODE ($OS_TYPE): Unlocking pinned extents via HWKM dm-default-key (zero PC/USB)..."
    read -r DM_NAME DM_LEN DM_CIPHER DM_IVOFF DM_START DM_SS DM_HW DM_KSIZE DM_HEXKEY < /etc/kexec_ufs/dm_key.txt
    M_UDATA=$(/bin/dm_setup default-key rw udata_dm "$DM_LEN" "$DM_CIPHER" "$DM_HEXKEY" /dev/sda84 "$DM_START" 2>/dev/kmsg)
    if [ -z "$M_UDATA" ]; then
        led 255 0 0
        log "ERROR: dm_setup default-key failed! Staying in debug shell."
        $BB rm -rf /etc/kexec_ufs
        while true; do $BB sleep 60; done
    fi
    $BB mknod -m 600 /dev/block/kexec_udata_dm b "${M_UDATA%:*}" "${M_UDATA#*:}" 2>/dev/null || true

    DM_FAIL=0
    for p in $RO_PARTS; do
        M_DEV=$(/bin/dm_setup linear ro "kexec_$p" /dev/block/kexec_udata_dm "/etc/kexec_ufs/${p}.ext" 2>/dev/kmsg)
        if [ -z "$M_DEV" ]; then
            log "ERROR: dm_setup linear ro failed for $p"
            DM_FAIL=1
        else
            $BB mknod -m 600 "/dev/block/kexec_$p" b "${M_DEV%:*}" "${M_DEV#*:}" 2>/dev/null || true
            $BB blockdev --setro "/dev/block/kexec_$p" 2>/dev/null || true
            log "Mapped RO /dev/block/kexec_$p ($M_DEV)"
        fi
    done
    for p in $RW_PARTS; do
        M_DEV=$(/bin/dm_setup linear rw "kexec_$p" /dev/block/kexec_udata_dm "/etc/kexec_ufs/${p}.ext" 2>/dev/kmsg)
        if [ -z "$M_DEV" ]; then
            log "ERROR: dm_setup linear rw failed for $p"
            DM_FAIL=1
        else
            $BB mknod -m 600 "/dev/block/kexec_$p" b "${M_DEV%:*}" "${M_DEV#*:}" 2>/dev/null || true
            log "Mapped RW /dev/block/kexec_$p ($M_DEV)"
        fi
    done

    # Preserve ephemeral camera CKB key in initrd tmpfs until /vendor is mounted, then wipe /etc/kexec_ufs
    [ -f /etc/kexec_ufs/ckb.bin ] && $BB mv -f /etc/kexec_ufs/ckb.bin /tmp/.kexec_ckb.bin 2>/dev/null || true
    # Immediately wipe ephemeral HWKM key from initramfs RAM
    $BB rm -rf /etc/kexec_ufs

    if [ "$DM_FAIL" -ne 0 ]; then
        led 255 0 0
        log "ERROR: one or more dm_setup linear mappings failed! Staying in debug shell."
        while true; do $BB sleep 60; done
    fi

    $BB cp /etc/fstab.ufs /dev/.kexec_ovl/fstab.default
    SYS_DEV=/dev/block/kexec_system
    META_DEV=/dev/block/kexec_metadata
    PERS_DEV=/dev/block/kexec_persist
    log "INTERNAL-UFS READY! dm-default-key=$M_UDATA type=$OS_TYPE"
else
    # Wait for PC NBD server at 192.168.7.1:10809 (up to 90s; blink BLUE<->GREEN while waiting)
    NBD_HOST="192.168.7.1"
    NBD_PORT="10809"
    NBD_OK=0
    i=0
    while [ "$i" -lt 90 ]; do
        i=$((i + 1))
        if [ $((i % 2)) -eq 0 ]; then led 0 255 0; else led 0 0 255; fi
        if [ -n "$USB_IF" ] && ! $BB ip -4 addr show dev "$USB_IF" 2>/dev/null | $BB grep -q 192.168.7.2; then
            $BB ifconfig "$USB_IF" 192.168.7.2 netmask 255.255.255.0 up 2>/dev/null || true
        fi
        if /dev/.kexec_bin/nbd_client "$NBD_HOST" "$NBD_PORT" system /dev/nbd0 >/dev/kmsg 2>&1; then
            NBD_OK=1
            break
        fi
        $BB sleep 1
    done

    if [ "$NBD_OK" -ne 1 ]; then
        led 255 0 0
        log "ERROR: Could not connect to PC NBD server $NBD_HOST:$NBD_PORT after 90s! Staying in debug shell."
        while true; do $BB sleep 60; done
    fi

    log "Connected /dev/nbd0 (system.img)! Attaching userdata, metadata, persist..."
    /dev/.kexec_bin/nbd_client "$NBD_HOST" "$NBD_PORT" userdata /dev/nbd1 >/dev/kmsg 2>&1 || log "WARN: userdata nbd1 failed"
    /dev/.kexec_bin/nbd_client "$NBD_HOST" "$NBD_PORT" metadata /dev/nbd2 >/dev/kmsg 2>&1 || log "WARN: metadata nbd2 failed"
    /dev/.kexec_bin/nbd_client "$NBD_HOST" "$NBD_PORT" persist  /dev/nbd3 >/dev/kmsg 2>&1 || log "WARN: persist nbd3 failed"
    SYS_DEV=/dev/nbd0
    META_DEV=/dev/nbd2
    PERS_DEV=/dev/nbd3
fi

# 4. In GSI mode only, attach strictly READ-ONLY stock vendor_a & odm_a slices from UFS super (/dev/sda83)
if [ "$OS_TYPE" = "gsi" ] || [ ! -b /dev/block/kexec_vendor ]; then
    $BB losetup -r -o 4390387712 /dev/loop0 /dev/sda83 >/dev/kmsg 2>&1 || log "ERROR: losetup vendor_a failed"
    $BB losetup -r -o 5529141248 /dev/loop1 /dev/sda83 >/dev/kmsg 2>&1 || log "ERROR: losetup odm_a failed"
    $BB blockdev --setro /dev/loop0 2>/dev/null || true
    $BB blockdev --setro /dev/loop1 2>/dev/null || true
fi

# 4.5. Non-destructive RAM-backed virtual EFS (9.1 MiB) + virtual TA (2 MiB) + virtual FRP (512 KiB)!
# Real UFS TA (sda1), frp (sda6), fsg (sda7), fsc (sda32), modemst1 (sda33), modemst2 (sda34) remain kernel-locked BLKROSET=1.
$BB mkdir -p /dev/.kexec_efs
if [ -b /dev/sda33 ] && [ -b /dev/sda34 ] && [ -b /dev/sda32 ] && [ -b /dev/sda7 ]; then
    for n in 2 3 4 5 6 7; do
        [ -b "/dev/loop$n" ] || $BB mknod -m 660 "/dev/loop$n" b 7 "$n" 2>/dev/null || true
    done
    $BB dd if=/dev/sda33 of=/dev/.kexec_efs/modemst1.img bs=131072 2>/dev/null || log "WARN: dd modemst1 failed"
    $BB dd if=/dev/sda34 of=/dev/.kexec_efs/modemst2.img bs=131072 2>/dev/null || log "WARN: dd modemst2 failed"
    $BB dd if=/dev/sda32 of=/dev/.kexec_efs/fsc.img      bs=131072 2>/dev/null || log "WARN: dd fsc failed"
    $BB dd if=/dev/sda7  of=/dev/.kexec_efs/fsg.img      bs=131072 2>/dev/null || log "WARN: dd fsg failed"
    $BB losetup /dev/loop2 /dev/.kexec_efs/modemst1.img >/dev/kmsg 2>&1 || log "WARN: losetup loop2 failed"
    $BB losetup /dev/loop3 /dev/.kexec_efs/modemst2.img >/dev/kmsg 2>&1 || log "WARN: losetup loop3 failed"
    $BB losetup /dev/loop4 /dev/.kexec_efs/fsc.img      >/dev/kmsg 2>&1 || log "WARN: losetup loop4 failed"
    $BB losetup /dev/loop5 /dev/.kexec_efs/fsg.img      >/dev/kmsg 2>&1 || log "WARN: losetup loop5 failed"
    $BB chmod 0666 /dev/loop2 /dev/loop3 /dev/loop4 /dev/loop5 2>/dev/null || true
    if [ -b /dev/sda1 ]; then
        $BB dd if=/dev/sda1 of=/dev/.kexec_efs/TA.img bs=131072 2>/dev/null || log "WARN: dd TA failed"
        $BB losetup /dev/loop6 /dev/.kexec_efs/TA.img >/dev/kmsg 2>&1 || log "WARN: losetup loop6 failed"
        $BB chmod 0666 /dev/loop6 2>/dev/null || true
    fi
    if [ -b /dev/sda6 ]; then
        $BB dd if=/dev/sda6 of=/dev/.kexec_efs/frp.img bs=131072 2>/dev/null || log "WARN: dd frp failed"
        $BB losetup /dev/loop7 /dev/.kexec_efs/frp.img >/dev/kmsg 2>&1 || log "WARN: losetup loop7 failed"
        $BB chown 1000:1000 /dev/loop7 2>/dev/null || true
        $BB chmod 0660 /dev/loop7 2>/dev/null || true
    fi
    log "RAM-EFS/TA/FRP ready: loop2=modemst1 loop3=modemst2 loop4=fsc loop5=fsg loop6=TA loop7=frp (physical UFS strictly RO)"
fi

# 5. Mount full Custom ROM (system/system_ext/product/vendor/odm/vendor_dlkm) OR GSI + isolated metadata/persist
# Plus ALL standard Android 13-17 first_stage_init tmpfs mounts (including /bootstrap-apex for A15-17!)
mount_ro_auto() {
    $BB mount -t erofs -o ro "$1" "$2" 2>/dev/null || $BB mount -t ext4 -o ro "$1" "$2"
}
mount_ro_auto "$SYS_DEV" /newroot || { led 255 0 0; log "ERROR: mount $SYS_DEV failed"; while true; do $BB sleep 60; done; }
if [ "$OS_TYPE" = "rom" ] && [ -b /dev/block/kexec_vendor ]; then
    [ -b /dev/block/kexec_system_ext ]  && { mount_ro_auto /dev/block/kexec_system_ext  /newroot/system_ext  || log "ERROR: mount system_ext failed"; }
    [ -b /dev/block/kexec_product ]     && { mount_ro_auto /dev/block/kexec_product     /newroot/product     || log "ERROR: mount product failed"; }
    mount_ro_auto /dev/block/kexec_vendor /newroot/vendor || log "ERROR: mount vendor failed"
    [ -b /dev/block/kexec_odm ]         && { mount_ro_auto /dev/block/kexec_odm         /newroot/odm         || log "ERROR: mount odm failed"; }
    [ -b /dev/block/kexec_vendor_dlkm ] && { mount_ro_auto /dev/block/kexec_vendor_dlkm /newroot/vendor_dlkm || log "WARN: mount vendor_dlkm failed"; }
else
    mount_ro_auto /dev/loop0 /newroot/vendor || log "ERROR: mount vendor_a failed"
    mount_ro_auto /dev/loop1 /newroot/odm    || log "ERROR: mount odm_a failed"
fi
$BB mount -t ext4 -o ro /dev/sda66 /newroot/oem    || log "WARN: mount oem_a failed"
$BB mount -t ext4 -o rw,noatime,nosuid,nodev "$META_DEV" /newroot/metadata || log "WARN: mount metadata failed"

$BB mount -t tmpfs -o noexec,nosuid,nodev,mode=0755,uid=0,gid=1000 tmpfs /newroot/mnt
$BB mkdir -p /newroot/mnt/vendor /newroot/mnt/vendor/persist /newroot/mnt/product /newroot/mnt/oem
$BB mount -t ext4 -o ro /dev/sda66 /newroot/mnt/oem 2>/dev/null || true
$BB mount -t ext4 -o rw,noatime,nosuid,nodev "$PERS_DEV" /newroot/mnt/vendor/persist || log "WARN: mount persist failed"
# One-time RO auto-seed of isolated persist.img from kernel-locked physical /dev/sda3 (sensor registry, BT/Wi-Fi calibration)
if [ ! -d /newroot/mnt/vendor/persist/sensors ] && [ -b /dev/sda3 ]; then
    $BB mkdir -p /tmp/stock_persist
    if $BB mount -t ext4 -o ro,noload /dev/sda3 /tmp/stock_persist 2>/dev/kmsg; then
        $BB cp -a /tmp/stock_persist/. /newroot/mnt/vendor/persist/ 2>/dev/null || true
        $BB umount /tmp/stock_persist 2>/dev/null || true
        log "Seeded isolated persist.img strictly RO from /dev/sda3 (sensors/calibration ready)"
    else
        log "WARN: could not mount /dev/sda3 RO to seed persist"
    fi
fi
$BB mount -t tmpfs -o noexec,nosuid,nodev,mode=0755,uid=0,gid=0 tmpfs /newroot/apex
[ -d /newroot/bootstrap-apex ] && $BB mount -t tmpfs -o noexec,nosuid,nodev,mode=0755,uid=0,gid=0 tmpfs /newroot/bootstrap-apex
$BB mount -t tmpfs -o noexec,nosuid,nodev,mode=0755,uid=0,gid=0 tmpfs /newroot/linkerconfig
$BB mount -t tmpfs -o noexec,nosuid,nodev,mode=0755,uid=0,gid=0 tmpfs /newroot/debug_ramdisk
$BB mount -t tmpfs -o noexec,nosuid,nodev,mode=0755,uid=0,gid=0 tmpfs /newroot/second_stage_resources

# 6. Apply Iron-Rule & matching-kernel-module bind-mounts over /system and /vendor
$BB mount --bind /dev/.kexec_ovl/fstab.default /newroot/vendor/etc/fstab.default
if [ -d /dev/.kexec_mods ] && [ -d /newroot/vendor_dlkm/lib/modules ]; then
    # Preserve ROM's modules.load & modules.blocklist so vendor_modprobe.sh loads every expected driver
    for mf in modules.load modules.blocklist; do
        [ -f "/newroot/vendor_dlkm/lib/modules/$mf" ] && $BB cp -f "/newroot/vendor_dlkm/lib/modules/$mf" "/dev/.kexec_mods/$mf" 2>/dev/null || true
    done
    $BB chmod 644 /dev/.kexec_mods/modules.* 2>/dev/null || true
    $BB mount --bind /dev/.kexec_mods /newroot/vendor_dlkm/lib/modules
    log "Bind-mounted matching kexec .ko modules over /vendor_dlkm/lib/modules"
elif [ -d /newroot/vendor/lib/modules ] && [ ! -L /newroot/vendor/lib/modules ]; then
    $BB mount --bind /dev/.kexec_empty_mods /newroot/vendor/lib/modules
fi
# Use Sony Lahaina QSSI audio policy XML so Android 13 AudioPolicyManager loads primary HAL out of the box
if [ -f /newroot/vendor/etc/audio/sku_lahaina_qssi/audio_policy_configuration.xml ] && \
   [ -f /newroot/vendor/etc/audio/sku_lahaina/audio_policy_configuration.xml ]; then
    $BB mount --bind /newroot/vendor/etc/audio/sku_lahaina_qssi/audio_policy_configuration.xml \
                     /newroot/vendor/etc/audio/sku_lahaina/audio_policy_configuration.xml
fi

# Mask USB gadget teardown & ipacm services ONLY when usb0/NBD debug gadget is active (NATIVE_USB=0)
if [ "$NATIVE_USB" -eq 0 ]; then
    for rc in \
        /newroot/system/etc/init/hw/init.usb.configfs.rc \
        /newroot/system/etc/init/hw/init.usb.rc \
        /newroot/system/etc/init/usbd.rc \
        /newroot/vendor/etc/init/hw/init.qcom.usb.rc \
        /newroot/vendor/etc/init/init.sony.usb.rc \
        /newroot/vendor/etc/init/android.hardware.usb@1.2-service-qti.rc \
        /newroot/vendor/etc/init/android.hardware.usb-service.qti.rc \
        /newroot/vendor/etc/init/android.hardware.usb.gadget-service.qti.rc \
        /newroot/vendor/etc/init/ipacm.rc \
        /newroot/vendor/etc/init/vendor.ipacm.rc; do
        [ -f "$rc" ] && $BB mount --bind /dev/.kexec_ovl/empty.rc "$rc"
    done
fi

# Point Sony TrimArea daemon (tad) directly to volatile RAM /dev/loop6 (never physical /dev/sda1!)
if [ -f /newroot/odm/etc/init/init.sony-platform.rc ] && [ -f /dev/.kexec_efs/TA.img ]; then
    $BB sed \
        -e 's|/dev/block/bootdevice/by-name/TA|/dev/loop6|g' \
        /newroot/odm/etc/init/init.sony-platform.rc > /dev/.kexec_ovl/init.sony-platform.rc
    $BB chmod 644 /dev/.kexec_ovl/init.sony-platform.rc
    $BB mount --bind /dev/.kexec_ovl/init.sony-platform.rc /newroot/odm/etc/init/init.sony-platform.rc
fi

# Gate vendor.rmt_storage (disabled at boot) until guardian redirects bootdevice/by-name/* -> RAM loops
if [ -f /newroot/vendor/etc/init/vendor.qti.rmt_storage.rc ]; then
    cat << 'RMTEOF' > /dev/.kexec_ovl/vendor.qti.rmt_storage.rc
service vendor.rmt_storage /vendor/bin/rmt_storage
    class core
    user root
    shutdown critical
    ioprio rt 0
    disabled
RMTEOF
    $BB chmod 644 /dev/.kexec_ovl/vendor.qti.rmt_storage.rc
    $BB mount --bind /dev/.kexec_ovl/vendor.qti.rmt_storage.rc /newroot/vendor/etc/init/vendor.qti.rmt_storage.rc
fi

# Mask flash-writing/bootctrl/TA/QSEE-TZ/OTA-verifier services!
for rc in \
    /newroot/system/etc/init/update_verifier.rc \
    /newroot/system/etc/init/update_engine.rc \
    /newroot/vendor/etc/init/init.sony.usb.eng.rc \
    /newroot/vendor/etc/init/android.hardware.boot@1.1-service.rc \
    /newroot/vendor/etc/init/android.hardware.boot-service.qti.rc \
    /newroot/vendor/etc/init/android.hardware.biometrics.fingerprint@2.1-service-rbs.rc \
    /newroot/vendor/etc/init/dataqti.rc \
    /newroot/vendor/etc/init/qseecomd.rc \
    /newroot/vendor/etc/init/vendor.qti.hardware.qseecom@1.0-service.rc \
    /newroot/vendor/etc/init/vendor.qti.hardware.soter@1.0-service.rc \
    /newroot/vendor/etc/init/vendor.qti.hardware.qteeconnector@1.0-service.rc \
    /newroot/vendor/etc/init/vendor.qti.hardware.secureprocessor@1.0.rc \
    /newroot/vendor/etc/init/vendor.qti.hardware.trustedui@1.0-service-qti.rc \
    /newroot/vendor/etc/init/vendor.qti.hardware.tui_comm@1.0-service-qti.rc \
    /newroot/vendor/etc/init/vendor.qti.hardware.eid@1.0-service.rc \
    /newroot/vendor/etc/init/vendor.semc.hardware.ifaa@1.0-service.rc \
    /newroot/vendor/etc/init/vendor.semc.hardware.secd@1.1-service.rc \
    /newroot/vendor/etc/init/android.hardware.identity-service-qti.rc \
    /newroot/vendor/etc/init/android.hardware.drm@1.3-service.widevine.rc \
    /newroot/vendor/etc/init/vendor.qti.adsprpc-guestos-service.rc \
    /newroot/vendor/etc/init/vendor.qti.audio-adsprpc-service.rc \
    /newroot/vendor/etc/init/keymasterd.rc \
    /newroot/vendor/etc/init/android.hardware.keymaster@4.1-service-qti.rc \
    /newroot/vendor/etc/init/android.hardware.gatekeeper@1.0-service-qti.rc \
    /newroot/vendor/etc/init/wait_for_keymaster.rc \
    /newroot/vendor/etc/init/lota.rc \
    /newroot/vendor/etc/init/init.sony.idd.rc \
    /newroot/vendor/etc/init/vendor_flash_recovery.rc \
    /newroot/vendor/etc/init/trigger_ffu.rc \
    /newroot/vendor/etc/init/nv_updater.rc; do
    [ -f "$rc" ] && $BB mount --bind /dev/.kexec_ovl/empty.rc "$rc"
done

# Mask fingerprint feature XML while fingerprint HAL is masked so Android 17's
# HidlToAidlSensorAdapter does not spin system_server/hwservicemanager/logd at >100% CPU in idle!
$BB printf '<?xml version="1.0" encoding="utf-8"?>\n<permissions></permissions>\n' > /dev/.kexec_ovl/empty_permissions.xml
$BB chmod 644 /dev/.kexec_ovl/empty_permissions.xml
for pxml in \
    /newroot/vendor/etc/permissions/android.hardware.fingerprint.xml \
    /newroot/odm/etc/permissions/android.hardware.fingerprint.xml; do
    [ -f "$pxml" ] && $BB mount --bind /dev/.kexec_ovl/empty_permissions.xml "$pxml"
done

# Mask VINTF manifests for masked HALs so hwservicemanager returns nullptr immediately
# instead of blocking vold (IBootControl -> supportsCheckpoint -> system_server!) and UsbService (IUsb)!
$BB printf '<manifest version="1.0" type="device"></manifest>\n' > /dev/.kexec_ovl/empty_manifest.xml
$BB chmod 644 /dev/.kexec_ovl/empty_manifest.xml
if [ "$NATIVE_USB" -eq 0 ]; then
    for umf in \
        /newroot/vendor/etc/vintf/manifest/android.hardware.usb@1.2-service.xml \
        /newroot/vendor/etc/vintf/manifest/android.hardware.usb-service.qti.xml \
        /newroot/vendor/etc/vintf/manifest/android.hardware.usb.gadget-service.qti.xml; do
        [ -f "$umf" ] && $BB mount --bind /dev/.kexec_ovl/empty_manifest.xml "$umf"
    done
fi
for mf in \
    /newroot/vendor/etc/vintf/manifest/android.hardware.boot@1.1.xml \
    /newroot/vendor/etc/vintf/manifest/boot-service.qti.xml \
    /newroot/vendor/etc/vintf/manifest/manifest_android.hardware.drm@1.3-service.widevine.xml; do
    [ -f "$mf" ] && $BB mount --bind /dev/.kexec_ovl/empty_manifest.xml "$mf"
done
for vmf in /newroot/vendor/etc/vintf/manifest.xml /newroot/vendor/etc/vintf/manifest_lahaina.xml; do
    if [ -f "$vmf" ]; then
        bname=$($BB basename "$vmf")
        $BB awk '
            /<hal / { in_hal=1; buf=$0 "\n"; next }
            in_hal {
                buf = buf $0 "\n"
                if (/<\/hal>/) {
                    in_hal=0
                    if (buf !~ /android\.hardware\.(gatekeeper|keymaster|identity|biometrics\.fingerprint)|vendor\.egistec\.hardware\.fingerprint|vendor\.semc\.hardware\.(secd|ifaa)|vendor\.somc\.hardware\.(security\.secd|ifaa)|vendor\.qti\.hardware\.(qseecom|soter|qteeconnector|secureprocessor|trustedui|tui_comm|eid)/) {
                        printf "%s", buf
                    }
                    buf=""
                }
                next
            }
            { print }
        ' "$vmf" > "/dev/.kexec_ovl/$bname"
        $BB chmod 644 "/dev/.kexec_ovl/$bname"
        $BB mount --bind "/dev/.kexec_ovl/$bname" "$vmf"
    fi
done

# Dynamic volatile-RAM patch on /vendor/lib64/libsomc_chokoballkeymgr.so:
# Injects the ephemeral 48-byte decrypted CKB key (fetched from Stock secd@1.1 into RAM overlay)
# so Sony Excalibur camera AI/SNPE plugins (ObjectDet/FaceDet/ColorCtrl/HDR) run on CDSP without qseecomd!
if [ -f /tmp/.kexec_ckb.bin ] && [ -f /newroot/vendor/lib64/libsomc_chokoballkeymgr.so ] && [ -x /bin/patch_ckb ]; then
    $BB cp /newroot/vendor/lib64/libsomc_chokoballkeymgr.so /dev/.kexec_ovl/libsomc_chokoballkeymgr.so
    if /bin/patch_ckb /dev/.kexec_ovl/libsomc_chokoballkeymgr.so /tmp/.kexec_ckb.bin 2>/dev/kmsg; then
        $BB chmod 644 /dev/.kexec_ovl/libsomc_chokoballkeymgr.so
        $BB mount --bind /dev/.kexec_ovl/libsomc_chokoballkeymgr.so /newroot/vendor/lib64/libsomc_chokoballkeymgr.so
        log "Bind-mounted RAM-patched libsomc_chokoballkeymgr.so (zero TrustZone / zero disk storage)"
    fi
fi
$BB rm -f /tmp/.kexec_ckb.bin

# Dynamic 4-byte volatile RAM patch on /system/lib64/libkm_compat.so (Android 13-17):
# Changes `cbz w0, <target>` -> `tbz w0, #1, <target>` inside KeyMintDevice::createKeyMintDevice()
# so SecurityLevel::TRUSTED_ENVIRONMENT (1) falls back to built-in PureSoft KeyMint without QSEE/TZ!
if [ -f /newroot/system/lib64/libkm_compat.so ] && [ -x /bin/patch_km_compat ]; then
    $BB cp /newroot/system/lib64/libkm_compat.so /dev/.kexec_ovl/libkm_compat.so
    if /bin/patch_km_compat /dev/.kexec_ovl/libkm_compat.so 2>/dev/kmsg; then
        $BB chmod 644 /dev/.kexec_ovl/libkm_compat.so
        $BB mount --bind /dev/.kexec_ovl/libkm_compat.so /newroot/system/lib64/libkm_compat.so
    fi
fi

# Surgically patch system init.rc in RAM to skip blocking update_verifier_nonencrypted
if [ -f /newroot/system/etc/init/hw/init.rc ]; then
    $BB sed -e 's|^\([[:space:]]*exec_start update_verifier_nonencrypted\)|#kexec \1|' \
        /newroot/system/etc/init/hw/init.rc > /dev/.kexec_ovl/init.rc
    $BB mount --bind /dev/.kexec_ovl/init.rc /newroot/system/etc/init/hw/init.rc
fi

# Surgically patch init.qcom.rc, init.qti.kernel.rc, init.target.rc, and init.vendor.sensors.rc in RAM:
# - Prevent warm-kexec DSP/NPU/CVP/modem cold-boot PIL collisions (already hyp_assigned by stock!)
# - Prevent wait_for_keymaster blocking mount_all --late (/data on /dev/nbd1)
# - Prevent rw spunvm mount (Iron Rule)
for vrc in \
    /newroot/vendor/etc/init/hw/init.qcom.rc \
    /newroot/vendor/etc/init/hw/init.qti.kernel.rc \
    /newroot/vendor/etc/init/hw/init.target.rc \
    /newroot/vendor/etc/init/init.vendor.sensors.rc; do
    if [ -f "$vrc" ]; then
        bname=$($BB basename "$vrc")
        $BB sed \
            -e 's|^\([[:space:]]*write /sys/kernel/boot_adsp/boot 1\)|#kexec \1|' \
            -e 's|^\([[:space:]]*write /sys/kernel/boot_cdsp/boot 1\)|#kexec \1|' \
            -e 's|^\([[:space:]]*write /sys/kernel/boot_slpi/boot 1\)|#kexec \1|' \
            -e 's|^\([[:space:]]*write /sys/devices/virtual/npu/msm_npu/boot 1\)|#kexec \1|' \
            -e 's|^\([[:space:]]*write /sys/devices/virtual/cvp/cvp/boot 1\)|#kexec \1|' \
            -e 's|^\([[:space:]]*exec_start wait_for_keymaster\)|#kexec \1|' \
            -e 's|^\([[:space:]]*wait /dev/block/bootdevice/by-name/spunvm\)|#kexec \1|' \
            -e 's|^\([[:space:]]*mount vfat /dev/block/bootdevice/by-name/spunvm\)|#kexec \1|' \
            "$vrc" > "/dev/.kexec_ovl/$bname"
        $BB mount --bind "/dev/.kexec_ovl/$bname" "$vrc"
    fi
done

if [ "$UFS_MODE" -eq 1 ] && [ "$HOLD_UFS" -eq 0 ]; then
    log "All internal-UFS filesystems & overlays mounted! Auto-booting Android in 1s (no PC needed)..."
    led 0 255 0
    $BB sleep 1
    $BB touch /dev/.kexec_go
else
    log "All filesystems & Iron-Rule overlays mounted! Waiting for /dev/.kexec_go (COM4 / telnet 192.168.7.2:2323 LIVE)..."
    led 0 255 0
    while [ ! -f /dev/.kexec_go ]; do
        $BB usleep 250000 2>/dev/null || $BB sleep 1
    done
fi
log "Trigger /dev/.kexec_go detected! Switching root -> Android /system/bin/init selinux_setup..."

# Hand off COM4 (/dev/ttyGS0) from pre-switch_root shell to Android-chroot shell
if [ -r /dev/.kexec_tty_pid ]; then
    $BB kill -9 $($BB cat /dev/.kexec_tty_pid 2>/dev/null) 2>/dev/null || true
fi

# Move pseudo-filesystems into /newroot and hand off PID 1 to LineageOS 20 init!
$BB mount --move /dev  /newroot/dev
$BB mount --move /proc /newroot/proc
$BB mount --move /sys  /newroot/sys

# Spawn post-switch_root Android-chroot guardian BEFORE switch_root so its root is /newroot:
# 1) Native-root telnetd on port 2324 + COM4 (/dev/ttyGS0) directly inside Android root namespace!
# 2) Keeps usb0 192.168.7.2/24, RT_TABLE_LOCAL (255) routes, pref 100/101 ip rules, and
#    iptables ACCEPT alive using RAM BusyBox so Android netd's "32000: unreachable" NEVER cuts off NBD!
NATIVE_USB="$NATIVE_USB" /newroot/dev/.kexec_bin/busybox chroot /newroot /dev/.kexec_bin/sh -c '
    BB=/dev/.kexec_bin/busybox
    export PATH=/system/bin:/vendor/bin:/dev/.kexec_bin
    if [ "${NATIVE_USB:-0}" -eq 0 ]; then
        "$BB" telnetd -p 2324 -l /dev/.kexec_bin/sh 2>/dev/null || true
        if [ -c /dev/ttyGS0 ]; then
            (
                while true; do
                    "$BB" stty -F /dev/ttyGS0 115200 cs8 -cstopb -parenb echo icrnl onlcr 2>/dev/null || true
                    "$BB" setsid /dev/.kexec_bin/sh -i </dev/ttyGS0 >/dev/ttyGS0 2>&1
                    "$BB" sleep 1
                done
            ) &
        fi
    fi
    ticks=0
    rmt_started=0
    dsd_enabled=0
    while true; do
        ticks=$((ticks + 1))
        # Ensure DRM/GPU/ION, touchscreen/key input, ALSA (/dev/snd/*), Sensors, Video/Media, BT/NFC, Modem/IPA/UIO, and FastRPC nodes stay accessible across devtmpfs/ueventd coldboot
        "$BB" chmod 0666 /dev/dri/card0 /dev/dri/renderD128 /dev/kgsl-3d0 /dev/ion /dev/uio0 /dev/loop2 /dev/loop3 /dev/loop4 /dev/loop5 /dev/loop6 2>/dev/null || true
        "$BB" chown 1000:1000 /dev/loop7 2>/dev/null || true
        "$BB" chmod 0660 /dev/loop7 2>/dev/null || true
        "$BB" chmod 0660 /dev/input/event* /dev/snd/* /dev/sensors /dev/qvr_external_sensor_ioctl /dev/video* /dev/v4l-subdev* /dev/media* /dev/synx_device /dev/btfmslim /dev/pn553 /dev/ipa /dev/ipaNatTable /dev/ipa_odl_ctl /dev/ipa_adpl /dev/wwan_ioctl /dev/smd11 /dev/smdcntl8 2>/dev/null || true
        "$BB" chown 1000:1000 /dev/subsys_* /dev/uio0 2>/dev/null || true
        "$BB" chmod 0640 /dev/subsys_* 2>/dev/null || true
        "$BB" chown 1001:1001 /dev/ipa /dev/ipaNatTable /dev/ipa_odl_ctl /dev/wwan_ioctl /dev/smd11 /dev/smdcntl8 2>/dev/null || true
        "$BB" chmod 0666 /dev/adsprpc-smd* 2>/dev/null || true
        # Zero-race RAM-EFS redirection: pin bootdevice/by-name/{modemst1,modemst2,fsc,fsg} -> /dev/loop2..5 before starting rmt_storage!
        if [ -d /dev/block/bootdevice/by-name ]; then
            for dir in /dev/block/bootdevice/by-name /dev/block/by-name; do
                [ -d "$dir" ] || continue
                cur=$($BB readlink "$dir/modemst1" 2>/dev/null || true)
                [ "$cur" = "/dev/loop2" ] || "$BB" ln -sfn /dev/loop2 "$dir/modemst1" 2>/dev/null || true
                cur=$($BB readlink "$dir/modemst2" 2>/dev/null || true)
                [ "$cur" = "/dev/loop3" ] || "$BB" ln -sfn /dev/loop3 "$dir/modemst2" 2>/dev/null || true
                cur=$($BB readlink "$dir/fsc" 2>/dev/null || true)
                [ "$cur" = "/dev/loop4" ] || "$BB" ln -sfn /dev/loop4 "$dir/fsc" 2>/dev/null || true
                cur=$($BB readlink "$dir/fsg" 2>/dev/null || true)
                [ "$cur" = "/dev/loop5" ] || "$BB" ln -sfn /dev/loop5 "$dir/fsg" 2>/dev/null || true
                cur=$($BB readlink "$dir/TA" 2>/dev/null || true)
                [ "$cur" = "/dev/loop6" ] || "$BB" ln -sfn /dev/loop6 "$dir/TA" 2>/dev/null || true
                cur=$($BB readlink "$dir/frp" 2>/dev/null || true)
                [ "$cur" = "/dev/loop7" ] || "$BB" ln -sfn /dev/loop7 "$dir/frp" 2>/dev/null || true
            done
            if [ "$rmt_started" -eq 0 ] && [ -c /dev/uio0 ]; then
                l1=$($BB readlink /dev/block/bootdevice/by-name/modemst1 2>/dev/null || true)
                l2=$($BB readlink /dev/block/bootdevice/by-name/modemst2 2>/dev/null || true)
                l3=$($BB readlink /dev/block/bootdevice/by-name/fsc 2>/dev/null || true)
                l4=$($BB readlink /dev/block/bootdevice/by-name/fsg 2>/dev/null || true)
                ro1=$($BB blockdev --getro /dev/sda33 2>/dev/null || true)
                ro2=$($BB blockdev --getro /dev/sda34 2>/dev/null || true)
                ro3=$($BB blockdev --getro /dev/sda32 2>/dev/null || true)
                ro4=$($BB blockdev --getro /dev/sda7 2>/dev/null || true)
                if [ "$l1" = "/dev/loop2" ] && [ "$l2" = "/dev/loop3" ] && [ "$l3" = "/dev/loop4" ] && [ "$l4" = "/dev/loop5" ] && \
                   [ "$ro1" = "1" ] && [ "$ro2" = "1" ] && [ "$ro3" = "1" ] && [ "$ro4" = "1" ]; then
                    rsvc=$(/system/bin/getprop init.svc.vendor.rmt_storage 2>/dev/null || true)
                    if [ "$rsvc" = "running" ]; then
                        rmt_started=1
                    else
                        /system/bin/setprop ctl.start vendor.rmt_storage 2>/dev/null || true
                    fi
                fi
            fi
        fi
        # Notify Modem QMI DSD data_service_switch=1 once QCRIL + SIM are loaded (fixes GSI DATA_SETTINGS_DISABLED 0x80f)
        if [ "$dsd_enabled" -eq 0 ] && [ "$rmt_started" -eq 1 ]; then
            qlock=$(/system/bin/getprop vendor.radio.qcril_pre_init_lock_held 2>/dev/null || true)
            simst=$(/system/bin/getprop gsm.sim.state 2>/dev/null || true)
            if [ "$qlock" = "0" ] && [ "$simst" = "LOADED" ] && [ -x /dev/.kexec_bin/qmi_dsd_enable ]; then
                if /dev/.kexec_bin/qmi_dsd_enable 2>/dev/null; then
                    dsd_enabled=1
                fi
            fi
        fi
        if [ -d /sys/class/net/usb0 ]; then
            if ! "$BB" ip -4 addr show dev usb0 2>/dev/null | "$BB" grep -q 192.168.7.2; then
                "$BB" ip addr add 192.168.7.2/24 dev usb0 2>/dev/null || true
                "$BB" ip link set usb0 up 2>/dev/null || true
            fi
            "$BB" ip route show table 255 2>/dev/null | "$BB" grep -q "192.168.7.1" || \
                "$BB" ip route replace 192.168.7.1/32 dev usb0 src 192.168.7.2 table 255 2>/dev/null || true
            "$BB" ip route show table 255 2>/dev/null | "$BB" grep -q "192.168.7.0/24" || \
                "$BB" ip route replace 192.168.7.0/24 dev usb0 src 192.168.7.2 table 255 2>/dev/null || true
            "$BB" ip rule show 2>/dev/null | "$BB" grep -q "192.168.7.0/24" || {
                "$BB" ip rule add pref 100 to 192.168.7.0/24 lookup 254 2>/dev/null || true
                "$BB" ip rule add pref 101 from 192.168.7.0/24 lookup 254 2>/dev/null || true
            }
            if [ -x /system/bin/iptables ]; then
                /system/bin/iptables -C INPUT -i usb0 -j ACCEPT 2>/dev/null || /system/bin/iptables -I INPUT 1 -i usb0 -j ACCEPT 2>/dev/null || true
                /system/bin/iptables -C OUTPUT -o usb0 -j ACCEPT 2>/dev/null || /system/bin/iptables -I OUTPUT 1 -o usb0 -j ACCEPT 2>/dev/null || true
            fi
        fi
        if [ "${NATIVE_USB:-0}" -eq 1 ] && [ "$ticks" -ge 120 ] && [ "$rmt_started" -eq 1 ]; then
            boot_done=$(/system/bin/getprop sys.boot_completed 2>/dev/null || true)
            if [ "$boot_done" = "1" ] && { [ "$dsd_enabled" -eq 1 ] || [ "$ticks" -ge 280 ]; }; then
                break
            fi
        fi
        if [ "$ticks" -lt 240 ]; then
            "$BB" usleep 250000 2>/dev/null || "$BB" sleep 1
        else
            "$BB" sleep 5
        fi
    done
' </dev/null >/dev/null 2>&1 &
$BB usleep 200000 2>/dev/null || $BB sleep 1

exec $BB switch_root /newroot /system/bin/init selinux_setup
