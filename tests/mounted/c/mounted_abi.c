#include <linux/fuse.h>
#include <stdint.h>

/* Header-derived virtual open flag for the mounted projection server. */
uint32_t mounted_fopen_direct_io(void) {
  return (uint32_t)FOPEN_DIRECT_IO;
}
