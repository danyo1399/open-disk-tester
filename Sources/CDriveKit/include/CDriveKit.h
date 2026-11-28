#ifndef CDRIVEKIT_H
#define CDRIVEKIT_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---------------------------------------------------------------------------
// Uncached I/O helpers
// ---------------------------------------------------------------------------

/// Opens `path` with the given open(2) flags and tries to disable the OS page
/// cache for the descriptor (F_NOCACHE on Darwin, O_DIRECT on Linux).
/// On return `*uncached` is 1 when caching was successfully disabled.
/// Returns the file descriptor, or -1 with errno set.
int dt_open(const char *path, int flags, int mode, int *uncached);

/// Disables the page cache on an already open descriptor. Returns 0 on success.
int dt_set_nocache(int fd, int enabled);

/// Flushes file data all the way to stable storage (F_FULLFSYNC on Darwin,
/// falling back to fsync when unsupported, e.g. on some network file systems).
/// Returns 0 on success, -1 with errno set.
int dt_full_sync(int fd);

/// Queries the size of a block device (or a regular file).
/// Returns 0 on success, -1 with errno set.
int dt_device_geometry(int fd, uint64_t *block_count, uint32_t *block_size);

/// Allocates zero-filled memory aligned to `alignment` bytes.
void *dt_aligned_alloc(size_t alignment, size_t size);
void dt_aligned_free(void *ptr);

/// Free space and capacity of the file system containing `path`.
int dt_fs_space(const char *path, uint64_t *total_bytes, uint64_t *free_bytes, uint64_t *avail_bytes, uint32_t *fs_block_size);

/// Number of mounted file systems (Darwin getfsstat / Linux /proc/mounts).
/// Fills up to `max` entries. Returns the number filled, or -1.
typedef struct dt_mount_info {
    char mount_point[1024];
    char mount_from[1024];
    char fs_type[32];
    uint64_t total_bytes;
    uint64_t free_bytes;
    uint64_t avail_bytes;
    uint32_t block_size;
    int is_local;
    int is_read_only;
    int is_root;
} dt_mount_info;

int dt_list_mounts(dt_mount_info *out, int max);

// ---------------------------------------------------------------------------
// SMART access via IOKit user-client plug-ins (macOS only; stubs elsewhere)
// ---------------------------------------------------------------------------

/// Reads the 512-byte NVMe SMART / Health Information log page (log id 0x02)
/// for the whole-disk BSD name (e.g. "disk0") using Apple's NVMe SMART
/// user client. Returns 0 on success, otherwise a negative value and an error
/// message in `err`.
int dt_nvme_smart_read(const char *bsd_name, uint8_t out_log[512], char *err, size_t err_len);

/// Reads the NVMe Identify Controller data structure (4096 bytes).
int dt_nvme_identify(const char *bsd_name, uint8_t out_identify[4096], char *err, size_t err_len);

/// Reads ATA SMART data (512 bytes) and thresholds (512 bytes) using Apple's
/// ATA SMART user client. `*threshold_exceeded` is set from SMART RETURN STATUS.
int dt_ata_smart_read(const char *bsd_name, uint8_t out_data[512], uint8_t out_thresholds[512],
                      int *threshold_exceeded, char *err, size_t err_len);

/// Returns 1 if the IOKit service tree for this disk advertises SMART
/// capability; `*kind` = 1 for ATA, 2 for NVMe.
int dt_smart_capability(const char *bsd_name, int *kind);

#ifdef __cplusplus
}
#endif

#endif /* CDRIVEKIT_H */
