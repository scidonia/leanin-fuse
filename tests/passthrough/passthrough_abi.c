/*
 * Independent header-derived fixture for the passthrough behavior contract.
 *
 * Compiled against the active <linux/fuse.h> when the contract check runs. It prints the
 * passthrough constants, the backing-open/close ioctl request numbers, the
 * `struct fuse_backing_map` size, and the struct's field offsets as `key=value` lines; the Lean
 * check compares each numeric value with the shim and wire values compiled from the same header.
 */

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <linux/fuse.h>

int main(void) {
    printf("fuse_init_ext=%u\n", (unsigned)FUSE_INIT_EXT);
    printf("fopen_passthrough=%u\n", (unsigned)FOPEN_PASSTHROUGH);
    printf("fuse_passthrough_flags2=%u\n", (unsigned)(FUSE_PASSTHROUGH >> 32));
    printf("fuse_writeback_cache=%u\n", (unsigned)FUSE_WRITEBACK_CACHE);
    printf("ioc_backing_open=%llu\n", (unsigned long long)FUSE_DEV_IOC_BACKING_OPEN);
    printf("ioc_backing_close=%llu\n", (unsigned long long)FUSE_DEV_IOC_BACKING_CLOSE);
    printf("fuse_backing_map_size=%zu\n", sizeof(struct fuse_backing_map));
    printf("fuse_backing_map_fd_offset=%zu\n", offsetof(struct fuse_backing_map, fd));
    printf("fuse_backing_map_flags_offset=%zu\n", offsetof(struct fuse_backing_map, flags));
    printf("fuse_backing_map_padding_offset=%zu\n", offsetof(struct fuse_backing_map, padding));
    return 0;
}
