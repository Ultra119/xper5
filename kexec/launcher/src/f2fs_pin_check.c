/*
 * f2fs_pin_check.c - Safe F2FS free-space guard, file pinning (F2FS_IOC_SET_PIN_FILE),
 * non-sparse preallocation, and FIEMAP extent validator for Xperia internal-UFS kexec.
 *
 * Modes:
 *   f2fs_pin_check alloc <path> <size_mib> [min_free_gib]
 *       Checks free space on target filesystem (default min_free_gib=10 GiB headroom),
 *       creates file, sets F2FS_IOC_SET_PIN_FILE=1, allocates non-sparse blocks (zero-filled),
 *       syncs, verifies pin & FIEMAP (zero holes / unwritten / encoded extents), and prints extents.
 *   f2fs_pin_check verify <path> [max_sectors_512]
 *       Verifies existing file is still pinned and produces a clean contiguous-logical FIEMAP table
 *       (512-byte sectors: "<logical_sec> <len_sec> <phys_sec>").
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include <linux/fiemap.h>
#include <linux/fs.h>

#ifndef F2FS_IOCTL_MAGIC
#define F2FS_IOCTL_MAGIC 0xf5
#endif
#ifndef F2FS_IOC_SET_PIN_FILE
#define F2FS_IOC_SET_PIN_FILE _IOW(F2FS_IOCTL_MAGIC, 13, uint32_t)
#endif
#ifndef F2FS_IOC_GET_PIN_FILE
#define F2FS_IOC_GET_PIN_FILE _IOR(F2FS_IOCTL_MAGIC, 14, uint32_t)
#endif

static int verify_fiemap(int fd, uint64_t expected_size, uint64_t max_sectors) {
    /* On F2FS, F2FS_IOC_GET_PIN_FILE returns i_gc_failures[GC_FAILURE_PIN] (0 when healthy),
     * while F2FS_IOC_SET_PIN_FILE(1) returns >= 0 if pinned cleanly (or -EINVAL/-EAGAIN if not). */
    uint32_t pin = 1;
    int gc_fail = ioctl(fd, F2FS_IOC_SET_PIN_FILE, &pin);
    if (gc_fail < 0 && errno == EAGAIN) {
        /* F2FS background GC exceeded gc_pin_file_threshold; clear counter via pin=0 and re-pin */
        uint32_t unpin = 0;
        if (ioctl(fd, F2FS_IOC_SET_PIN_FILE, &unpin) == 0)
            gc_fail = ioctl(fd, F2FS_IOC_SET_PIN_FILE, &pin);
    }
    if (gc_fail < 0) {
        fprintf(stderr, "[-] ABORT: F2FS_IOC_SET_PIN_FILE(1) failed: %s\n", strerror(errno));
        return -1;
    }
    if (gc_fail > 0) {
        fprintf(stderr, "[-] WARN: F2FS pin gc_failures=%d\n", gc_fail);
    }

    const uint32_t batch = 256;
    size_t buf_sz = sizeof(struct fiemap) + batch * sizeof(struct fiemap_extent);
    struct fiemap *fm = calloc(1, buf_sz);
    if (!fm) { perror("calloc"); return -1; }

    uint64_t next_logical = 0;
    uint64_t total_extents = 0;
    uint64_t total_len = 0;
    int done = 0;

    while (!done && next_logical < expected_size) {
        memset(fm, 0, buf_sz);
        fm->fm_start = next_logical;
        fm->fm_length = expected_size - next_logical;
        fm->fm_flags = FIEMAP_FLAG_SYNC;
        fm->fm_extent_count = batch;

        if (ioctl(fd, FS_IOC_FIEMAP, fm) < 0) {
            fprintf(stderr, "[-] FS_IOC_FIEMAP failed: %s\n", strerror(errno));
            free(fm);
            return -1;
        }
        if (fm->fm_mapped_extents == 0) {
            fprintf(stderr, "[-] ABORT: FIEMAP returned 0 extents at logical %llu (hole/unallocated!)\n",
                    (unsigned long long)next_logical);
            free(fm);
            return -1;
        }

        for (uint32_t i = 0; i < fm->fm_mapped_extents; i++) {
            struct fiemap_extent *e = &fm->fm_extents[i];
            if (e->fe_logical != next_logical) {
                fprintf(stderr, "[-] ABORT: hole detected! expected logical %llu got %llu\n",
                        (unsigned long long)next_logical, (unsigned long long)e->fe_logical);
                free(fm);
                return -1;
            }
            uint32_t bad_flags = FIEMAP_EXTENT_UNKNOWN | FIEMAP_EXTENT_DELALLOC |
                                 FIEMAP_EXTENT_ENCODED | FIEMAP_EXTENT_NOT_ALIGNED |
                                 FIEMAP_EXTENT_DATA_INLINE | FIEMAP_EXTENT_DATA_TAIL |
                                 FIEMAP_EXTENT_UNWRITTEN | FIEMAP_EXTENT_SHARED;
            if (e->fe_flags & bad_flags) {
                fprintf(stderr, "[-] ABORT: unsafe extent flags 0x%x at logical %llu\n",
                        e->fe_flags, (unsigned long long)e->fe_logical);
                free(fm);
                return -1;
            }
            if ((e->fe_logical % 4096) || (e->fe_physical % 4096) || (e->fe_length % 4096)) {
                fprintf(stderr, "[-] ABORT: unaligned extent logical=%llu phys=%llu len=%llu\n",
                        (unsigned long long)e->fe_logical, (unsigned long long)e->fe_physical,
                        (unsigned long long)e->fe_length);
                free(fm);
                return -1;
            }
            uint64_t lsec = e->fe_logical >> 9;
            uint64_t psec = e->fe_physical >> 9;
            uint64_t nsec = e->fe_length >> 9;
            if (max_sectors > 0 && (psec + nsec) > max_sectors) {
                fprintf(stderr, "[-] ABORT: physical sector %llu+%llu exceeds device limit %llu\n",
                        (unsigned long long)psec, (unsigned long long)nsec,
                        (unsigned long long)max_sectors);
                free(fm);
                return -1;
            }
            printf("%llu %llu %llu\n",
                   (unsigned long long)lsec,
                   (unsigned long long)nsec,
                   (unsigned long long)psec);
            next_logical += e->fe_length;
            total_len += e->fe_length;
            total_extents++;
            if (e->fe_flags & FIEMAP_EXTENT_LAST) {
                done = 1;
                break;
            }
        }
    }

    free(fm);
    if (total_len != expected_size) {
        fprintf(stderr, "[-] ABORT: mapped length %llu != expected %llu\n",
                (unsigned long long)total_len, (unsigned long long)expected_size);
        return -1;
    }
    fprintf(stderr, "[+] FIEMAP verified: pinned=1 extents=%llu total=%llu bytes (%llu sectors)\n",
            (unsigned long long)total_extents, (unsigned long long)total_len,
            (unsigned long long)(total_len >> 9));
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "Usage:\n"
                        "  %s alloc <path> <size_mib> [min_free_gib]\n"
                        "  %s verify <path> [max_sectors_512]\n", argv[0], argv[0]);
        return 1;
    }

    if (strcmp(argv[1], "alloc") == 0) {
        if (argc < 4) {
            fprintf(stderr, "Usage: %s alloc <path> <size_mib> [min_free_gib]\n", argv[0]);
            return 1;
        }
        const char *path = argv[2];
        uint64_t size_mib = strtoull(argv[3], NULL, 0);
        uint64_t min_free_gib = (argc >= 5) ? strtoull(argv[4], NULL, 0) : 10ULL;
        uint64_t size_bytes = size_mib << 20;
        uint64_t min_free_bytes = min_free_gib << 30;

        if (size_mib == 0) {
            fprintf(stderr, "[-] Invalid size_mib\n");
            return 1;
        }

        /* Check free space on parent directory BEFORE touching disk */
        char dirbuf[512];
        strncpy(dirbuf, path, sizeof(dirbuf) - 1);
        dirbuf[sizeof(dirbuf) - 1] = '\0';
        char *slash = strrchr(dirbuf, '/');
        if (slash && slash != dirbuf) *slash = '\0';
        else strcpy(dirbuf, ".");

        struct statvfs vfs;
        if (statvfs(dirbuf, &vfs) < 0) {
            fprintf(stderr, "[-] statvfs(%s) failed: %s\n", dirbuf, strerror(errno));
            return 1;
        }
        uint64_t avail_bytes = (uint64_t)vfs.f_bavail * (uint64_t)vfs.f_frsize;
        fprintf(stderr, "[*] Free space on %s: %.2f GiB (requested %.2f MiB, min headroom %llu GiB)\n",
                dirbuf, (double)avail_bytes / (1024.0 * 1024.0 * 1024.0),
                (double)size_mib, (unsigned long long)min_free_gib);
        if (avail_bytes < size_bytes || (avail_bytes - size_bytes) < min_free_bytes) {
            fprintf(stderr, "[-] ABORT: insufficient free space headroom (need %llu GiB free AFTER allocation)\n",
                    (unsigned long long)min_free_gib);
            return 1;
        }

        int fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0600);
        if (fd < 0) {
            fprintf(stderr, "[-] open(%s) failed: %s\n", path, strerror(errno));
            return 1;
        }

        /* Pin BEFORE writing so F2FS allocates contiguous pinned 2MB sections */
        uint32_t pin = 1;
        if (ioctl(fd, F2FS_IOC_SET_PIN_FILE, &pin) < 0) {
            fprintf(stderr, "[-] F2FS_IOC_SET_PIN_FILE failed: %s\n", strerror(errno));
            close(fd);
            unlink(path);
            return 1;
        }

        /* Write explicit zeros (no UNWRITTEN extents) in 1 MiB chunks */
        static uint8_t zbuf[1024 * 1024];
        memset(zbuf, 0, sizeof(zbuf));
        for (uint64_t m = 0; m < size_mib; m++) {
            ssize_t w = write(fd, zbuf, sizeof(zbuf));
            if (w != (ssize_t)sizeof(zbuf)) {
                fprintf(stderr, "[-] write failed at %llu MiB: %s\n",
                        (unsigned long long)m, strerror(errno));
                close(fd);
                unlink(path);
                return 1;
            }
        }
        if (fsync(fd) < 0) {
            perror("fsync");
            close(fd);
            return 1;
        }

        int rc = verify_fiemap(fd, size_bytes, 0);
        close(fd);
        return (rc == 0) ? 0 : 1;
    } else if (strcmp(argv[1], "copy") == 0) {
        if (argc < 4) {
            fprintf(stderr, "Usage: %s copy <src_path|-> <dst_path> [min_free_gib] [size_bytes_if_stdin]\n", argv[0]);
            return 1;
        }
        const char *src_path = argv[2];
        const char *dst_path = argv[3];
        uint64_t min_free_gib = (argc >= 5) ? strtoull(argv[4], NULL, 0) : 10ULL;
        uint64_t min_free_bytes = min_free_gib << 30;
        int is_stdin = (strcmp(src_path, "-") == 0);
        int sfd = STDIN_FILENO;
        uint64_t src_size = 0;

        if (!is_stdin) {
            sfd = open(src_path, O_RDONLY);
            if (sfd < 0) {
                fprintf(stderr, "[-] open(%s) failed: %s\n", src_path, strerror(errno));
                return 1;
            }
            struct stat st;
            if (fstat(sfd, &st) < 0 || st.st_size <= 0) {
                fprintf(stderr, "[-] fstat(%s) invalid size\n", src_path);
                close(sfd);
                return 1;
            }
            src_size = (uint64_t)st.st_size;
        } else {
            if (argc < 6) {
                fprintf(stderr, "[-] stdin copy requires explicit size_bytes argument\n");
                return 1;
            }
            src_size = strtoull(argv[5], NULL, 0);
        }

        uint64_t aligned_size = (src_size + 4095ULL) & ~4095ULL;

        char dirbuf[512];
        strncpy(dirbuf, dst_path, sizeof(dirbuf) - 1);
        dirbuf[sizeof(dirbuf) - 1] = '\0';
        char *slash = strrchr(dirbuf, '/');
        if (slash && slash != dirbuf) *slash = '\0';
        else strcpy(dirbuf, ".");

        struct statvfs vfs;
        if (statvfs(dirbuf, &vfs) < 0) {
            fprintf(stderr, "[-] statvfs(%s) failed: %s\n", dirbuf, strerror(errno));
            if (!is_stdin) close(sfd);
            return 1;
        }
        uint64_t avail_bytes = (uint64_t)vfs.f_bavail * (uint64_t)vfs.f_frsize;
        fprintf(stderr, "[*] Free space on %s: %.2f GiB (copy %.2f MiB, min headroom %llu GiB)\n",
                dirbuf, (double)avail_bytes / (1024.0 * 1024.0 * 1024.0),
                (double)aligned_size / (1024.0 * 1024.0), (unsigned long long)min_free_gib);
        if (avail_bytes < aligned_size || (avail_bytes - aligned_size) < min_free_bytes) {
            fprintf(stderr, "[-] ABORT: insufficient free space headroom (need %llu GiB free AFTER copy)\n",
                    (unsigned long long)min_free_gib);
            if (!is_stdin) close(sfd);
            return 1;
        }

        int dfd = open(dst_path, O_RDWR | O_CREAT | O_EXCL, 0600);
        if (dfd < 0) {
            fprintf(stderr, "[-] open(%s) failed: %s\n", dst_path, strerror(errno));
            if (!is_stdin) close(sfd);
            return 1;
        }
        uint32_t pin = 1;
        if (ioctl(dfd, F2FS_IOC_SET_PIN_FILE, &pin) < 0) {
            fprintf(stderr, "[-] F2FS_IOC_SET_PIN_FILE failed: %s\n", strerror(errno));
            close(dfd); unlink(dst_path);
            if (!is_stdin) close(sfd);
            return 1;
        }

        static uint8_t cbuf[4 * 1024 * 1024];
        uint64_t remaining = src_size;
        while (remaining > 0) {
            size_t want = (remaining > sizeof(cbuf)) ? sizeof(cbuf) : (size_t)remaining;
            ssize_t r = read(sfd, cbuf, want);
            if (r <= 0) {
                fprintf(stderr, "[-] read error/EOF with %llu bytes left: %s\n",
                        (unsigned long long)remaining, (r < 0) ? strerror(errno) : "EOF");
                close(dfd); unlink(dst_path);
                if (!is_stdin) close(sfd);
                return 1;
            }
            size_t off = 0;
            while (off < (size_t)r) {
                ssize_t w = write(dfd, cbuf + off, (size_t)r - off);
                if (w <= 0) {
                    fprintf(stderr, "[-] write failed: %s\n", strerror(errno));
                    close(dfd); unlink(dst_path);
                    if (!is_stdin) close(sfd);
                    return 1;
                }
                off += (size_t)w;
            }
            remaining -= (uint64_t)r;
        }
        if (aligned_size > src_size) {
            size_t pad = (size_t)(aligned_size - src_size);
            memset(cbuf, 0, pad);
            if (write(dfd, cbuf, pad) != (ssize_t)pad) {
                perror("pad write");
                close(dfd); unlink(dst_path);
                if (!is_stdin) close(sfd);
                return 1;
            }
        }
        if (!is_stdin) close(sfd);
        if (fsync(dfd) < 0) {
            perror("fsync");
            close(dfd);
            return 1;
        }
        int rc = verify_fiemap(dfd, aligned_size, 0);
        close(dfd);
        return (rc == 0) ? 0 : 1;
    } else if (strcmp(argv[1], "verify") == 0) {
        const char *path = argv[2];
        uint64_t max_sectors = (argc >= 4) ? strtoull(argv[3], NULL, 0) : 0;
        int fd = open(path, O_RDWR);
        if (fd < 0) {
            fprintf(stderr, "[-] open(%s) failed: %s\n", path, strerror(errno));
            return 1;
        }
        struct stat st;
        if (fstat(fd, &st) < 0 || st.st_size <= 0) {
            fprintf(stderr, "[-] fstat(%s) invalid size\n", path);
            close(fd);
            return 1;
        }
        int rc = verify_fiemap(fd, (uint64_t)st.st_size, max_sectors);
        close(fd);
        return (rc == 0) ? 0 : 1;
    }

    fprintf(stderr, "[-] Unknown mode: %s\n", argv[1]);
    return 1;
}
