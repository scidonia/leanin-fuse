/*
 * Independent header-derived fixture for the native device shim behavior checks.
 *
 * Compiled against the active <linux/fuse.h> when the contract check runs. It prints the kernel
 * protocol version, the FUSE_DEV_IOC_* request numbers, and the relevant struct sizes as
 * `key=value` lines; the Lean check parses each key and compares its numeric value with the
 * corresponding `LeanInFuseDevice.Shim.Abi` field.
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
    printf("fopen_direct_io=%u\n", (unsigned)FOPEN_DIRECT_IO);
    return 0;
}
