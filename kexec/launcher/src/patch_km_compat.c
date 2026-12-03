/*
 * patch_km_compat.c - Dynamically patch KeyMintDevice::createKeyMintDevice() in
 * Android 13-17 libkm_compat.so (volatile RAM copy) so SecurityLevel::TRUSTED_ENVIRONMENT (1)
 * falls back to built-in BoringSSL PureSoft KeyMint (getSoftwareKeymintDevice) without QSEE/TZ,
 * while leaving SecurityLevel::STRONGBOX (2) returning nullptr.
 *
 * Usage: patch_km_compat <path-to-rw-copy-of-libkm_compat.so>
 * Changes `cbz w0, <target>` (0x34000000) -> `tbz w0, #1, <target>` (0x36080000).
 */
#include <elf.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int vaddr_to_off(const uint8_t *buf, size_t sz, uint64_t vaddr, size_t *out_off)
{
    const Elf64_Ehdr *eh = (const Elf64_Ehdr *)buf;
    if (eh->e_phoff + (size_t)eh->e_phnum * eh->e_phentsize > sz)
        return -1;
    for (uint16_t i = 0; i < eh->e_phnum; i++) {
        const Elf64_Phdr *ph = (const Elf64_Phdr *)(buf + eh->e_phoff + i * eh->e_phentsize);
        if (ph->p_type == PT_LOAD && vaddr >= ph->p_vaddr && vaddr < ph->p_vaddr + ph->p_filesz) {
            *out_off = (size_t)(ph->p_offset + (vaddr - ph->p_vaddr));
            return 0;
        }
    }
    return -1;
}

static uint32_t rd32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void wr32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v & 0xff);
    p[1] = (uint8_t)((v >> 8) & 0xff);
    p[2] = (uint8_t)((v >> 16) & 0xff);
    p[3] = (uint8_t)((v >> 24) & 0xff);
}

int main(int argc, char **argv)
{
    if (argc != 2)
        return 2;

    FILE *f = fopen(argv[1], "r+b");
    if (!f)
        return 1;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return 1; }
    long fsz = ftell(f);
    if (fsz < (long)sizeof(Elf64_Ehdr)) { fclose(f); return 1; }
    rewind(f);

    size_t sz = (size_t)fsz;
    uint8_t *buf = (uint8_t *)malloc(sz);
    if (!buf) { fclose(f); return 1; }
    if (fread(buf, 1, sz, f) != sz) { free(buf); fclose(f); return 1; }

    const Elf64_Ehdr *eh = (const Elf64_Ehdr *)buf;
    if (memcmp(eh->e_ident, ELFMAG, SELFMAG) != 0 || eh->e_ident[EI_CLASS] != ELFCLASS64) {
        free(buf); fclose(f); return 1;
    }

    uint64_t sym_vaddr = 0;
    if (eh->e_shoff && eh->e_shoff + (size_t)eh->e_shnum * eh->e_shentsize <= sz) {
        for (uint16_t i = 0; i < eh->e_shnum; i++) {
            const Elf64_Shdr *sh = (const Elf64_Shdr *)(buf + eh->e_shoff + i * eh->e_shentsize);
            if (sh->sh_type != SHT_DYNSYM || sh->sh_link >= eh->e_shnum)
                continue;
            const Elf64_Shdr *strsh = (const Elf64_Shdr *)(buf + eh->e_shoff + sh->sh_link * eh->e_shentsize);
            if (sh->sh_offset + sh->sh_size > sz || strsh->sh_offset + strsh->sh_size > sz)
                continue;
            const char *strs = (const char *)(buf + strsh->sh_offset);
            size_t nsyms = sh->sh_size / sizeof(Elf64_Sym);
            const Elf64_Sym *syms = (const Elf64_Sym *)(buf + sh->sh_offset);
            for (size_t j = 0; j < nsyms; j++) {
                if (syms[j].st_name < strsh->sh_size &&
                    strstr(strs + syms[j].st_name, "createKeyMintDevice") != NULL &&
                    syms[j].st_value != 0) {
                    sym_vaddr = syms[j].st_value;
                    break;
                }
            }
            if (sym_vaddr)
                break;
        }
    }

    if (!sym_vaddr) {
        fprintf(stderr, "patch_km_compat: createKeyMintDevice symbol not found\n");
        free(buf); fclose(f); return 1;
    }

    size_t off = 0;
    if (vaddr_to_off(buf, sz, sym_vaddr, &off) != 0 || off + 4 > sz) {
        free(buf); fclose(f); return 1;
    }

    /* Follow unconditional ARM64 `b <rel26>` thunk if present (Android 15-17) */
    uint32_t first = rd32(buf + off);
    if ((first & 0xfc000000U) == 0x14000000U) {
        int32_t imm26 = (int32_t)(first & 0x03ffffffU);
        if (imm26 & 0x02000000)
            imm26 |= (int32_t)0xfc000000U;
        uint64_t target_va = (uint64_t)((int64_t)sym_vaddr + (int64_t)imm26 * 4);
        if (vaddr_to_off(buf, sz, target_va, &off) != 0) {
            free(buf); fclose(f); return 1;
        }
    }

    /* Scan first 24 instructions for `cbz w0, <imm19>` (0x34......, Rt=0) */
    size_t patch_off = 0;
    uint32_t new_insn = 0;
    for (size_t k = 0; k < 24 && off + k * 4 + 4 <= sz; k++) {
        uint32_t insn = rd32(buf + off + k * 4);
        if ((insn & 0xff00001fU) == 0x34000000U) {
            int32_t imm19 = (int32_t)((insn >> 5) & 0x7ffffU);
            if (imm19 & 0x40000)
                imm19 |= (int32_t)0xfff80000U;
            if (imm19 < -8192 || imm19 > 8191)
                continue;
            /* tbz w0, #1, <imm14>: sf=0(31), op=0110110(30..24), b40=00001(23..19), imm14(18..5), Rt=0 */
            new_insn = 0x36080000U | (((uint32_t)imm19 & 0x3fffU) << 5);
            patch_off = off + k * 4;
            break;
        }
    }

    if (!patch_off) {
        fprintf(stderr, "patch_km_compat: cbz w0 not found near 0x%zx\n", off);
        free(buf); fclose(f); return 1;
    }

    wr32(buf + patch_off, new_insn);
    if (fseek(f, (long)patch_off, SEEK_SET) != 0 || fwrite(buf + patch_off, 1, 4, f) != 4) {
        free(buf); fclose(f); return 1;
    }
    fprintf(stderr, "patch_km_compat: patched 0x%zx -> 0x%08x\n", patch_off, new_insn);
    free(buf);
    fclose(f);
    return 0;
}
