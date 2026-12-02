# xper5 — Volatile Root & In-Memory `kexec` for Sony Xperia 5 III (`SOG05` / `pdx214`)

Temporary **KernelSU-Next** LKM root and a general-purpose **in-memory `kexec` boot platform** (`kexec_mod` + `boot_kexec.sh`) for bootloader-locked Sony Xperia 5 III (`SM8350` / Android 13 stock kernel `5.4.210-qgki`).

The goal is to make it possible to boot **different kernels and operating systems** (custom or mainline Linux kernels, minimal BusyBox shells, Linux distros, or Android GSIs such as LineageOS 20.0) directly from RAM or isolated pinned images on internal storage. Stock partitions are never modified; holding **Power + Vol Up** (~10 s) always cold-reboots back to Stock Android.

## Target

| Item | Value |
| :--- | :--- |
| Device | Sony Xperia 5 III (`SOG05` / `pdx214`, `SM8350` Snapdragon 888) |
| Stock Kernel | `5.4.210-qgki-g55a0c74ba38a` (`aarch64`, Android 13) |
| Bootloader | Locked (`Bootloader unlock allowed: No`) |
| Hypervisor | Qualcomm Gunyah (EL2) — `kexec` runs at EL1 with live Stage-2 memory carving |

## Safety Notes

- **Back up critical partitions to PC first** (read-only): `ta`, `modemst1`, `modemst2`, `persist`, `fsc`, `fsg`.
- **Keep battery > 50% and phone cool** before running `kexec -e`.
- **Recovery:** Hold **Power + Vol Up** (~10 s) to return to untouched Stock Android.

---

## Quick Start (4 Root Scripts)

| Script | Purpose |
| :--- | :--- |
| `bash root.sh` | Obtain temp root & load KernelSU-Next on Stock Android over USB ADB |
| `bash build.sh [--with-kernel]` | *(Optional)* Rebuild all kexec LKMs, tools, initrds (and 5.4 guest kernel) from source |
| `bash deploy.sh [--gsi-dir DIR]` | Push `/data/kexec/` files (and optionally F2FS-pin GSI images to `/data/kexec_gsi/`) |
| `bash boot.sh --ufs \| --shell \| --android` | Dry-run stage (`--stage-only`) or boot a guest OS/kernel via `kexec -e` |

---

## 1. Root on Stock Android 13

You need root (`su`) on Stock Android before loading `kexec_mod*.ko`.

**Option A — On-device APK:**
1. Install [Shizuku](https://shizuku.rikka.app/), [BakaSU Manager](https://nightly.link/Baka-SU/BakaSU/workflows/build-manager/main/Manager-release.zip), and `app-arm64-v8a-release.apk` from [GitHub Releases](../../releases/latest).
2. Start Shizuku via Wireless Debugging.
3. Open the root app, grant Shizuku permission, and tap **One-click root**.

**Option B — PC over USB ADB:**
```bash
bash root.sh
```
*(Automatically downloads `kernelsu.ko` and `exploit_static` from GitHub Releases into `prebuilt/root/` if not already built locally.)*

> **Note:** Both `root.sh` and the One-click root app may require **2–3 attempts** to succeed. Keep the device **at rest** (idle and settled after boot), otherwise it can reboot during the process.

---

## 2. Booting a Custom Kernel via `kexec` (Minimal Kernel + Shell)

Compiled binaries (`Image.xperia`, `kexec_mod*.ko`, `kexec`, `redir.so`, `kexec_dtb_patch`, `f2fs_pin_check`, `busybox`, `initrd_android.img`, `initrd_shell.img`) are built automatically by GitHub Actions into [GitHub Releases (`latest`)](../../releases/latest) — either let `bash deploy.sh` download them automatically, or grab the single **`xper5-prebuilts-all-in-one.zip`** and unzip it at the repo root.

```bash
# 1. Deploy to /data/kexec/ (auto-downloads latest release assets if needed; pass --kernel /path/to/Image for your own kernel):
bash deploy.sh

# 2. Dry-run stage in RAM (verifies DTB carving and SEC_MD5 without rebooting):
bash boot.sh --shell --stage-only

# 3. Boot guest kernel + minimal BusyBox shell (stay-alive):
bash boot.sh --shell

# Optional: 22s diagnostic warm-reset boot (auto-returns to Stock Android with /sys/fs/pstore/console-ramoops-0):
bash boot.sh --shell --diag
```

When booted with `initrd_shell.img`, the phone enumerates over USB as a **USB Serial Device (`COMx` / `/dev/ttyACM0`)** with a root shell.

### Rebuilding from Source (Optional)

If you modify `kexec_mod`, the launcher/initrd tools, or the guest kernel, rebuild into `prebuilt/kexec/` using the root orchestrator or any component's own script (Linux / WSL2 with `gcc-aarch64-linux-gnu` and Clang 11):
```bash
# Rebuild everything:
bash build.sh                           # LKMs, tools & both initrds
bash build.sh --with-kernel             # + 5.4.229 guest kernel Image.xperia

# Or rebuild a single component:
bash kexec/mod/build.sh                 # kexec_mod_arm64.ko, kexec_mod.ko, redir.so
bash kexec/launcher/build_dtb_patch.sh  # kexec_dtb_patch
bash kexec/launcher/build_initrd_android.sh  # f2fs_pin_check, initrd_android.img
bash kexec/launcher/build_initrd_shell.sh    # initrd_shell.img
bash kexec/kernel/build.sh              # Image.xperia (5.4.229)
```

### What `boot_kexec.sh` Handles Automatically
- Blanks Stock Android display (`KEYCODE_SLEEP`) so active SDE MDP DMA does not fault the guest SMMU.
- Reads `/proc/kexec_secure_pages` (exposed by `kexec_mod_arm64.ko`) and runs `kexec_dtb_patch` to carve 2 MB-aligned holes around Gunyah Stage-2-locked pages (`SECURE_PAGE_MAGIC`) out of `/memory` and disable `qcom,ion-heap@14`.
- Disables Gunyah virtual watchdog (`wdt_diag_secs=0`) for stay-alive boots, or arms a 22 s auto-warm-reset (`--diag`) that preserves `/sys/fs/pstore/console-ramoops-0` on reboot.
- Strips `ramoops.*` from `/proc/cmdline` to avoid double-init crashes and appends `console=pstore-1 panic=0 nokaslr`.

---

## 3. Booting Android 13 (LineageOS 20.0 GSI)

LineageOS 20.0 (`arm64_bvN`, Android 13) can boot **completely standalone from internal UFS storage** (no PC or USB cable needed after one-time image setup) OR over USB-NBD for PC development. Stock `vendor_a` / `odm_a` / `oem_a` are mounted strictly read-only, and every physical UFS partition except `sda84` (accessed strictly inside verified pinned `dm-linear` extents) is kernel-locked `BLKROSET=1`.

### Option A — Untethered Internal UFS Boot (`/data/kexec_gsi/`, Recommended)

Stock `/data` (`/dev/block/dm-41` on `sda84`) uses hardware `dm-default-key` (`aes-xts-plain64`, `wrappedkey_v0`). `kexec_mod_arm64.ko` reads the live per-boot ephemeral HWKM wrapped key from `/proc/kexec_dm_key` into a RAM-only `tmpfs` initrd overlay (never written to disk), and `init_android.sh` recreates `dm-default-key` + `dm-linear` over pinned F2FS extents (`F2FS_IOC_SET_PIN_FILE`) natively via Qualcomm HWKM (no `qseecomd` needed).

**One-time setup (on Stock Android with `su`):**
1. Prepare `system.img` (LineageOS 20.0 `arm64_bvN` raw ext4), `userdata.img`, `metadata.img`, and `persist.img` on PC (run `bash kexec/launcher/prep_gsi_tools.sh /path/to/gsi` to generate empty ext4 `userdata`/`metadata`/`persist` images).
2. Deploy `/data/kexec/` AND push/F2FS-pin all 4 images into unencrypted `/data/kexec_gsi/` in one command (enforces ≥ 10 GiB free headroom on Stock `/data`, pins via `F2FS_IOC_SET_PIN_FILE`, and verifies zero holes/`fscrypt` extents):
   ```bash
   bash deploy.sh --gsi-dir /path/to/gsi --stage-ufs
   ```
   *(Never use `/data/local/tmp/` as final storage — it is `fscrypt`-encrypted — and never run `mke2fs` directly on a pinned F2FS file.)*
3. **Boot LineageOS 20.0 hands-free (from PC via `bash boot.sh --ufs`, or completely untethered from Termux with no PC/USB cable):**
   ```sh
   su -c '/data/kexec/boot_kexec.sh --ufs --boot'
   ```
   `boot_kexec.sh --ufs` re-verifies all 4 pinned `FIEMAP` tables before every boot, packs the ephemeral key + extents in RAM, and auto-boots straight into LineageOS 20.0 (~29 s to desktop). Pass `--hold` if you want to pause at `telnet 192.168.7.2:2323` before `switch_root`.

### Option B — PC USB-NBD Boot (Development Fallback)

1. Serve `system.img` (RO), `userdata.img`, `metadata.img`, and `persist.img` on PC via `python3 kexec/host/nbd_server.py --dir /path/to/gsi` (listens on `0.0.0.0:10809`).
2. Optional live `/dev/kmsg` capture on PC: `python3 kexec/host/kmsg_receiver.py`.
3. Boot into `initrd_android`:
   ```bash
   bash boot.sh --android
   ```
4. Connect via `telnet 192.168.7.2:2323` (or `python3 kexec/host/telnet_exec.py`) and run `touch /dev/.kexec_go`. Post-boot root shell stays on `telnet 192.168.7.2:2324`.

---

## 4. Android 13 (LineageOS 20.0) Status Checklist

Status legend: **Yes** = verified working, **No** = not working / masked in current build, **?** = not tested yet.

| Feature | Status | Notes |
| :--- | :---: | :--- |
| Display (1080×2520, 120 Hz OLED) | **Yes** | `modeId=2` (120 Hz) works and persists in `userdata.img` |
| Touchscreen (`sec_ts`) | **Yes** | Instant ~98 ms wake with `gpi.c` teardown patch |
| Wi-Fi | **Yes** | `wlan0` connects normally |
| Vibration / Haptics | **Yes** | Works |
| Notification LED | **Yes** | Works |
| USB MTP (File Transfer) & USB ADB | **Yes** | Native `ffs.mtp` + `ffs.adb` (`VID_0FCE&PID_520D`) in `--ufs` mode |
| Camera | **No** | Camera HAL & CDSP masked in current baseline |
| Modem / SIM / Cellular (4G LTE+) | **Yes** | `subsys8: modem` `ONLINE` (`lahaina.gen-3501-27`), SIM `LOADED`, 4G LTE+ CA & mobile data (`rmnet_data1`, QMI DSD enabled) |
| Audio / Sound (Speaker / Mic / 3.5 mm) | **Yes** | Q6 `apr_audio_svc` + `lahaina-mtp-snd-card` (CS35L41 + WCD938x Jack) + `audioserver` live |
| Battery Readings / Gauge | **Yes** | ADSP `pmic_glink` (`battery`/`usb`/`wireless`) up in ~0.6 s (`%`, `uV`, `temp`, status) |
| Fingerprint Scanner | **No** | Not working (depends on QSEE / TEE HAL) |
| Bluetooth | **Yes** | `STATE_ON` (`BLE_STARTED`, 13 profiles active over `/dev/ttyHS0`, 0 crashes) |
| NFC | **Yes** | `/dev/pn553` + `nfc_snxxx@1.2` live over I2C (`NCI_Version: 32`, `mState=on`) |
| GPS / GNSS | **Yes** | `android.hardware.gnss@2.1-service-qti` + `xtra-daemon` live (`MPSS.HI.4.3`, `Capabilities: 0x5f7f`) |
| Sensors (Accel / Gyro / Prox / Light) | **Yes** | SLPI (`subsys7`) + `sscrpcd sensorspd`: all 28 h/w sensors (`lsm6dso`, `ak0991x`, `stk3x3x`, `bmp390`) live |
| MicroSD Card | **?** | `mmc1` (`8804000.sdhci`) controller probes cleanly; not yet tested with a physical card |
| Hardware Keystore / Widevine DRM | **No** | QSEE masked; PureSoft KeyMint RAM patch used for OS boot |

---

## 5. Project Layout

```text
xper5/
├── root.sh                     # [1] Root Stock Android over USB ADB
├── build.sh                    # [2] Rebuild all kexec components from source
├── deploy.sh                   # [3] Deploy /data/kexec/ (+ optional --gsi-dir pinning)
├── boot.sh                     # [4] Stage or boot guest OS/kernel over USB ADB
│
├── kexec/
│   ├── mod/                    # ARM64 kexec kernel module (j4nn-kexec-mod), build.sh & load_kexec.sh
│   ├── kernel/                 # Guest 5.4 warm-kexec patch, apply_guest_config.sh & build.sh
│   ├── launcher/               # On-device boot_kexec.sh, C sources (src/), initrd sources (initrd/) & build scripts
│   └── host/                   # PC helpers: nbd_server.py, kmsg_receiver.py, telnet_exec.py, com_exec.ps1
├── root/
│   ├── exploit/                # Temporary root exploit source, static binary, deploy_sog05.sh & post_exploit.sh
│   ├── apk/                    # One-click Shizuku root APK source
│   ├── kspatch/                # On-device ELF symbol rebaser
│   └── ksu/                    # KernelSU loader (load_ksu.sh), patch_ksu.py & resolve_symbols.py
├── device/
│   └── sog05-5.4.210/          # Stock live_pdx214.dtb, kallsyms.gz, kernel_config, kheaders.tar.xz, Module.symvers
├── prebuilt/                   # [gitignored] Local build output or auto-downloaded GitHub Release assets
└── legacy/
    ├── ghostboot/              # Original GhostBoot / GhostDisplay / X11 scripts
    ├── dsu/                    # Original DSU deployer & simg2img.py
    └── kexec-v1/               # Early baseline kexec staging scripts
```

## Credits & License

- Original `xper5` project (root exploit pipeline, KernelSU-Next LKM, APK, GhostBoot/DSU scripts, and initial Xperia 5 III `kexec` port): [Afaqraza12/xper5](https://github.com/Afaqraza12/xper5)
- `kexec_mod` base: [j4nn/kexec-mod](https://github.com/j4nn/kexec-mod) & Fabian Mastenbroek ARM64 port
- License: GPL v2 (see [LICENSE](LICENSE))
