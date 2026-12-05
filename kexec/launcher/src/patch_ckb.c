/*
 * patch_ckb.c - Dynamic volatile-RAM patcher for Sony libsomc_chokoballkeymgr.so.
 *
 * Embeds the ephemeral 48-byte decrypted CKB key (fetched from Stock Android
 * into RAM-only initrd overlay) into an unused .rodata error message inside
 * a RAM copy of libsomc_chokoballkeymgr.so and redirects keymgr_createHandle()
 * to populate handle->slot1 directly without contacting TrustZone / secd@1.1.
 *
 * Usage: patch_ckb <path/to/libsomc_chokoballkeymgr.so> <path/to/ckb.bin>
 */
#include <elf.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void wr32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xff);
    p[1] = (uint8_t)((v >> 8) & 0xff);
    p[2] = (uint8_t)((v >> 16) & 0xff);
    p[3] = (uint8_t)((v >> 24) & 0xff);
}

static int vaddr_to_off(const uint8_t *buf, size_t sz, uint64_t vaddr, uint64_t *off_out) {
    const Elf64_Ehdr *eh = (const Elf64_Ehdr *)buf;
    if (eh->e_phoff + (size_t)eh->e_phnum * sizeof(Elf64_Phdr) > sz)
        return -1;
    const Elf64_Phdr *ph = (const Elf64_Phdr *)(buf + eh->e_phoff);
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type != PT_LOAD)
            continue;
        if (vaddr >= ph[i].p_vaddr && vaddr < ph[i].p_vaddr + ph[i].p_filesz) {
            *off_out = (vaddr - ph[i].p_vaddr) + ph[i].p_offset;
            return 0;
        }
    }
    return -1;
}

static int off_to_vaddr(const uint8_t *buf, size_t sz, uint64_t off, uint64_t *vaddr_out) {
    const Elf64_Ehdr *eh = (const Elf64_Ehdr *)buf;
    if (eh->e_phoff + (size_t)eh->e_phnum * sizeof(Elf64_Phdr) > sz)
        return -1;
    const Elf64_Phdr *ph = (const Elf64_Phdr *)(buf + eh->e_phoff);
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type != PT_LOAD)
            continue;
        if (off >= ph[i].p_offset && off < ph[i].p_offset + ph[i].p_filesz) {
            *vaddr_out = (off - ph[i].p_offset) + ph[i].p_vaddr;
            return 0;
        }
    }
    return -1;
}

static uint32_t encode_adrp(uint32_t rd, uint64_t pc, uint64_t target) {
    int64_t delta_pages = (int64_t)(target >> 12) - (int64_t)(pc >> 12);
    uint32_t immlo = (uint32_t)(delta_pages & 3);
    uint32_t immhi = (uint32_t)((delta_pages >> 2) & 0x7ffff);
    return 0x90000000u | (immlo << 29) | (immhi << 5) | (rd & 31u);
}

static uint32_t encode_add_imm(uint32_t rd, uint32_t rn, uint32_t imm12) {
    return 0x91000000u | ((imm12 & 0xfffu) << 10) | ((rn & 31u) << 5) | (rd & 31u);
}

static uint32_t encode_b(uint64_t pc, uint64_t target) {
    int64_t delta = ((int64_t)target - (int64_t)pc) >> 2;
    return 0x14000000u | ((uint32_t)delta & 0x03ffffffu);
}

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "Usage: %s <libsomc_chokoballkeymgr.so> <ckb_48b.bin>\n", argv[0]);
        return 1;
    }

    uint8_t key48[48];
    FILE *kf = fopen(argv[2], "rb");
    if (!kf) {
        perror("fopen key");
        return 1;
    }
    if (fread(key48, 1, 48, kf) != 48) {
        fprintf(stderr, "patch_ckb: key file must be 48 bytes\n");
        fclose(kf);
        return 1;
    }
    fclose(kf);

    FILE *f = fopen(argv[1], "r+b");
    if (!f) {
        perror("fopen so");
        return 1;
    }
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return 1; }
    long lsz = ftell(f);
    if (lsz < (long)sizeof(Elf64_Ehdr)) { fclose(f); return 1; }
    size_t sz = (size_t)lsz;
    rewind(f);

    uint8_t *buf = (uint8_t *)malloc(sz);
    if (!buf) { fclose(f); return 1; }
    if (fread(buf, 1, sz, f) != sz) { free(buf); fclose(f); return 1; }

    const Elf64_Ehdr *eh = (const Elf64_Ehdr *)buf;
    if (memcmp(eh->e_ident, ELFMAG, SELFMAG) != 0 ||
        eh->e_ident[EI_CLASS] != ELFCLASS64 ||
        eh->e_machine != EM_AARCH64) {
        fprintf(stderr, "patch_ckb: not an ELF64 AArch64 binary\n");
        free(buf); fclose(f); return 1;
    }

    uint64_t fn_vaddr = 0, fn_size = 0;
    if (eh->e_shoff && eh->e_shoff + (size_t)eh->e_shnum * sizeof(Elf64_Shdr) <= sz) {
        const Elf64_Shdr *sh = (const Elf64_Shdr *)(buf + eh->e_shoff);
        for (int i = 0; i < eh->e_shnum; i++) {
            if (sh[i].sh_type != SHT_DYNSYM && sh[i].sh_type != SHT_SYMTAB)
                continue;
            if (sh[i].sh_link >= eh->e_shnum)
                continue;
            const Elf64_Shdr *strsh = &sh[sh[i].sh_link];
            if (sh[i].sh_offset + sh[i].sh_size > sz ||
                strsh->sh_offset + strsh->sh_size > sz)
                continue;
            const Elf64_Sym *syms = (const Elf64_Sym *)(buf + sh[i].sh_offset);
            const char *strs = (const char *)(buf + strsh->sh_offset);
            size_t nsyms = sh[i].sh_size / sizeof(Elf64_Sym);
            for (size_t j = 0; j < nsyms; j++) {
                if (syms[j].st_name >= strsh->sh_size || syms[j].st_value == 0)
                    continue;
                if (strcmp(strs + syms[j].st_name, "keymgr_createHandle") == 0) {
                    fn_vaddr = syms[j].st_value;
                    fn_size = syms[j].st_size ? syms[j].st_size : 0x800;
                    break;
                }
            }
            if (fn_vaddr)
                break;
        }
    }

    uint64_t fn_off = 0;
    if (!fn_vaddr || vaddr_to_off(buf, sz, fn_vaddr, &fn_off) != 0 || fn_off + fn_size > sz) {
        fprintf(stderr, "patch_ckb: keymgr_createHandle not found\n");
        free(buf); fclose(f); return 1;
    }

    /* Locate cache check: ldrb w8, [x23, #48] (0x3940c2e8), preceded by adrp x23, ...
     * and followed by ldp q1, q0, [x23, #16] (0xad4082e1) */
    uint64_t patch_off = 0, copy_off = 0;
    for (uint64_t o = fn_off; o + 64 <= fn_off + fn_size; o += 4) {
        if (rd32(buf + o) == 0x3940c2e8u && (rd32(buf + o + 4) & 0xff00001fu) == 0x34000008u) {
            /* Walk back up to 8 instructions for adrp x23, ... */
            uint64_t adrp_off = 0;
            for (uint64_t b = 4; b <= 32 && o >= fn_off + b; b += 4) {
                if ((rd32(buf + o - b) & 0x9f00001fu) == 0x90000017u) {
                    adrp_off = o - b;
                    break;
                }
            }
            /* Walk forward up to 20 instructions for ldp q1, q0, [x23, #16] */
            uint64_t ldp_off = 0;
            for (uint64_t fwd = 8; fwd <= 80 && o + fwd + 4 <= fn_off + fn_size; fwd += 4) {
                if (rd32(buf + o + fwd) == 0xad4082e1u) {
                    ldp_off = o + fwd;
                    break;
                }
            }
            if (adrp_off && ldp_off) {
                patch_off = adrp_off;
                copy_off = ldp_off;
                break;
            }
        }
    }

    if (!patch_off || !copy_off) {
        fprintf(stderr, "patch_ckb: cache-check pattern not found in keymgr_createHandle\n");
        free(buf); fclose(f); return 1;
    }

    /* Find an unused >=64-byte error message in .rodata to hold the 48-byte key */
    const char *needle = "trustzone is not ready";
    size_t nlen = strlen(needle);
    uint64_t slot_off = 0;
    for (size_t i = 0; i + nlen < sz; i++) {
        if (memcmp(buf + i, needle, nlen) == 0) {
            size_t s = i;
            while (s > 0 && buf[s - 1] != 0)
                s--;
            size_t e = i + nlen;
            while (e < sz && buf[e] != 0)
                e++;
            size_t aligned = (s + 15u) & ~15u;
            if (aligned + 48 <= e) {
                slot_off = aligned;
                break;
            }
        }
    }

    uint64_t patch_va = 0, copy_va = 0, slot_va = 0;
    if (!slot_off ||
        off_to_vaddr(buf, sz, patch_off, &patch_va) != 0 ||
        off_to_vaddr(buf, sz, copy_off, &copy_va) != 0 ||
        off_to_vaddr(buf, sz, slot_off, &slot_va) != 0) {
        fprintf(stderr, "patch_ckb: failed to map patch/slot offsets to vaddr\n");
        free(buf); fclose(f); return 1;
    }

    /* Write 48-byte RAM key into .rodata slot and emit 3-insn redirect */
    memcpy(buf + slot_off, key48, 48);
    memset(key48, 0, sizeof(key48));

    wr32(buf + patch_off + 0, encode_adrp(23, patch_va, slot_va));
    wr32(buf + patch_off + 4, encode_add_imm(23, 23, (uint32_t)(slot_va & 0xfffu)));
    wr32(buf + patch_off + 8, encode_b(patch_va + 8, copy_va));

    rewind(f);
    if (fwrite(buf, 1, sz, f) != sz || fflush(f) != 0) {
        perror("fwrite");
        free(buf); fclose(f); return 1;
    }

    fprintf(stderr, "[+] patch_ckb: patched keymgr_createHandle @ 0x%llx -> key slot 0x%llx -> copy 0x%llx\n",
            (unsigned long long)patch_va, (unsigned long long)slot_va, (unsigned long long)copy_va);
    free(buf);
    fclose(f);
    return 0;
}
