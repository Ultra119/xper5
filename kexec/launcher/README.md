# kexec/launcher

Shared static ARM64 C helpers (`src/`), shared minimal shell initrd (`initrd/init_shell.sh`), and shared component build scripts for the Xperia 5 III `kexec` platform. Profile-specific guest kernels, launchers (`boot_kexec.sh`), and Android initrd scripts live under `kexec/profiles/los24/` (active full Custom ROM track, LineageOS 24.0 / Android 17) and `kexec/profiles/los20-gsi/` (frozen LineageOS 20.0 / Android 13 GSI baseline). End-user quick start is in the root [README.md](../../README.md).

## Layout

```text
kexec/launcher/
├── build_busybox.sh          # -> prebuilt/kexec/busybox (static ARM64 BusyBox)
├── build_dtb_patch.sh        # -> prebuilt/kexec/kexec_dtb_patch
├── build_initrd_shell.sh     # -> prebuilt/kexec/initrd_shell.img
├── src/
│   ├── kexec_dtb_patch.c     # Carves 2 MB-aligned Gunyah Stage-2 secure holes out of /memory (coalescing to <=67 banks)
│   ├── f2fs_pin_check.c      # Pins & verifies ext4/erofs images on Stock F2FS (FIEMAP) for untethered UFS boot
│   ├── dm_setup.c            # Minimal DM ioctl (v4.41.0) tool for HWKM dm-default-key + multi-partition dm-linear
│   ├── patch_km_compat.c     # Dynamic ELF64 ARM64 PureSoft KeyMint RAM patcher for libkm_compat.so (A13–A17)
│   ├── ckb_key_fetch.c       # Zero-NDK Bionic helper fetching Stock secd camera CKB key into RAM-only overlay
│   ├── patch_ckb.c           # Dynamic ELF64 ARM64 RAM patcher for Sony libsomc_chokoballkeymgr.so (Camera AI/SNPE)
│   ├── qmi_dsd_enable.c      # Static QMI DSD helper unlocking cellular data on warm-kexec Modem boot
│   └── nbd_client.c          # Minimal NBD client for PC USB-NBD (--android) dev fallback
└── initrd/
    └── init_shell.sh         # Shared guest PID 1 initramfs script for minimal USB-serial BusyBox shell
```

## Rebuilding

Prerequisites (Linux / WSL2): `gcc-aarch64-linux-gnu`, `cpio`, `gzip`, `kmod` (`depmod`), and Clang 11 (for `kexec/mod/` and profile kernels).

```bash
# Rebuild all shared tools and both profile initrds:
bash build.sh [--profile all|los24|los20-gsi] [--with-kernel]

# Or rebuild individual components:
bash kexec/launcher/build_dtb_patch.sh
bash kexec/launcher/build_initrd_shell.sh
bash kexec/profiles/los24/build_initrd_android.sh
bash kexec/profiles/los20-gsi/build_initrd_android.sh
```
