# xper5 — Volatile Root & In-Memory `kexec` for Sony Xperia 5 III (`SOG05` / `pdx214`)

Temporary **KernelSU-Next** LKM root and a general-purpose **in-memory `kexec` boot platform** (`kexec_mod` + `boot_kexec.sh`) for bootloader-locked Sony Xperia 5 III (`SM8350` / Android 13 stock kernel `5.4.210-qgki`).

The goal is to make it possible to boot **different kernels and operating systems** (custom or mainline Linux kernels, minimal BusyBox shells, Linux distros, Android GSIs, or full multi-partition Custom ROMs such as **LineageOS 24.0 / Android 17** and **LineageOS 20.0 / Android 13**) directly from RAM or isolated pinned images on internal storage. Stock partitions are never modified; holding **Power + Vol Up** (~10 s) always cold-reboots back to Stock Android.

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
| `bash root.sh` | Enable temporary privileged session on Stock Android over USB ADB |
| `bash build.sh [--profile all\|los24\|los20-gsi] [--with-kernel]` | *(Optional)* Rebuild kexec LKMs, tools, initrds (and 5.4 guest kernels/modules) from source |
| `bash deploy.sh --rom <rom.zip>` | Extract ROM `payload.bin`, deploy `/data/kexec/`, and F2FS-pin partitions into `/data/kexec_os/` |
| `bash boot.sh --rom \| --ufs \| --shell \| --android` | Dry-run stage (`--stage-only`) or boot a guest OS/kernel via `kexec -e` |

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

Compiled binaries (`Image.rom`, `rom_modules.tar.gz`, `initrd_rom.img`, `ckb_key_fetch`, `Image.xperia`, `initrd_android.img`, `initrd_shell.img`, `kexec_mod*.ko`, `kexec`, `redir.so`, `kexec_dtb_patch`, `f2fs_pin_check`, `busybox`) are built automatically by GitHub Actions into [GitHub Releases (`latest`)](../../releases/latest) — either let `bash deploy.sh` download them automatically, or grab the single **`xper5-prebuilts-all-in-one.zip`** and unzip it at the repo root.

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
# Rebuild everything (both profiles):
bash build.sh                                   # LKMs, tools & all initrds (los24, los20-gsi, shell)
bash build.sh --profile los24 --with-kernel       # + 5.4.302 Custom ROM kernel Image.rom & rom_modules.tar.gz
bash build.sh --profile los20-gsi --with-kernel # + 5.4.229 LOS 20 GSI kernel Image.xperia

# Or rebuild a single component:
bash kexec/mod/build.sh                         # kexec_mod_arm64.ko, kexec_mod.ko, redir.so
bash kexec/launcher/build_dtb_patch.sh          # kexec_dtb_patch
bash kexec/launcher/build_initrd_shell.sh       # initrd_shell.img
bash kexec/profiles/los24/build_initrd_android.sh       # f2fs_pin_check, initrd_rom.img
bash kexec/profiles/los24/kernel/build.sh               # Image.rom + rom_modules.tar.gz (5.4.302)
bash kexec/profiles/los20-gsi/build_initrd_android.sh # f2fs_pin_check, initrd_android.img
bash kexec/profiles/los20-gsi/kernel/build.sh         # Image.xperia (5.4.229)
```

### What `boot_kexec.sh` Handles Automatically
- Blanks Stock Android display (`KEYCODE_SLEEP`) so active SDE MDP DMA does not fault the guest SMMU.
- Reads `/proc/kexec_secure_pages` (exposed by `kexec_mod_arm64.ko`) and runs `kexec_dtb_patch` to carve 2 MB-aligned holes around Gunyah Stage-2-locked pages (`SECURE_PAGE_MAGIC`) out of `/memory` and disable `qcom,ion-heap@14`.
- Disables Gunyah virtual watchdog (`wdt_diag_secs=0`) for stay-alive boots, or arms a 22 s auto-warm-reset (`--diag`) that preserves `/sys/fs/pstore/console-ramoops-0` on reboot.
- Strips `ramoops.*` from `/proc/cmdline` to avoid double-init crashes and appends `console=pstore-1 panic=0 nokaslr`.

---

## 3. Booting Full Custom ROMs (LineageOS 24.0 / Android 17 — Active Profile)

The active `kexec/profiles/los24/` profile boots full multi-partition `pdx214` Custom ROMs directly from a standard OTA `.zip` (tested on **LineageOS 24.0, Android 17 / SDK 37**, `5.4.302-xperia-kexec` with 100 matching `.ko` modules). All ROM partitions (`system`, `system_ext`, `product`, `vendor`, `odm`, `vendor_dlkm`) and isolated RW images (`userdata`, `metadata`, `persist`) are stored as F2FS-pinned files in unencrypted `/data/kexec_os/` driven by `/data/kexec_os/os.conf`.

Stock `/data` (`dm-41` on `sda84`) uses hardware `dm-default-key` (`aes-xts-plain64`, `wrappedkey_v0`). `kexec_mod_arm64.ko` reads the live per-boot ephemeral HWKM wrapped key from `/proc/kexec_dm_key` into a RAM-only `tmpfs` initrd overlay (never written to disk), and `init_android.sh` recreates `dm-default-key` + `dm-linear` over verified pinned extents natively via Qualcomm HWKM. Every physical UFS partition except `sda84` (accessed strictly within pinned extents) remains kernel-locked `BLKROSET=1`; Modem EFS, Sony TA, and Android 17 FRP run exclusively from volatile RAM `/dev/loop2..7`.

**One-command setup & boot (on Stock Android with privileged shell active):**
```bash
# 1. Extract payload.bin from a pdx214 ROM .zip, create userdata/metadata/persist, deploy /data/kexec/, and F2FS-pin -> /data/kexec_os/:
bash deploy.sh --rom /path/to/lineage-24.0-*-pdx214-signed.zip --userdata-gb 8 --stage-rom

# 2. Boot LineageOS 24.0 from PC (or directly on-device via `su -c '/data/kexec/boot_kexec.sh --rom --boot'`):
bash boot.sh --rom
```
*(Enforces >= 10 GiB free headroom on Stock `/data`, dynamically patches `libkm_compat.so` in RAM for PureSoft KeyMint via `patch_km_compat`, seeds isolated `persist.img` once strictly read-only from `/dev/sda3`, and verifies live `FIEMAP` tables before every boot. Pass `--hold` to pause at `telnet 192.168.7.2:2323` before `switch_root`.)*

---

## 4. Booting Android 13 GSI (LineageOS 20.0 — Frozen Profile)

The frozen `kexec/profiles/los20-gsi/` profile preserves the verified **LineageOS 20.0 (`arm64_bvN`, Android 13)** GSI setup (`5.4.229-xperia-kexec`), mounting Stock `vendor_a` / `odm_a` / `oem_a` strictly read-only while supporting standalone internal-UFS (`/data/kexec_gsi/`) and PC USB-NBD (`--android`) modes.

### Option A — Untethered Internal UFS Boot (`/data/kexec_gsi/`)

1. Prepare `system.img` (LineageOS 20.0 `arm64_bvN` raw ext4), `userdata.img`, `metadata.img`, and `persist.img` on PC (`bash kexec/profiles/los20-gsi/prep_gsi_tools.sh /path/to/gsi`).
2. Deploy `/data/kexec/` with `--profile los20-gsi` AND push/F2FS-pin all 4 images into unencrypted `/data/kexec_gsi/`:
   ```bash
   bash deploy.sh --profile los20-gsi --gsi-dir /path/to/gsi --stage-ufs
   ```
   *(Never use `/data/local/tmp/` as final storage — it is `fscrypt`-encrypted — and never run `mke2fs` directly on a pinned F2FS file.)*
3. **Boot LineageOS 20.0 hands-free (from PC via `bash boot.sh --ufs`, or completely untethered from Termux with no PC/USB cable):**
   ```sh
   su -c '/data/kexec/boot_kexec.sh --ufs --boot'
   ```
   Auto-boots straight into LineageOS 20.0 (~29 s to desktop) with native Android USB MTP + ADB (`VID_0FCE&PID_520D`). Pass `--hold` to pause at `telnet 192.168.7.2:2323` before `switch_root`.

### Option B — PC USB-NBD Boot (Development Fallback)

1. Serve `system.img` (RO), `userdata.img`, `metadata.img`, and `persist.img` on PC via `python3 kexec/host/nbd_server.py --dir /path/to/gsi` (listens on `0.0.0.0:10809`).
2. Optional live `/dev/kmsg` capture on PC: `python3 kexec/host/kmsg_receiver.py`.
3. Boot into `initrd_android`:
   ```bash
   bash boot.sh --android
   ```
4. Connect via `telnet 192.168.7.2:2323` (or `python3 kexec/host/telnet_exec.py`) and run `touch /dev/.kexec_go`. Post-boot shell stays on `telnet 192.168.7.2:2324`.

---

## 5. Hardware Status Checklist (LOS 24.0 / Android 17 & LOS 20.0 / Android 13)

Status legend: **Yes** = verified working, **No** = not working / masked in current build, **?** = not tested yet.

| Feature | LOS 24.0 (A17) | LOS 20.0 (A13) | Notes |
| :--- | :---: | :---: | :--- |
| Display (1080×2520, 60/120 Hz HDR OLED) | **Yes** | **Yes** | 60/120 Hz + HDR modes (`a660_zap` GPU online) |
| Touchscreen (`sec_ts`) | **Yes** | **Yes** | Instant ~98 ms wake with `gpi.c` teardown patch |
| Wi-Fi (QCA6490 2.4 / 5 GHz) | **Yes** | **Yes** | `wlan:ONLINE:0`, `wlan0` scanning & connecting normally |
| Vibration / Haptics (`cs40l2x`) | **Yes** | **Yes** | Works |
| Notification LED | **Yes** | **Yes** | Works |
| USB MTP & USB ADB | **Yes** | **Yes** | Native `ffs.mtp` + `ffs.adb` (`VID_0FCE`); `adbd` running |
| Camera / CDSP (`subsys6`) & CVP (`evass`) | **Yes** | **No** | Full Sony Camera Provider HAL (`vendor.somc.hardware.camera.provider@1.0-service`, 5 cameras, Spectra `CAMERA_ICP.elf`, Excalibur AI/SNPE on `cdsp:ONLINE:0` + `evass:ONLINE:0`, RAM-only CKB key & RAM TA `miscta`, 0 crashes) on LOS 24.0; masked on frozen LOS 20.0 GSI |
| Modem / SIM / Cellular (4G LTE+) | **Yes** | **Yes** | `subsys8: modem` `ONLINE` (`crash_count=0`), SIM `LOADED`, 4G LTE+ CA (`lifecell`), Voice/SMS/Data |
| Audio / Sound (Speaker / Mic / 3.5 mm) | **Yes** | **Yes** | Q6 `apr_audio_svc` + `lahaina-mtp-snd-card` (CS35L41 + WCD938x Jack) + `audioserver` live |
| Battery Readings / Gauge | **Yes** | **Yes** | ADSP `pmic_glink` (`%`, `uV`, `temp`, status) |
| Fingerprint Scanner | **No** | **No** | Not working (depends on QSEE / TEE HAL) |
| Bluetooth | **Yes** | **Yes** | `STATE_ON`, real BT MAC, profiles active |
| NFC | **Yes** | **Yes** | NXP NFC HAL + `sn1x0` / `/dev/pn553` running |
| GPS / GNSS | **Yes** | **Yes** | Hardware GNSS (`MPSS.HI.4.3`, `loc_launcher`, `xtra-daemon`) online |
| Sensors (Accel / Gyro / Prox / Light) | **Yes** | **Yes** | SLPI (`subsys7`, `ONLINE:0`): all 28 h/w sensors running |
| Hardware Video Codec (`venus`) | **Yes** | **Yes** | `subsys9: venus` `ONLINE:0` |
| MicroSD Card | **?** | **?** | `mmc1` (`8804000.sdhci`) controller probes cleanly; not yet tested with a physical card |
| Hardware Keystore / Widevine DRM | **No** | **No** | QSEE masked; dynamic `patch_km_compat` PureSoft KeyMint RAM patch used |

---

## 6. Project Layout

```text
xper5/
├── root.sh                     # [1] Enable temporary privileged session on Stock Android
├── build.sh                    # [2] Rebuild shared kexec tools, LKMs & profile kernels/initrds
├── deploy.sh                   # [3] Deploy /data/kexec/ (+ --rom <rom.zip> or --gsi-dir pinning)
├── boot.sh                     # [4] Stage or boot guest OS/kernel over USB ADB
│
├── kexec/
│   ├── mod/                    # Shared ARM64 kexec kernel module (j4nn-kexec-mod), build.sh & load_kexec.sh
│   ├── launcher/               # Shared static C helpers (src/), minimal shell initrd & shared build scripts
│   ├── host/                   # Shared PC helpers: extract_rom_zip.py, nbd_server.py, kmsg_receiver.py, telnet_exec.py, com_exec.ps1
│   └── profiles/
│       ├── los24/              # Active full Custom ROM profile (LOS 24.0 / A17, 5.4.302 kernel + modules, boot_kexec.sh, initrd/)
│       └── los20-gsi/          # Frozen LOS 20.0 (A13) GSI profile (5.4.229 kernel, boot_kexec.sh, initrd/, prep_gsi_tools.sh)
├── root/
│   ├── exploit/                # Stock privilege helper source & scripts
│   ├── apk/                    # One-click Shizuku companion APK source
│   ├── kspatch/                # On-device ELF symbol rebaser
│   └── ksu/                    # KernelSU loader (load_ksu.sh), patch_ksu.py & resolve_symbols.py
├── device/
│   └── sog05-5.4.210/          # Stock live_pdx214.dtb, kallsyms.gz, kernel_config, kheaders.tar.xz, Module.symvers
├── prebuilt/                   # [gitignored] Local build output, ROM staging, or auto-downloaded GitHub Release assets
└── legacy/
    ├── ghostboot/              # Original GhostBoot / GhostDisplay / X11 scripts
    ├── dsu/                    # Original DSU deployer & simg2img.py
    └── kexec-v1/               # Early baseline kexec staging scripts
```

## Credits & License

- Original `xper5` project (root exploit pipeline, KernelSU-Next LKM, APK, GhostBoot/DSU scripts, and initial Xperia 5 III `kexec` port): [Afaqraza12/xper5](https://github.com/Afaqraza12/xper5)
- `kexec_mod` base: [j4nn/kexec-mod](https://github.com/j4nn/kexec-mod) & Fabian Mastenbroek ARM64 port
- License: GPL v2 (see [LICENSE](LICENSE))
