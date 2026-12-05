/*
 * ckb_key_fetch.c - Zero-NDK Bionic helper to fetch Stock Android's live
 *                   48-byte decrypted Sony camera CKB key into a RAM-only file.
 *
 * Runs strictly read-only on Stock Android right before kexec -e; the output
 * lives only inside tmpfs (/dev/.kexec_ufs_stage/etc/kexec_ufs/ckb.bin), is
 * wiped immediately after kexec -l, and is never written to persistent storage.
 *
 * Usage: LD_LIBRARY_PATH=/vendor/lib64 ckb_key_fetch <output_48b_path>
 */
#include <stdint.h>
#include <stddef.h>

extern void *dlopen(const char *filename, int flags);
extern void *dlsym(void *handle, const char *symbol);
extern int dlclose(void *handle);
extern int open(const char *pathname, int flags, unsigned int mode);
extern long write(int fd, const void *buf, size_t count);
extern int close(int fd);
extern void __libc_init(void *raw_args, void (*onexit)(void),
                        int (*slingshot)(int, char **, char **),
                        void *structors);

#define RTLD_LAZY 1
#define O_WRONLY  1
#define O_CREAT   0100
#define O_TRUNC   01000

__attribute__((visibility("hidden"), used))
int ckb_main(int argc, char **argv, char **envp) {
    (void)envp;
    if (argc != 2 || !argv[1])
        return 1;

    void *h = dlopen("/vendor/lib64/libsomc_chokoballkeymgr.so", RTLD_LAZY);
    if (!h)
        return 2;

    typedef int (*create_fn)(void **);
    typedef void (*delete_fn)(void *);
    create_fn create_handle = (create_fn)dlsym(h, "keymgr_createHandle");
    delete_fn delete_handle = (delete_fn)dlsym(h, "keymgr_deleteHandle");
    if (!create_handle) {
        dlclose(h);
        return 3;
    }

    void *kh = NULL;
    int rc = create_handle(&kh);
    if (rc != 0 || !kh) {
        dlclose(h);
        return 4;
    }

    const uint32_t *hdr = (const uint32_t *)kh;
    const uint8_t *slot1 = (const uint8_t *)kh + 56;
    int nonzero = 0;
    for (int i = 0; i < 48; i++) {
        if (slot1[i] != 0)
            nonzero++;
    }
    if (hdr[1] != 0 || nonzero == 0) {
        if (delete_handle)
            delete_handle(kh);
        dlclose(h);
        return 5;
    }

    int fd = open(argv[1], O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) {
        if (delete_handle)
            delete_handle(kh);
        dlclose(h);
        return 6;
    }

    long w = write(fd, slot1, 48);
    close(fd);
    if (delete_handle)
        delete_handle(kh);
    dlclose(h);
    return (w == 48) ? 0 : 7;
}

__attribute__((visibility("hidden"), used))
void *ckb_structors[4] = { 0, 0, 0, 0 };

__asm__(
    ".global _start\n"
    "_start:\n"
    "  mov x0, sp\n"
    "  mov x1, #0\n"
    "  adrp x2, ckb_main\n"
    "  add x2, x2, :lo12:ckb_main\n"
    "  adrp x3, ckb_structors\n"
    "  add x3, x3, :lo12:ckb_structors\n"
    "  bl __libc_init\n"
);
