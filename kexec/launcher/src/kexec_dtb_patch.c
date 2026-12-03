/*
 * kexec_dtb_patch.c - Standalone on-device FDT patcher for Sony Xperia 5 III (pdx214) kexec.
 *
 * Reads stock live_pdx214.dtb + /proc/kexec_secure_pages and writes a Gunyah Stage-2-safe DTB:
 *   1. Coalesces & 2MB-aligns all SECURE_PAGE_MAGIC (0xEEEEEEEE) runs and carves them out
 *      of /memory reg so guest memblock/buddy never touches non-HLOS Stage-2 pages.
 *   2. Sets status = "disabled" on /soc/qcom,ion/qcom,ion-heap@14 (cdsp_secure_heap@80c00000).
 *   3. Optional --disable-qmp: sets status = "disabled" on /soc/qcom,qmp-aop@c300000.
 *   4. Optional --diag-wdt: renames compatible "qcom,hh-watchdog" -> "qcom,hh-watchdoX".
 */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include "libfdt.h"

#define ALIGN_2M      0x200000ULL
#define MAX_RANGES    2048
#define DTB_EXTRA_PAD (128 * 1024)

struct range {
    uint64_t start;
    uint64_t end;
};

static int cmp_range(const void *a, const void *b) {
    const struct range *ra = (const struct range *)a;
    const struct range *rb = (const struct range *)b;
    if (ra->start < rb->start) return -1;
    if (ra->start > rb->start) return 1;
    return 0;
}

static uint64_t be64_to_cpu_u64(const uint8_t *p) {
    return ((uint64_t)p[0] << 56) | ((uint64_t)p[1] << 48) |
           ((uint64_t)p[2] << 40) | ((uint64_t)p[3] << 32) |
           ((uint64_t)p[4] << 24) | ((uint64_t)p[5] << 16) |
           ((uint64_t)p[6] << 8)  | ((uint64_t)p[7]);
}

static void cpu_u64_to_be64(uint64_t v, uint8_t *p) {
    p[0] = (v >> 56) & 0xff; p[1] = (v >> 48) & 0xff;
    p[2] = (v >> 40) & 0xff; p[3] = (v >> 32) & 0xff;
    p[4] = (v >> 24) & 0xff; p[5] = (v >> 16) & 0xff;
    p[6] = (v >> 8)  & 0xff; p[7] = v & 0xff;
}

static int parse_secure_holes(const char *path, struct range *holes, int max_holes) {
    FILE *f = fopen(path, "r");
    if (!f) {
        fprintf(stderr, "[-] Cannot open %s: %s\n", path, strerror(errno));
        return -1;
    }
    struct range raw[MAX_RANGES];
    int nraw = 0;
    char line[256];
    while (fgets(line, sizeof(line), f)) {
        if (line[0] == '#' || line[0] == '\n' || line[0] == '\0')
            continue;
        unsigned long long s = 0, sz = 0;
        if (sscanf(line, "%llx %llx", &s, &sz) == 2 && sz > 0) {
            if (nraw >= MAX_RANGES) {
                fprintf(stderr, "[-] Too many secure page runs (>%d)\n", MAX_RANGES);
                fclose(f);
                return -1;
            }
            raw[nraw].start = (uint64_t)s & ~(ALIGN_2M - 1ULL);
            raw[nraw].end   = ((uint64_t)(s + sz) + ALIGN_2M - 1ULL) & ~(ALIGN_2M - 1ULL);
            nraw++;
        }
    }
    fclose(f);

    if (nraw == 0) return 0;
    qsort(raw, (size_t)nraw, sizeof(struct range), cmp_range);

    int nh = 0;
    for (int i = 0; i < nraw; i++) {
        if (nh == 0 || raw[i].start > holes[nh - 1].end + ALIGN_2M) {
            if (nh >= max_holes) return -1;
            holes[nh++] = raw[i];
        } else if (raw[i].end > holes[nh - 1].end) {
            holes[nh - 1].end = raw[i].end;
        }
    }
    /* Greedily merge smallest-gap holes so carved /memory banks stay <= 67 (<< Linux INIT_MEMBLOCK_REGIONS=128) */
    while (nh > 64) {
        int best = 0;
        uint64_t best_gap = holes[1].start - holes[0].end;
        for (int i = 1; i + 1 < nh; i++) {
            uint64_t gap = holes[i + 1].start - holes[i].end;
            if (gap < best_gap) {
                best_gap = gap;
                best = i;
            }
        }
        holes[best].end = holes[best + 1].end;
        memmove(&holes[best + 1], &holes[best + 2], (size_t)(nh - best - 2) * sizeof(struct range));
        nh--;
    }
    return nh;
}

static int subtract_holes(const struct range *in_banks, int nbanks,
                          const struct range *holes, int nholes,
                          struct range *out_banks, int max_out) {
    struct range cur[MAX_RANGES], nxt[MAX_RANGES];
    int ncur = nbanks;
    if (nbanks > MAX_RANGES) return -1;
    memcpy(cur, in_banks, (size_t)nbanks * sizeof(struct range));

    for (int h = 0; h < nholes; h++) {
        int nnxt = 0;
        uint64_t hs = holes[h].start, he = holes[h].end;
        for (int b = 0; b < ncur; b++) {
            uint64_t bs = cur[b].start, be = cur[b].end;
            if (he <= bs || hs >= be) {
                if (nnxt >= MAX_RANGES) return -1;
                nxt[nnxt++] = cur[b];
            } else {
                if (hs > bs) {
                    if (nnxt >= MAX_RANGES) return -1;
                    nxt[nnxt++] = (struct range){ bs, hs };
                }
                if (he < be) {
                    if (nnxt >= MAX_RANGES) return -1;
                    nxt[nnxt++] = (struct range){ he, be };
                }
            }
        }
        memcpy(cur, nxt, (size_t)nnxt * sizeof(struct range));
        ncur = nnxt;
    }
    if (ncur > max_out) return -1;
    memcpy(out_banks, cur, (size_t)ncur * sizeof(struct range));
    return ncur;
}

static void usage(const char *prog) {
    fprintf(stderr,
        "Usage: %s <in.dtb> <secure_pages_file> <out.dtb> [--disable-qmp] [--diag-wdt]\n",
        prog);
}

int main(int argc, char **argv) {
    if (argc < 4) {
        usage(argv[0]);
        return 1;
    }
    const char *in_dtb = argv[1];
    const char *sec_file = argv[2];
    const char *out_dtb = argv[3];
    int disable_qmp = 0;
    int diag_wdt = 0;

    for (int i = 4; i < argc; i++) {
        if (strcmp(argv[i], "--disable-qmp") == 0) disable_qmp = 1;
        else if (strcmp(argv[i], "--diag-wdt") == 0) diag_wdt = 1;
        else {
            fprintf(stderr, "[-] Unknown option: %s\n", argv[i]);
            usage(argv[0]);
            return 1;
        }
    }

    /* 1. Read input DTB */
    FILE *fi = fopen(in_dtb, "rb");
    if (!fi) {
        fprintf(stderr, "[-] Cannot open %s: %s\n", in_dtb, strerror(errno));
        return 1;
    }
    fseek(fi, 0, SEEK_END);
    long in_sz = ftell(fi);
    fseek(fi, 0, SEEK_SET);
    if (in_sz <= 0) {
        fprintf(stderr, "[-] Invalid DTB size: %ld\n", in_sz);
        fclose(fi);
        return 1;
    }
    void *raw_dtb = malloc((size_t)in_sz);
    if (!raw_dtb || fread(raw_dtb, 1, (size_t)in_sz, fi) != (size_t)in_sz) {
        fprintf(stderr, "[-] Failed reading %s\n", in_dtb);
        fclose(fi);
        return 1;
    }
    fclose(fi);

    if (fdt_check_header(raw_dtb) != 0) {
        fprintf(stderr, "[-] Invalid FDT header in %s\n", in_dtb);
        return 1;
    }

    int buf_sz = (int)in_sz + DTB_EXTRA_PAD;
    void *fdt = malloc((size_t)buf_sz);
    if (!fdt || fdt_open_into(raw_dtb, fdt, buf_sz) != 0) {
        fprintf(stderr, "[-] fdt_open_into failed\n");
        return 1;
    }
    free(raw_dtb);

    /* 2. Parse secure page holes and carve /memory reg */
    struct range holes[MAX_RANGES];
    int nholes = parse_secure_holes(sec_file, holes, MAX_RANGES);
    if (nholes < 0) return 1;

    uint64_t total_hole_bytes = 0;
    for (int i = 0; i < nholes; i++) total_hole_bytes += (holes[i].end - holes[i].start);
    printf("[+] Loaded %d 2MB-aligned Stage-2 secure holes (%.2f MB)\n",
           nholes, (double)total_hole_bytes / (1024.0 * 1024.0));

    int mem_off = fdt_node_offset_by_prop_value(fdt, -1, "device_type", "memory", 7);
    if (mem_off < 0) {
        fprintf(stderr, "[-] Could not find /memory node: %s\n", fdt_strerror(mem_off));
        return 1;
    }
    int reg_len = 0;
    const uint8_t *reg_prop = fdt_getprop(fdt, mem_off, "reg", &reg_len);
    if (!reg_prop || reg_len <= 0 || (reg_len % 16) != 0) {
        fprintf(stderr, "[-] Unexpected /memory reg length: %d\n", reg_len);
        return 1;
    }
    int nbanks = reg_len / 16;
    struct range orig_banks[MAX_RANGES], carved_banks[MAX_RANGES];
    for (int i = 0; i < nbanks; i++) {
        uint64_t base = be64_to_cpu_u64(reg_prop + i * 16);
        uint64_t size = be64_to_cpu_u64(reg_prop + i * 16 + 8);
        orig_banks[i].start = base;
        orig_banks[i].end   = base + size;
    }

    int ncarved = subtract_holes(orig_banks, nbanks, holes, nholes, carved_banks, MAX_RANGES);
    if (ncarved <= 0) {
        fprintf(stderr, "[-] Failed carving /memory banks\n");
        return 1;
    }
    uint8_t *new_reg = malloc((size_t)ncarved * 16);
    for (int i = 0; i < ncarved; i++) {
        cpu_u64_to_be64(carved_banks[i].start, new_reg + i * 16);
        cpu_u64_to_be64(carved_banks[i].end - carved_banks[i].start, new_reg + i * 16 + 8);
    }
    int rc = fdt_setprop(fdt, mem_off, "reg", new_reg, ncarved * 16);
    free(new_reg);
    if (rc != 0) {
        fprintf(stderr, "[-] fdt_setprop(/memory/reg) failed: %s\n", fdt_strerror(rc));
        return 1;
    }
    printf("[+] Carved /memory reg: %d banks -> %d clean banks\n", nbanks, ncarved);

    /* 3. Disable /soc/qcom,ion/qcom,ion-heap@14 (cdsp_secure_heap) */
    int ion14 = fdt_path_offset(fdt, "/soc/qcom,ion/qcom,ion-heap@14");
    if (ion14 >= 0) {
        rc = fdt_setprop_string(fdt, ion14, "status", "disabled");
        if (rc != 0) {
            fprintf(stderr, "[-] Failed disabling ion-heap@14: %s\n", fdt_strerror(rc));
            return 1;
        }
        printf("[+] Disabled /soc/qcom,ion/qcom,ion-heap@14\n");
    } else {
        fprintf(stderr, "[!] Warning: /soc/qcom,ion/qcom,ion-heap@14 not found\n");
    }

    /* 4. Optional: disable /soc/qcom,qmp-aop@c300000 */
    if (disable_qmp) {
        int qmp = fdt_path_offset(fdt, "/soc/qcom,qmp-aop@c300000");
        if (qmp >= 0) {
            rc = fdt_setprop_string(fdt, qmp, "status", "disabled");
            if (rc != 0) {
                fprintf(stderr, "[-] Failed disabling qcom,qmp-aop: %s\n", fdt_strerror(rc));
                return 1;
            }
            printf("[+] Disabled /soc/qcom,qmp-aop@c300000\n");
        }
    }

    /* 5. Optional: rename qcom,hh-watchdog -> qcom,hh-watchdoX */
    if (diag_wdt) {
        int wdt = fdt_node_offset_by_compatible(fdt, -1, "qcom,hh-watchdog");
        if (wdt >= 0) {
            rc = fdt_setprop_string(fdt, wdt, "compatible", "qcom,hh-watchdoX");
            if (rc != 0) {
                fprintf(stderr, "[-] Failed patching hh-watchdog: %s\n", fdt_strerror(rc));
                return 1;
            }
            printf("[+] Patched qcom,hh-watchdog -> qcom,hh-watchdoX (diagnostic WDT)\n");
        }
    }

    rc = fdt_pack(fdt);
    if (rc != 0) {
        fprintf(stderr, "[-] fdt_pack failed: %s\n", fdt_strerror(rc));
        return 1;
    }

    /* Pad totalsize to 8-byte boundary for strict ARM64 FDT alignment */
    uint32_t packed_sz = fdt_totalsize(fdt);
    uint32_t out_sz = (packed_sz + 7U) & ~7U;
    if (out_sz > packed_sz) {
        memset((uint8_t *)fdt + packed_sz, 0, out_sz - packed_sz);
        fdt_set_totalsize(fdt, out_sz);
    }
    FILE *fo = fopen(out_dtb, "wb");
    if (!fo || fwrite(fdt, 1, out_sz, fo) != out_sz) {
        fprintf(stderr, "[-] Failed writing %s: %s\n", out_dtb, strerror(errno));
        if (fo) fclose(fo);
        return 1;
    }
    fclose(fo);
    free(fdt);
    printf("[+] Wrote %u bytes to %s\n", out_sz, out_dtb);
    return 0;
}
