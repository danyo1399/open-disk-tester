#if defined(__linux__)
#define _GNU_SOURCE 1
#endif

#include "CDriveKit.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <sys/disk.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/ucred.h>
#elif defined(__linux__)
#include <linux/fs.h>
#include <mntent.h>
#include <stdio.h>
#include <sys/statvfs.h>
#endif

int dt_set_nocache(int fd, int enabled) {
#if defined(__APPLE__)
    return fcntl(fd, F_NOCACHE, enabled ? 1 : 0) == -1 ? -1 : 0;
#elif defined(__linux__)
    int flags = fcntl(fd, F_GETFL);
    if (flags == -1) return -1;
    flags = enabled ? (flags | O_DIRECT) : (flags & ~O_DIRECT);
    return fcntl(fd, F_SETFL, flags) == -1 ? -1 : 0;
#else
    (void)fd; (void)enabled;
    errno = ENOTSUP;
    return -1;
#endif
}

int dt_open(const char *path, int flags, int mode, int *uncached) {
    if (uncached) *uncached = 0;
#if defined(__linux__)
    // O_DIRECT is refused by some file systems (tmpfs, some FUSE mounts):
    // fall back to buffered I/O and report it.
    int fd = open(path, flags | O_DIRECT, mode);
    if (fd >= 0) {
        if (uncached) *uncached = 1;
        return fd;
    }
    if (errno != EINVAL && errno != EOPNOTSUPP) return -1;
    return open(path, flags, mode);
#else
    int fd = open(path, flags, mode);
    if (fd < 0) return -1;
    if (dt_set_nocache(fd, 1) == 0 && uncached) *uncached = 1;
    return fd;
#endif
}

int dt_full_sync(int fd) {
#if defined(__APPLE__)
    if (fcntl(fd, F_FULLFSYNC) == 0) return 0;
    // F_FULLFSYNC is not supported by every file system (SMB, NFS, some FUSE).
    if (errno == ENOTSUP || errno == ENOTTY || errno == EINVAL || errno == EOPNOTSUPP)
        return fsync(fd);
    return -1;
#else
    return fsync(fd);
#endif
}

int dt_device_geometry(int fd, uint64_t *block_count, uint32_t *block_size) {
    struct stat st;
    if (fstat(fd, &st) != 0) return -1;
    if (S_ISREG(st.st_mode)) {
        *block_size = 512;
        *block_count = (uint64_t)st.st_size / 512;
        return 0;
    }
#if defined(__APPLE__)
    uint32_t bs = 0;
    uint64_t bc = 0;
    if (ioctl(fd, DKIOCGETBLOCKSIZE, &bs) != 0) return -1;
    if (ioctl(fd, DKIOCGETBLOCKCOUNT, &bc) != 0) return -1;
    *block_size = bs;
    *block_count = bc;
    return 0;
#elif defined(__linux__)
    uint64_t bytes = 0;
    int ssz = 0;
    if (ioctl(fd, BLKGETSIZE64, &bytes) != 0) return -1;
    if (ioctl(fd, BLKSSZGET, &ssz) != 0 || ssz <= 0) ssz = 512;
    *block_size = (uint32_t)ssz;
    *block_count = bytes / (uint64_t)ssz;
    return 0;
#else
    errno = ENOTSUP;
    return -1;
#endif
}

void *dt_aligned_alloc(size_t alignment, size_t size) {
    void *p = NULL;
    if (alignment < sizeof(void *)) alignment = sizeof(void *);
    if (posix_memalign(&p, alignment, size == 0 ? alignment : size) != 0) return NULL;
    memset(p, 0, size);
    return p;
}

void dt_aligned_free(void *ptr) { free(ptr); }

int dt_fs_space(const char *path, uint64_t *total_bytes, uint64_t *free_bytes, uint64_t *avail_bytes, uint32_t *fs_block_size) {
#if defined(__APPLE__)
    struct statfs s;
    if (statfs(path, &s) != 0) return -1;
    *total_bytes = (uint64_t)s.f_blocks * (uint64_t)s.f_bsize;
    *free_bytes = (uint64_t)s.f_bfree * (uint64_t)s.f_bsize;
    *avail_bytes = (uint64_t)s.f_bavail * (uint64_t)s.f_bsize;
    *fs_block_size = (uint32_t)s.f_bsize;
    return 0;
#else
    struct statvfs s;
    if (statvfs(path, &s) != 0) return -1;
    *total_bytes = (uint64_t)s.f_blocks * (uint64_t)s.f_frsize;
    *free_bytes = (uint64_t)s.f_bfree * (uint64_t)s.f_frsize;
    *avail_bytes = (uint64_t)s.f_bavail * (uint64_t)s.f_frsize;
    *fs_block_size = (uint32_t)s.f_frsize;
    return 0;
#endif
}

static void copy_str(char *dst, size_t cap, const char *src) {
    if (!src) { dst[0] = 0; return; }
    strncpy(dst, src, cap - 1);
    dst[cap - 1] = 0;
}

int dt_list_mounts(dt_mount_info *out, int max) {
#if defined(__APPLE__)
    // MNT_NOWAIT: never block on an unresponsive network server.
    int n = getfsstat(NULL, 0, MNT_NOWAIT);
    if (n <= 0) return n;
    struct statfs *buf = calloc((size_t)n, sizeof(struct statfs));
    if (!buf) return -1;
    n = getfsstat(buf, (int)((size_t)n * sizeof(struct statfs)), MNT_NOWAIT);
    int count = 0;
    for (int i = 0; i < n && count < max; i++) {
        dt_mount_info *m = &out[count++];
        memset(m, 0, sizeof(*m));
        copy_str(m->mount_point, sizeof(m->mount_point), buf[i].f_mntonname);
        copy_str(m->mount_from, sizeof(m->mount_from), buf[i].f_mntfromname);
        copy_str(m->fs_type, sizeof(m->fs_type), buf[i].f_fstypename);
        m->block_size = (uint32_t)buf[i].f_bsize;
        m->total_bytes = (uint64_t)buf[i].f_blocks * buf[i].f_bsize;
        m->free_bytes = (uint64_t)buf[i].f_bfree * buf[i].f_bsize;
        m->avail_bytes = (uint64_t)buf[i].f_bavail * buf[i].f_bsize;
        m->is_local = (buf[i].f_flags & MNT_LOCAL) ? 1 : 0;
        m->is_read_only = (buf[i].f_flags & MNT_RDONLY) ? 1 : 0;
        m->is_root = (buf[i].f_flags & MNT_ROOTFS) ? 1 : 0;
    }
    free(buf);
    return count;
#elif defined(__linux__)
    FILE *f = setmntent("/proc/mounts", "r");
    if (!f) return -1;
    struct mntent *e;
    int count = 0;
    while ((e = getmntent(f)) != NULL && count < max) {
        dt_mount_info *m = &out[count++];
        memset(m, 0, sizeof(*m));
        copy_str(m->mount_point, sizeof(m->mount_point), e->mnt_dir);
        copy_str(m->mount_from, sizeof(m->mount_from), e->mnt_fsname);
        copy_str(m->fs_type, sizeof(m->fs_type), e->mnt_type);
        const char *t = e->mnt_type;
        int remote = strncmp(t, "nfs", 3) == 0 || strcmp(t, "cifs") == 0 || strcmp(t, "smb3") == 0 ||
                     strcmp(t, "smbfs") == 0 || strcmp(t, "fuse.sshfs") == 0 || strcmp(t, "davfs") == 0 ||
                     strcmp(t, "afs") == 0 || strcmp(t, "9p") == 0 || strcmp(t, "ceph") == 0 ||
                     strcmp(t, "glusterfs") == 0;
        m->is_local = remote ? 0 : 1;
        m->is_read_only = hasmntopt(e, "ro") != NULL;
        m->is_root = strcmp(e->mnt_dir, "/") == 0;
        struct statvfs s;
        if (statvfs(e->mnt_dir, &s) == 0) {
            m->block_size = (uint32_t)s.f_frsize;
            m->total_bytes = (uint64_t)s.f_blocks * s.f_frsize;
            m->free_bytes = (uint64_t)s.f_bfree * s.f_frsize;
            m->avail_bytes = (uint64_t)s.f_bavail * s.f_frsize;
        }
    }
    endmntent(f);
    return count;
#else
    (void)out; (void)max;
    return 0;
#endif
}
