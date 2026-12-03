#!/usr/bin/env python3
"""
extract_rom_zip.py - Zero-dependency Android A/B OTA payload.bin extractor for xper5.

Extracts selected (or default ROM) partitions from an Android OTA .zip (CrAU v2)
using only Python 3 standard library (REPLACE / REPLACE_BZ / REPLACE_XZ / ZERO /
DISCARD, plus optional zstandard for ZSTD).
"""
import argparse
import bz2
import lzma
import os
import struct
import sys
import zipfile

OP_REPLACE = 0
OP_REPLACE_BZ = 1
OP_ZERO = 6
OP_DISCARD = 7
OP_REPLACE_XZ = 8
OP_ZSTD = 14

DEFAULT_ROM_PARTS = [
    "system",
    "system_ext",
    "product",
    "vendor",
    "odm",
    "vendor_dlkm",
]


def _read_varint(buf: bytes, i: int):
    v = 0
    s = 0
    while True:
        b = buf[i]
        i += 1
        v |= (b & 0x7F) << s
        if not (b & 0x80):
            return v, i
        s += 7


def _parse_msg(buf: bytes):
    i = 0
    n = len(buf)
    out = []
    while i < n:
        tag, i = _read_varint(buf, i)
        fn, wt = tag >> 3, tag & 7
        if wt == 0:
            val, i = _read_varint(buf, i)
        elif wt == 2:
            l, i = _read_varint(buf, i)
            val = buf[i : i + l]
            i += l
        elif wt == 1:
            val = buf[i : i + 8]
            i += 8
        elif wt == 5:
            val = buf[i : i + 4]
            i += 4
        else:
            raise ValueError(f"Unsupported protobuf wire type {wt}")
        out.append((fn, wt, val))
    return out


def parse_manifest(manifest: bytes):
    block_size = 4096
    partitions = {}
    for fn, wt, val in _parse_msg(manifest):
        if fn == 3 and wt == 0:
            block_size = val
        elif fn == 13 and wt == 2:
            name = ""
            size = 0
            ops = []
            for pfn, pwt, pval in _parse_msg(val):
                if pfn == 1 and pwt == 2:
                    name = pval.decode("utf-8")
                elif pfn == 7 and pwt == 2:
                    for ifn, iwt, ival in _parse_msg(pval):
                        if ifn == 1 and iwt == 0:
                            size = ival
                elif pfn == 8 and pwt == 2:
                    op_type = 0
                    data_off = 0
                    data_len = 0
                    dst_extents = []
                    for ofn, owt, oval in _parse_msg(pval):
                        if ofn == 1 and owt == 0:
                            op_type = oval
                        elif ofn == 2 and owt == 0:
                            data_off = oval
                        elif ofn == 3 and owt == 0:
                            data_len = oval
                        elif ofn == 6 and owt == 2:
                            start_blk = 0
                            num_blks = 0
                            for efn, ewt, eval_ in _parse_msg(oval):
                                if efn == 1 and ewt == 0:
                                    start_blk = eval_
                                elif efn == 2 and ewt == 0:
                                    num_blks = eval_
                            dst_extents.append((start_blk, num_blks))
                    ops.append((op_type, data_off, data_len, dst_extents))
            partitions[name] = (size, ops)
    return block_size, partitions


def _decompress(op_type: int, raw: bytes) -> bytes:
    if op_type == OP_REPLACE:
        return raw
    if op_type == OP_REPLACE_BZ:
        return bz2.decompress(raw)
    if op_type == OP_REPLACE_XZ:
        return lzma.decompress(raw)
    if op_type == OP_ZSTD:
        try:
            import zstandard
        except ImportError as exc:
            raise RuntimeError("ZSTD payload operation requires 'zstandard' package") from exc
        return zstandard.ZstdDecompressor().decompress(raw)
    raise RuntimeError(f"Unsupported InstallOperation type: {op_type}")


def extract_zip(zip_path: str, out_dir: str, want_parts, list_only: bool = False):
    os.makedirs(out_dir, exist_ok=True)
    with zipfile.ZipFile(zip_path, "r") as zf:
        if "META-INF/com/android/metadata" in zf.namelist():
            meta = zf.read("META-INF/com/android/metadata").decode("utf-8", errors="replace")
            if list_only:
                print("=== OTA metadata ===")
                print(meta.strip())

        payload_info = zf.getinfo("payload.bin")
        # For stored (uncompressed) payload.bin we can seek directly inside the .zip!
        if payload_info.compress_type != zipfile.ZIP_STORED:
            raise RuntimeError("Compressed payload.bin inside zip is not supported for direct seek")

        # Locate exact file offset of payload.bin data inside zip
        with open(zip_path, "rb") as raw_f:
            raw_f.seek(payload_info.header_offset)
            lhdr = raw_f.read(30)
            sig, _, _, _, _, _, _, _, _, fname_len, extra_len = struct.unpack("<IHHHHHIIIHH", lhdr)
            if sig != 0x04034B50:
                raise RuntimeError("Invalid ZIP local file header")
            payload_base = payload_info.header_offset + 30 + fname_len + extra_len

            raw_f.seek(payload_base)
            if raw_f.read(4) != b"CrAU":
                raise RuntimeError("Invalid payload.bin magic (expected CrAU)")
            version, manifest_len, sig_len = struct.unpack(">QQI", raw_f.read(20))
            if version != 2:
                raise RuntimeError(f"Unsupported CrAU version {version}")
            manifest = raw_f.read(manifest_len)
            data_base = payload_base + 24 + manifest_len + sig_len

            block_size, partitions = parse_manifest(manifest)

            if list_only:
                print(f"\n=== payload.bin (block_size={block_size}) ===")
                for pname, (psize, pops) in sorted(partitions.items()):
                    print(f"  {pname:<16} {psize / 1048576:>8.2f} MiB  ({len(pops)} ops)")
                return

            if want_parts == ["all"]:
                selected = sorted(partitions.keys())
            else:
                selected = [p for p in want_parts if p in partitions]
                missing = [p for p in want_parts if p not in partitions]
                if missing:
                    print(f"[!] Note: skipped absent partitions: {', '.join(missing)}")

            for pname in selected:
                psize, ops = partitions[pname]
                out_path = os.path.join(out_dir, f"{pname}.img")
                print(f"[*] Extracting {pname}.img ({psize / 1048576:.2f} MiB, {len(ops)} ops)...", flush=True)
                with open(out_path, "wb") as out_f:
                    out_f.truncate(psize)
                    for op_type, data_off, data_len, dst_extents in ops:
                        if op_type in (OP_ZERO, OP_DISCARD):
                            continue
                        raw_f.seek(data_base + data_off)
                        chunk = _decompress(op_type, raw_f.read(data_len))
                        pos = 0
                        for start_blk, num_blks in dst_extents:
                            need = num_blks * block_size
                            out_f.seek(start_blk * block_size)
                            out_f.write(chunk[pos : pos + need])
                            pos += need
                print(f"[+] Wrote {out_path}", flush=True)


def main():
    ap = argparse.ArgumentParser(description="Extract Android A/B OTA payload.bin from ROM .zip")
    ap.add_argument("rom_zip", help="Path to Android OTA .zip containing payload.bin")
    ap.add_argument("-o", "--out", default=".", help="Output directory for extracted .img files")
    ap.add_argument(
        "-p",
        "--partitions",
        default=",".join(DEFAULT_ROM_PARTS),
        help="Comma-separated partition names, or 'all' (default: ROM RO partitions)",
    )
    ap.add_argument("--list", action="store_true", help="List partitions and metadata without extracting")
    args = ap.parse_args()

    want = [p.strip() for p in args.partitions.split(",") if p.strip()]
    extract_zip(args.rom_zip, args.out, want, list_only=args.list)


if __name__ == "__main__":
    main()
