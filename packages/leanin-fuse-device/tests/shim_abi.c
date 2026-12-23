/*
 * Header-derived fixture for the leanin-fuse-device shim checks.
 *
 * Compiled against the active <linux/fuse.h> in the dev shell. It prints the kernel protocol
 * version, the FUSE_DEV_IOC_* request numbers, and the relevant struct sizes; the Lean check
 * compares each value with what the shim was compiled with from the same header.
 */

#include <stdint.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <linux/fuse.h>

int main(void) {
    printf("kernel_version=%u\n", (unsigned)FUSE_KERNEL_VERSION);
    printf("kernel_minor_version=%u\n", (unsigned)FUSE_KERNEL_MINOR_VERSION);
    printf("min_read_buffer=%u\n", (unsigned)FUSE_MIN_READ_BUFFER);
    printf("fuse_dev_ioc_magic=%u\n", (unsigned)FUSE_DEV_IOC_MAGIC);
    printf("ioc_clone=%llu\n", (unsigned long long)FUSE_DEV_IOC_CLONE);
    printf("ioc_backing_open=%llu\n", (unsigned long long)FUSE_DEV_IOC_BACKING_OPEN);
    printf("ioc_backing_close=%llu\n", (unsigned long long)FUSE_DEV_IOC_BACKING_CLOSE);
    printf("ioc_sync_init=%llu\n", (unsigned long long)FUSE_DEV_IOC_SYNC_INIT);
    printf("fuse_backing_map_size=%zu\n", sizeof(struct fuse_backing_map));
    printf("fuse_in_header_size=%zu\n", sizeof(struct fuse_in_header));
    printf("fuse_out_header_size=%zu\n", sizeof(struct fuse_out_header));
    printf("fuse_init_in_size=%zu\n", sizeof(struct fuse_init_in));
    printf("fuse_init_out_size=%zu\n", sizeof(struct fuse_init_out));
    printf("fuse_init_ext=%u\n", (unsigned)FUSE_INIT_EXT);
    printf("fopen_passthrough=%u\n", (unsigned)FOPEN_PASSTHROUGH);
    printf("fopen_direct_io=%u\n", (unsigned)FOPEN_DIRECT_IO);
    printf("fuse_passthrough_flags2=%u\n", (unsigned)(FUSE_PASSTHROUGH >> 32));
    printf("fuse_writeback_cache=%u\n", (unsigned)FUSE_WRITEBACK_CACHE);
    return 0;
}
