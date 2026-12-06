# xper5 — Volatile Root & In-Memory `kexec` for Sony Xperia 5 III (`SOG05` / `pdx214`)

Temporary **KernelSU-Next** LKM root and an **in-memory `kexec` boot platform** (`kexec_mod` + `boot_kexec.sh`) for bootloader-locked Sony Xperia 5 III (`SM8350` / Android 13 stock kernel `5.4.210-qgki`).

Boot full multi-partition Custom ROMs (**LineageOS 24.0 / Android 17**, primary profile) or custom Linux kernels directly from RAM and isolated F2FS-pinned images on internal storage. Physical stock partitions are never modified; a normal power-menu restart or holding **Power + Vol Up** (~10 s) always returns to untouched Stock Android.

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
- **Keep >= 10 GiB free headroom** on Stock `/data` after ROM image allocation (enforced by `deploy.sh`).
- **Recovery:** Use **Power Menu -> Restart**, or hold **Power + Vol Up** (~10 s) to return to untouched Stock Android.

---

## Quick Start (4 Root Scripts)

| Script | Purpose |
| :--- | :--- |
| `bash root.sh` | Enable temporary privileged session on Stock Android over USB ADB |
| `bash deploy.sh --rom <rom.zip>` | Extract ROM `payload.bin`, deploy `/data/kexec/`, and F2FS-pin partitions into `/data/kexec_os/` |
| `bash boot.sh --rom` | Boot LineageOS 24.0 (`--stage-only` dry-run, `--hold` debug shell, `--shell` BusyBox shell) |
| `bash build.sh [--with-kernel]` | *(Optional)* Rebuild kexec LKMs, tools, initrds (and guest kernel/modules) from source |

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

## 2. Install & Boot LineageOS 24.0 (Android 17 — Primary Profile)

Prebuilt kexec binaries (`Image.rom`, `rom_modules.tar.gz`, `initrd_rom.img`, `ckb_key_fetch`, `kexec_mod*.ko`, `kexec`, `redir.so`, `kexec_dtb_patch`, `f2fs_pin_check`, `busybox`) are built automatically by GitHub Actions into [GitHub Releases (`latest`)](../../releases/latest). `deploy.sh` downloads any missing assets automatically (or unzip **`xper5-prebuilts-all-in-one.zip`** at the repo root).

With Stock Android rooted (`su` active) and a standard `pdx214` LineageOS 24.0 OTA `.zip`:

```bash
# 1. Extract payload.bin, create clean userdata/metadata/persist, deploy /data/kexec/,
#    F2FS-pin all images into unencrypted /data/kexec_os/, and dry-run verify staging:
bash deploy.sh --rom /path/to/lineage-24.0-*-pdx214-signed.zip --userdata-gb 8 --stage-rom

# 2. Boot LineageOS 24.0 hands-free over USB ADB:
bash boot.sh --rom
```

**Untethered on-device boot (no PC / no USB cable needed after initial deploy):**
```sh
su -c '/data/kexec/boot_kexec.sh --rom --boot'
```

- Auto-boots straight into LineageOS 24.0 (`5.4.302-xperia-kexec` + 100 matching `.ko` modules) with **native Android USB MTP + ADB** (`VID_0FCE&PID_520D`) and clean **Power Menu -> Restart** back to Stock Android.
- Pass `--hold` (`bash boot.sh --rom --hold`) to pause in initrd on `telnet 192.168.7.2:2323` (`touch /dev/.kexec_go` to continue; post-boot root shell stays on `192.168.7.2:2324` with live `/dev/kmsg` streaming to `python3 kexec/host/kmsg_receiver.py`).

### How Storage & Hardware Safety Works
- **Isolated HWKM Storage:** Stock `/data` (`dm-41` on `sda84`) uses hardware `dm-default-key`. `kexec_mod_arm64.ko` reads the live per-boot ephemeral wrapped key from `/proc/kexec_dm_key` into a RAM-only `tmpfs` initrd overlay (zero key bytes on disk), and `init_android.sh` recreates `dm-default-key` + `dm-linear` strictly over `FIEMAP`-verified pinned extents inside `/data/kexec_os/`.
- **Hardware RO Lock:** Every physical UFS partition other than `sda84` (`TA`, `persist`, `frp`, `fsg`, `fsc`, `modemst1`, `modemst2`, `modem`, `super`, A/B boot slots) is kernel-locked read-only (`BLKROSET=1`). Modem EFS, Sony TA (`tad` / `miscta`), and Android 17 FRP run exclusively from volatile RAM `/dev/loop2..7`.
- **Automatic Warm-Kexec Handover (`boot_kexec.sh`):** Blanks Stock display (`KEYCODE_SLEEP`) to idle SDE MDP DMA, carves live Gunyah Stage-2 holes (`/proc/kexec_secure_pages`) via `kexec_dtb_patch`, disables Gunyah WDT for stay-alive boot, fetches the ephemeral Sony camera CKB key into RAM (`ckb_key_fetch` + `patch_ckb`), patches `libkm_compat.so` in RAM for PureSoft KeyMint (`patch_km_compat`), and seeds isolated `persist.img` once strictly read-only from `/dev/sda3`.

---

## 3. Hardware Status (LineageOS 24.0 / Android 17)

Status legend: **Yes** = verified working, **No** = not working / masked in current build, **?** = not tested yet.

| Feature | Status | Notes |
| :--- | :---: | :--- |
| Display (1080×2520, 60/120 Hz HDR OLED) | **Yes** | 60/120 Hz + HDR modes (`a660_zap` GPU online) |
| Touchscreen (`sec_ts`) | **Yes** | Instant ~98 ms wake with `gpi.c` teardown patch |
| Camera / CDSP (`subsys6`) & CVP (`evass`) | **Yes** | Full Sony Camera Provider HAL (`vendor.somc.hardware.camera.provider@1.0-service`, 5 cameras, Spectra `CAMERA_ICP.elf`, Excalibur AI/SNPE on `cdsp:ONLINE:0` + `evass:ONLINE:0`) |
| Modem / SIM / Cellular (4G LTE+) | **Yes** | `subsys8: modem` `ONLINE` (`crash_count=0`), SIM `LOADED`, 4G LTE+ CA, Voice/SMS/Data |
| Wi-Fi (QCA6490 2.4 / 5 GHz) | **Yes** | `wlan:ONLINE:0`, `wlan0` scanning & connecting normally |
| Bluetooth & NFC | **Yes** | BT `STATE_ON` (real MAC); NXP NFC HAL + `sn1x0` / `/dev/pn553` |
| Audio (Speaker / Mic / 3.5 mm) | **Yes** | Q6 `apr_audio_svc` + `lahaina-mtp-snd-card` (CS35L41 + WCD938x Jack) + `audioserver` |
| Battery Gauge & Idle Power | **Yes** | ADSP `pmic_glink` telemetry; ~96.8% idle CPU with clean auto-exiting guardian |
| Sensors (Accel / Gyro / Prox / Light) | **Yes** | SLPI (`subsys7`, `ONLINE:0`): all 28 hardware sensors running |
| GPS / GNSS | **Yes** | Hardware GNSS (`MPSS.HI.4.3`, `loc_launcher`, `xtra-daemon`) online |
| Hardware Video Codec (`venus`) | **Yes** | `subsys9: venus` `ONLINE:0` |
| Vibration / Haptics (`cs40l2x`) & LED | **Yes** | Works |
| USB MTP, USB ADB & Power-Menu Reboot | **Yes** | Simultaneous `ffs.mtp` + `ffs.adb` (`VID_0FCE&PID_520D`); clean **Power Menu -> Restart** to Stock Android |
| MicroSD Card | **?** | `mmc1` (`8804000.sdhci`) controller probes cleanly; not yet tested with a physical card |
| Fingerprint Scanner | **No** | Depends on QSEE / TEE HAL (masked; feature XML masked to avoid idle CPU spin) |
| Hardware Keystore / Widevine DRM | **No** | QSEE masked; dynamic `patch_km_compat` PureSoft KeyMint RAM patch used |

---

## 4. Advanced Modes & Rebuilding from Source

### Minimal Custom Kernel + USB-Serial Shell (`--shell`)

To test your own kernel `Image` (or boot a minimal BusyBox root shell over USB Serial `COMx` / `/dev/ttyACM0`):
```bash
bash deploy.sh [--kernel /path/to/Image]   # Deploy /data/kexec/ without touching /data/kexec_os/
bash boot.sh --shell --stage-only          # Dry-run DTB carving & SEC_MD5 verification
bash boot.sh --shell                       # Stay-alive BusyBox USB-serial shell
bash boot.sh --shell --diag                # 22s auto-warm-reset boot (captures /sys/fs/pstore/console-ramoops-0)
```

### Rebuilding from Source (Optional)

Prerequisites (Linux / WSL2): `gcc-aarch64-linux-gnu`, `cpio`, `gzip`, `kmod` (`depmod`), and Android Clang 11 (for `kexec/mod/` and guest kernels).
```bash
# Rebuild kexec LKMs, tools & LOS 24.0 initrd (+ optional 5.4.302 guest kernel & modules):
bash build.sh --profile los24
bash build.sh --profile los24 --with-kernel

# Or rebuild a single component into prebuilt/kexec/:
bash kexec/mod/build.sh                                # kexec_mod_arm64.ko, kexec_mod.ko, redir.so
bash kexec/launcher/build_dtb_patch.sh                 # kexec_dtb_patch
bash kexec/launcher/build_initrd_shell.sh              # initrd_shell.img
bash kexec/profiles/los24/build_initrd_android.sh      # ckb_key_fetch, f2fs_pin_check, initrd_rom.img
bash kexec/profiles/los24/kernel/build.sh              # Image.rom + rom_modules.tar.gz (5.4.302)
```

<details>
<summary><b>Legacy Profile (LineageOS 20.0 / Android 13 GSI) &amp; PC USB-NBD Fallback</b></summary>

The frozen `kexec/profiles/los20-gsi/` profile preserves the Android 13 GSI baseline (`5.4.229-xperia-kexec`, stock `vendor_a`/`odm_a`/`oem_a` RO; camera/CDSP masked):

```bash
# Internal UFS GSI (/data/kexec_gsi/):
bash kexec/profiles/los20-gsi/prep_gsi_tools.sh /path/to/gsi
bash deploy.sh --profile los20-gsi --gsi-dir /path/to/gsi --stage-ufs
bash boot.sh --ufs                         # or on-device: su -c '/data/kexec/boot_kexec.sh --ufs --boot'

# PC USB-NBD dev fallback (serves system/userdata/metadata/persist from PC on port 10809):
python3 kexec/host/nbd_server.py --dir /path/to/gsi
bash boot.sh --android                     # then telnet 192.168.7.2:2323 -> touch /dev/.kexec_go

# Optional rebuild of frozen LOS 20 GSI profile:
bash build.sh --profile los20-gsi [--with-kernel]
```

</details>

---

## 5. Project Layout

```text
xper5/
├── root.sh                     # [1] Enable temporary privileged session on Stock Android
├── deploy.sh                   # [2] Deploy /data/kexec/ & extract/F2FS-pin ROM into /data/kexec_os/
├── boot.sh                     # [3] Stage or boot guest OS/kernel over USB ADB
├── build.sh                    # [4] Rebuild shared kexec tools, LKMs & profile kernels/initrds
│
├── kexec/
│   ├── mod/                    # Shared ARM64 kexec kernel module (j4nn-kexec-mod), build.sh & load_kexec.sh
│   ├── launcher/               # Shared static C helpers (src/), minimal shell initrd & shared build scripts
│   ├── host/                   # Shared PC helpers: extract_rom_zip.py, nbd_server.py, kmsg_receiver.py, telnet_exec.py, com_exec.ps1
│   └── profiles/
│       ├── los24/              # Primary full Custom ROM profile (LOS 24.0 / A17, 5.4.302 kernel + modules, boot_kexec.sh, initrd/)
│       └── los20-gsi/          # Legacy frozen LOS 20.0 (A13) GSI profile (5.4.229 kernel, boot_kexec.sh, initrd/)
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
