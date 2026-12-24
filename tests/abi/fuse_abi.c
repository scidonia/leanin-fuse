/*
 * Kernel ABI fixture for Fuse.Wire.
 *
 * Compiled against the active <linux/fuse.h> in the dev shell. It prints struct sizes, field
 * offsets, and bytes of sample structures filled with fixed values. The Lean check decodes those
 * bytes into Fuse.Wire records and compares them with the same sample values, then re-encodes
 * the records and compares the bytes. This is the independent oracle for layout and endianness;
 * Lean's own encoder/decoder round trip is not the layout authority.
 */

#define _GNU_SOURCE
#include <inttypes.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <fcntl.h>
#include <linux/fs.h>
#include <linux/fuse.h>

static void print_hex(const char *name, const void *p, size_t n) {
    const unsigned char *bytes = p;
    printf("hex.%s=", name);
    for (size_t i = 0; i < n; i++)
        printf("%02x", bytes[i]);
    printf("\n");
}

#define S(t) printf("size." #t "=%zu\n", sizeof(struct t))
#define O(t, f) printf("offset." #t "." #f "=%zu\n", offsetof(struct t, f))

int main(void) {
    S(fuse_in_header);
    O(fuse_in_header, len);
    O(fuse_in_header, opcode);
    O(fuse_in_header, unique);
    O(fuse_in_header, nodeid);
    O(fuse_in_header, uid);
    O(fuse_in_header, gid);
    O(fuse_in_header, pid);
    O(fuse_in_header, total_extlen);
    O(fuse_in_header, padding);

    S(fuse_out_header);
    O(fuse_out_header, len);
    O(fuse_out_header, error);
    O(fuse_out_header, unique);

    S(fuse_attr);
    O(fuse_attr, ino);
    O(fuse_attr, size);
    O(fuse_attr, blocks);
    O(fuse_attr, atime);
    O(fuse_attr, mtime);
    O(fuse_attr, ctime);
    O(fuse_attr, atimensec);
    O(fuse_attr, mtimensec);
    O(fuse_attr, ctimensec);
    O(fuse_attr, mode);
    O(fuse_attr, nlink);
    O(fuse_attr, uid);
    O(fuse_attr, gid);
    O(fuse_attr, rdev);
    O(fuse_attr, blksize);
    O(fuse_attr, flags);

    S(fuse_entry_out);
    O(fuse_entry_out, nodeid);
    O(fuse_entry_out, generation);
    O(fuse_entry_out, entry_valid);
    O(fuse_entry_out, attr_valid);
    O(fuse_entry_out, entry_valid_nsec);
    O(fuse_entry_out, attr_valid_nsec);
    O(fuse_entry_out, attr);

    S(fuse_attr_out);
    O(fuse_attr_out, attr_valid);
    O(fuse_attr_out, attr_valid_nsec);
    O(fuse_attr_out, dummy);
    O(fuse_attr_out, attr);

    S(fuse_open_in);
    O(fuse_open_in, flags);
    O(fuse_open_in, open_flags);
    S(fuse_open_out);
    O(fuse_open_out, fh);
    O(fuse_open_out, open_flags);
    O(fuse_open_out, backing_id);

    S(fuse_read_in);
    O(fuse_read_in, fh);
    O(fuse_read_in, offset);
    O(fuse_read_in, size);
    O(fuse_read_in, read_flags);
    O(fuse_read_in, lock_owner);
    O(fuse_read_in, flags);
    O(fuse_read_in, padding);

    S(fuse_release_in);
    O(fuse_release_in, fh);
    O(fuse_release_in, flags);
    O(fuse_release_in, release_flags);
    O(fuse_release_in, lock_owner);

    S(fuse_forget_in);
    O(fuse_forget_in, nlookup);
    S(fuse_forget_one);
    O(fuse_forget_one, nodeid);
    O(fuse_forget_one, nlookup);
    S(fuse_batch_forget_in);
    O(fuse_batch_forget_in, count);
    O(fuse_batch_forget_in, dummy);
    S(fuse_interrupt_in);
    O(fuse_interrupt_in, unique);
    S(fuse_getattr_in);
    O(fuse_getattr_in, getattr_flags);
    O(fuse_getattr_in, dummy);
    O(fuse_getattr_in, fh);

    S(fuse_init_in);
    O(fuse_init_in, major);
    O(fuse_init_in, minor);
    O(fuse_init_in, max_readahead);
    O(fuse_init_in, flags);
    O(fuse_init_in, flags2);
    S(fuse_init_out);
    O(fuse_init_out, major);
    O(fuse_init_out, minor);
    O(fuse_init_out, max_readahead);
    O(fuse_init_out, flags);
    O(fuse_init_out, max_background);
    O(fuse_init_out, congestion_threshold);
    O(fuse_init_out, max_write);
    O(fuse_init_out, time_gran);
    O(fuse_init_out, max_pages);
    O(fuse_init_out, map_alignment);
    O(fuse_init_out, flags2);
    O(fuse_init_out, max_stack_depth);
    O(fuse_init_out, request_timeout);

    S(fuse_kstatfs);
    O(fuse_kstatfs, blocks);
    O(fuse_kstatfs, bfree);
    O(fuse_kstatfs, bavail);
    O(fuse_kstatfs, files);
    O(fuse_kstatfs, ffree);
    O(fuse_kstatfs, bsize);
    O(fuse_kstatfs, namelen);
    O(fuse_kstatfs, frsize);
    O(fuse_kstatfs, padding);
    S(fuse_statfs_out);
    S(fuse_dirent);
    O(fuse_dirent, ino);
    O(fuse_dirent, off);
    O(fuse_dirent, namelen);
    O(fuse_dirent, type);
    O(fuse_dirent, name);

    S(fuse_write_in);
    O(fuse_write_in, fh);
    O(fuse_write_in, offset);
    O(fuse_write_in, size);
    O(fuse_write_in, write_flags);
    O(fuse_write_in, lock_owner);
    O(fuse_write_in, flags);
    O(fuse_write_in, padding);
    S(fuse_write_out);
    O(fuse_write_out, size);
    O(fuse_write_out, padding);
    S(fuse_setattr_in);
    O(fuse_setattr_in, valid);
    O(fuse_setattr_in, padding);
    O(fuse_setattr_in, fh);
    O(fuse_setattr_in, size);
    O(fuse_setattr_in, lock_owner);
    O(fuse_setattr_in, atime);
    O(fuse_setattr_in, mtime);
    O(fuse_setattr_in, ctime);
    O(fuse_setattr_in, atimensec);
    O(fuse_setattr_in, mtimensec);
    O(fuse_setattr_in, ctimensec);
    O(fuse_setattr_in, mode);
    O(fuse_setattr_in, unused4);
    O(fuse_setattr_in, uid);
    O(fuse_setattr_in, gid);
    O(fuse_setattr_in, unused5);
    S(fuse_create_in);
    O(fuse_create_in, flags);
    O(fuse_create_in, mode);
    O(fuse_create_in, umask);
    O(fuse_create_in, open_flags);
    S(fuse_mkdir_in);
    O(fuse_mkdir_in, mode);
    O(fuse_mkdir_in, umask);
    S(fuse_rename_in);
    O(fuse_rename_in, newdir);
    S(fuse_rename2_in);
    O(fuse_rename2_in, newdir);
    O(fuse_rename2_in, flags);
    O(fuse_rename2_in, padding);
    S(fuse_flush_in);
    O(fuse_flush_in, fh);
    O(fuse_flush_in, unused);
    O(fuse_flush_in, padding);
    O(fuse_flush_in, lock_owner);
    S(fuse_fsync_in);
    O(fuse_fsync_in, fh);
    O(fuse_fsync_in, fsync_flags);
    O(fuse_fsync_in, padding);

    struct fuse_in_header in_header = {
        .len = 0x11223344u,
        .opcode = 1u,
        .unique = UINT64_C(0x0102030405060708),
        .nodeid = UINT64_C(0x1112131415161718),
        .uid = 0x21222324u,
        .gid = 0x31323334u,
        .pid = 0x41424344u,
        .total_extlen = 0x5152u,
        .padding = 0x6162u,
    };
    print_hex("fuse_in_header", &in_header, sizeof(in_header));

    struct fuse_out_header out_header = {
        .len = 0x11223344u,
        .error = -2,
        .unique = UINT64_C(0x0102030405060708),
    };
    print_hex("fuse_out_header", &out_header, sizeof(out_header));

    struct fuse_attr attr = {
        .ino = UINT64_C(0x0102030405060708),
        .size = UINT64_C(0x1112131415161718),
        .blocks = UINT64_C(0x2122232425262728),
        .atime = UINT64_C(0x3132333435363738),
        .mtime = UINT64_C(0x4142434445464748),
        .ctime = UINT64_C(0x5152535455565758),
        .atimensec = 0x61626364u,
        .mtimensec = 0x71727374u,
        .ctimensec = 0x81828384u,
        .mode = 0x91929394u,
        .nlink = 0xa1a2a3a4u,
        .uid = 0xb1b2b3b4u,
        .gid = 0xc1c2c3c4u,
        .rdev = 0xd1d2d3d4u,
        .blksize = 0xe1e2e3e4u,
        .flags = 0xf1f2f3f4u,
    };
    print_hex("fuse_attr", &attr, sizeof(attr));

    struct fuse_entry_out entry_out = {
        .nodeid = UINT64_C(0x0102030405060708),
        .generation = UINT64_C(0x1112131415161718),
        .entry_valid = UINT64_C(0x2122232425262728),
        .attr_valid = UINT64_C(0x3132333435363738),
        .entry_valid_nsec = 0x41424344u,
        .attr_valid_nsec = 0x51525354u,
        .attr = attr,
    };
    print_hex("fuse_entry_out", &entry_out, sizeof(entry_out));

    struct fuse_attr_out attr_out = {
        .attr_valid = UINT64_C(0x2122232425262728),
        .attr_valid_nsec = 0x41424344u,
        .dummy = 0x51525354u,
        .attr = attr,
    };
    print_hex("fuse_attr_out", &attr_out, sizeof(attr_out));

    struct fuse_open_in open_in = { .flags = 0x11223344u, .open_flags = 0x55667788u };
    print_hex("fuse_open_in", &open_in, sizeof(open_in));
    struct fuse_open_out open_out = {
        .fh = UINT64_C(0x0102030405060708),
        .open_flags = 0x11223344u,
        .backing_id = -2,
    };
    print_hex("fuse_open_out", &open_out, sizeof(open_out));

    struct fuse_read_in read_in = {
        .fh = UINT64_C(0x0102030405060708),
        .offset = UINT64_C(0x1112131415161718),
        .size = 0x21222324u,
        .read_flags = 0x31323334u,
        .lock_owner = UINT64_C(0x4142434445464748),
        .flags = 0x51525354u,
        .padding = 0x61626364u,
    };
    print_hex("fuse_read_in", &read_in, sizeof(read_in));

    struct fuse_release_in release_in = {
        .fh = UINT64_C(0x0102030405060708),
        .flags = 0x11223344u,
        .release_flags = 0x55667788u,
        .lock_owner = UINT64_C(0x2122232425262728),
    };
    print_hex("fuse_release_in", &release_in, sizeof(release_in));

    struct fuse_forget_in forget_in = { .nlookup = UINT64_C(0x0102030405060708) };
    print_hex("fuse_forget_in", &forget_in, sizeof(forget_in));
    struct fuse_forget_one forget_one = {
        .nodeid = UINT64_C(0x0102030405060708),
        .nlookup = UINT64_C(0x1112131415161718),
    };
    print_hex("fuse_forget_one", &forget_one, sizeof(forget_one));
    struct fuse_batch_forget_in batch_forget_in = { .count = 0x11223344u, .dummy = 0x55667788u };
    print_hex("fuse_batch_forget_in", &batch_forget_in, sizeof(batch_forget_in));
    struct fuse_interrupt_in interrupt_in = { .unique = UINT64_C(0x0102030405060708) };
    print_hex("fuse_interrupt_in", &interrupt_in, sizeof(interrupt_in));
    struct fuse_getattr_in getattr_in = {
        .getattr_flags = 0x11223344u,
        .dummy = 0x55667788u,
        .fh = UINT64_C(0x0102030405060708),
    };
    print_hex("fuse_getattr_in", &getattr_in, sizeof(getattr_in));

    struct fuse_init_in init_in = {0};
    init_in.major = 7;
    init_in.minor = 45;
    init_in.max_readahead = 0x11223344u;
    init_in.flags = 0x55667788u;
    init_in.flags2 = 0x99aabbccu;
    print_hex("fuse_init_in", &init_in, sizeof(init_in));

    struct fuse_init_out init_out = {0};
    init_out.major = 7;
    init_out.minor = 45;
    init_out.max_readahead = 0x11223344u;
    init_out.flags = 0x55667788u;
    init_out.max_background = 0x1122u;
    init_out.congestion_threshold = 0x3344u;
    init_out.max_write = 0x5566778au;
    init_out.time_gran = 0x99aabbccu;
    init_out.max_pages = 0x1123u;
    init_out.map_alignment = 0x3345u;
    init_out.flags2 = 0x55667789u;
    init_out.max_stack_depth = 0x99aabbcdu;
    init_out.request_timeout = 0x1124u;
    print_hex("fuse_init_out", &init_out, sizeof(init_out));

    struct fuse_kstatfs kstatfs = {
        .blocks = UINT64_C(0x0102030405060708),
        .bfree = UINT64_C(0x1112131415161718),
        .bavail = UINT64_C(0x2122232425262728),
        .files = UINT64_C(0x3132333435363738),
        .ffree = UINT64_C(0x4142434445464748),
        .bsize = 0x11223344u,
        .namelen = 0x55667788u,
        .frsize = 0x99aabbccu,
        .padding = 0xddeeff00u,
    };
    print_hex("fuse_kstatfs", &kstatfs, sizeof(kstatfs));
    struct fuse_statfs_out statfs_out = { .st = kstatfs };
    print_hex("fuse_statfs_out", &statfs_out, sizeof(statfs_out));

    struct fuse_write_in write_in = {
        .fh = UINT64_C(0x0102030405060708),
        .offset = UINT64_C(0x1112131415161718),
        .size = 0x21222324u,
        .write_flags = 0x31323334u,
        .lock_owner = UINT64_C(0x4142434445464748),
        .flags = 0x51525354u,
        .padding = 0x61626364u,
    };
    print_hex("fuse_write_in", &write_in, sizeof(write_in));
    struct fuse_write_out write_out = { .size = 0x11223344u, .padding = 0x55667788u };
    print_hex("fuse_write_out", &write_out, sizeof(write_out));
    struct fuse_setattr_in setattr_in = {
        .valid = 0x11223344u,
        .padding = 0x55667788u,
        .fh = UINT64_C(0x0102030405060708),
        .size = UINT64_C(0x1112131415161718),
        .lock_owner = UINT64_C(0x2122232425262728),
        .atime = UINT64_C(0x3132333435363738),
        .mtime = UINT64_C(0x4142434445464748),
        .ctime = UINT64_C(0x5152535455565758),
        .atimensec = 0x61626364u,
        .mtimensec = 0x71727374u,
        .ctimensec = 0x81828384u,
        .mode = 0x91929394u,
        .unused4 = 0xa1a2a3a4u,
        .uid = 0xb1b2b3b4u,
        .gid = 0xc1c2c3c4u,
        .unused5 = 0xd1d2d3d4u,
    };
    print_hex("fuse_setattr_in", &setattr_in, sizeof(setattr_in));
    struct fuse_create_in create_in = {
        .flags = 0x11223344u,
        .mode = 0x55667788u,
        .umask = 0x99aabbccu,
        .open_flags = 0xddeeff00u,
    };
    print_hex("fuse_create_in", &create_in, sizeof(create_in));
    struct fuse_mkdir_in mkdir_in = { .mode = 0x11223344u, .umask = 0x55667788u };
    print_hex("fuse_mkdir_in", &mkdir_in, sizeof(mkdir_in));
    struct fuse_rename_in rename_in = { .newdir = UINT64_C(0x0102030405060708) };
    print_hex("fuse_rename_in", &rename_in, sizeof(rename_in));
    struct fuse_rename2_in rename2_in = {
        .newdir = UINT64_C(0x0102030405060708),
        .flags = 0x11223344u,
        .padding = 0x55667788u,
    };
    print_hex("fuse_rename2_in", &rename2_in, sizeof(rename2_in));
    struct fuse_flush_in flush_in = {
        .fh = UINT64_C(0x0102030405060708),
        .unused = 0x11223344u,
        .padding = 0x55667788u,
        .lock_owner = UINT64_C(0x2122232425262728),
    };
    print_hex("fuse_flush_in", &flush_in, sizeof(flush_in));
    struct fuse_fsync_in fsync_in = {
        .fh = UINT64_C(0x0102030405060708),
        .fsync_flags = 0x11223344u,
        .padding = 0x55667788u,
    };
    print_hex("fuse_fsync_in", &fsync_in, sizeof(fsync_in));

    unsigned char dirent[32] = {0};
    struct fuse_dirent *fd = (struct fuse_dirent *)dirent;
    fd->ino = UINT64_C(0x0102030405060708);
    fd->off = UINT64_C(0x1112131415161718);
    fd->namelen = 3;
    fd->type = 0x21222324u;
    memcpy(fd->name, "abc", 3);
    print_hex("fuse_dirent", dirent, sizeof(dirent));

    S(fuse_access_in);
    O(fuse_access_in, mask);
    O(fuse_access_in, padding);
    struct fuse_access_in access_in = {
        .mask = 0x11223344u,
        .padding = 0x55667788u,
    };
    print_hex("fuse_access_in", &access_in, sizeof(access_in));
    printf("const.FUSE_ACCESS=%" PRIu32 "\n", (uint32_t)FUSE_ACCESS);
    printf("const.FUSE_PASSTHROUGH_FLAGS2=%" PRIu32 "\n", (uint32_t)(FUSE_PASSTHROUGH >> 32));
    printf("const.FUSE_SETATTR=%" PRIu32 "\n", (uint32_t)FUSE_SETATTR);
    printf("const.FUSE_MKDIR=%" PRIu32 "\n", (uint32_t)FUSE_MKDIR);
    printf("const.FUSE_UNLINK=%" PRIu32 "\n", (uint32_t)FUSE_UNLINK);
    printf("const.FUSE_RMDIR=%" PRIu32 "\n", (uint32_t)FUSE_RMDIR);
    printf("const.FUSE_RENAME=%" PRIu32 "\n", (uint32_t)FUSE_RENAME);
    printf("const.FUSE_WRITE=%" PRIu32 "\n", (uint32_t)FUSE_WRITE);
    printf("const.FUSE_FSYNC=%" PRIu32 "\n", (uint32_t)FUSE_FSYNC);
    printf("const.FUSE_FLUSH=%" PRIu32 "\n", (uint32_t)FUSE_FLUSH);
    printf("const.FUSE_CREATE=%" PRIu32 "\n", (uint32_t)FUSE_CREATE);
    printf("const.FUSE_RENAME2=%" PRIu32 "\n", (uint32_t)FUSE_RENAME2);
    printf("const.FATTR_MODE=%" PRIu32 "\n", (uint32_t)FATTR_MODE);
    printf("const.FATTR_UID=%" PRIu32 "\n", (uint32_t)FATTR_UID);
    printf("const.FATTR_GID=%" PRIu32 "\n", (uint32_t)FATTR_GID);
    printf("const.FATTR_SIZE=%" PRIu32 "\n", (uint32_t)FATTR_SIZE);
    printf("const.FATTR_ATIME=%" PRIu32 "\n", (uint32_t)FATTR_ATIME);
    printf("const.FATTR_MTIME=%" PRIu32 "\n", (uint32_t)FATTR_MTIME);
    printf("const.FATTR_FH=%" PRIu32 "\n", (uint32_t)FATTR_FH);
    printf("const.FATTR_ATIME_NOW=%" PRIu32 "\n", (uint32_t)FATTR_ATIME_NOW);
    printf("const.FATTR_MTIME_NOW=%" PRIu32 "\n", (uint32_t)FATTR_MTIME_NOW);
    printf("const.FATTR_LOCKOWNER=%" PRIu32 "\n", (uint32_t)FATTR_LOCKOWNER);
    printf("const.FATTR_CTIME=%" PRIu32 "\n", (uint32_t)FATTR_CTIME);
    printf("const.FATTR_KILL_SUIDGID=%" PRIu32 "\n", (uint32_t)FATTR_KILL_SUIDGID);
    printf("const.FOPEN_DIRECT_IO=%" PRIu32 "\n", (uint32_t)FOPEN_DIRECT_IO);
    printf("const.FOPEN_KEEP_CACHE=%" PRIu32 "\n", (uint32_t)FOPEN_KEEP_CACHE);
    printf("const.FOPEN_NONSEEKABLE=%" PRIu32 "\n", (uint32_t)FOPEN_NONSEEKABLE);
    printf("const.FOPEN_CACHE_DIR=%" PRIu32 "\n", (uint32_t)FOPEN_CACHE_DIR);
    printf("const.FOPEN_STREAM=%" PRIu32 "\n", (uint32_t)FOPEN_STREAM);
    printf("const.FOPEN_NOFLUSH=%" PRIu32 "\n", (uint32_t)FOPEN_NOFLUSH);
    printf("const.FOPEN_PARALLEL_DIRECT_WRITES=%" PRIu32 "\n", (uint32_t)FOPEN_PARALLEL_DIRECT_WRITES);
    printf("const.FOPEN_PASSTHROUGH=%" PRIu32 "\n", (uint32_t)FOPEN_PASSTHROUGH);
    printf("const.RENAME_NOREPLACE=%" PRIu32 "\n", (uint32_t)RENAME_NOREPLACE);
    printf("const.RENAME_EXCHANGE=%" PRIu32 "\n", (uint32_t)RENAME_EXCHANGE);
    printf("const.RENAME_WHITEOUT=%" PRIu32 "\n", (uint32_t)RENAME_WHITEOUT);
    printf("const.O_RDONLY=%" PRIu32 "\n", (uint32_t)O_RDONLY);
    printf("const.O_WRONLY=%" PRIu32 "\n", (uint32_t)O_WRONLY);
    printf("const.O_RDWR=%" PRIu32 "\n", (uint32_t)O_RDWR);
    printf("const.O_CREAT=%" PRIu32 "\n", (uint32_t)O_CREAT);
    printf("const.O_EXCL=%" PRIu32 "\n", (uint32_t)O_EXCL);
    printf("const.O_TRUNC=%" PRIu32 "\n", (uint32_t)O_TRUNC);
    printf("const.O_APPEND=%" PRIu32 "\n", (uint32_t)O_APPEND);
    printf("const.O_CLOEXEC=%" PRIu32 "\n", (uint32_t)O_CLOEXEC);
    printf("const.O_DIRECTORY=%" PRIu32 "\n", (uint32_t)O_DIRECTORY);
    printf("const.O_NOFOLLOW=%" PRIu32 "\n", (uint32_t)O_NOFOLLOW);
    printf("const.O_DIRECT=%" PRIu32 "\n", (uint32_t)O_DIRECT);

    S(fuse_notify_inval_inode_out);
    O(fuse_notify_inval_inode_out, ino);
    O(fuse_notify_inval_inode_out, off);
    O(fuse_notify_inval_inode_out, len);
    struct fuse_notify_inval_inode_out inval_inode_out = {
        .ino = UINT64_C(0x0102030405060708),
        .off = -2,
        .len = INT64_C(0x1122334455667788),
    };
    print_hex("fuse_notify_inval_inode_out", &inval_inode_out, sizeof(inval_inode_out));

    S(fuse_notify_inval_entry_out);
    O(fuse_notify_inval_entry_out, parent);
    O(fuse_notify_inval_entry_out, namelen);
    O(fuse_notify_inval_entry_out, flags);
    struct fuse_notify_inval_entry_out inval_entry_out = {
        .parent = UINT64_C(0x2122232425262728),
        .namelen = 3u,
        .flags = 0x31323334u,
    };
    print_hex("fuse_notify_inval_entry_out", &inval_entry_out, sizeof(inval_entry_out));

    printf("const.FUSE_NOTIFY_INVAL_INODE=%" PRIu32 "\n", (uint32_t)FUSE_NOTIFY_INVAL_INODE);
    printf("const.FUSE_NOTIFY_INVAL_ENTRY=%" PRIu32 "\n", (uint32_t)FUSE_NOTIFY_INVAL_ENTRY);

    struct fuse_notify_inval_inode_out frame_inode_payload = {
        .ino = UINT64_C(0x0102030405060708),
        .off = INT64_C(0x1112131415161718),
        .len = INT64_C(0x1122334455667788),
    };
    struct fuse_out_header frame_inode_header = {
        .len = (uint32_t)(sizeof(struct fuse_out_header) + sizeof(frame_inode_payload)),
        .error = FUSE_NOTIFY_INVAL_INODE,
        .unique = 0,
    };
    unsigned char inode_frame[sizeof(struct fuse_out_header) + sizeof(frame_inode_payload)];
    memcpy(inode_frame, &frame_inode_header, sizeof(frame_inode_header));
    memcpy(inode_frame + sizeof(frame_inode_header), &frame_inode_payload,
           sizeof(frame_inode_payload));
    print_hex("fuse_notify_inval_inode_frame", inode_frame, sizeof(inode_frame));

    struct fuse_notify_inval_entry_out frame_entry_payload = {
        .parent = UINT64_C(0x2122232425262728),
        .namelen = 3u,
        .flags = 0u,
    };
    struct fuse_out_header frame_entry_header = {
        .len = (uint32_t)(sizeof(struct fuse_out_header) + sizeof(frame_entry_payload) + 3 + 1),
        .error = FUSE_NOTIFY_INVAL_ENTRY,
        .unique = 0,
    };
    unsigned char entry_frame[sizeof(struct fuse_out_header) + sizeof(frame_entry_payload) + 3 + 1];
    memcpy(entry_frame, &frame_entry_header, sizeof(frame_entry_header));
    memcpy(entry_frame + sizeof(frame_entry_header), &frame_entry_payload,
           sizeof(frame_entry_payload));
    memcpy(entry_frame + sizeof(frame_entry_header) + sizeof(frame_entry_payload), "abc\0", 4);
    print_hex("fuse_notify_inval_entry_frame", entry_frame, sizeof(entry_frame));

    S(fuse_link_in);
    O(fuse_link_in, oldnodeid);
    S(fuse_mknod_in);
    O(fuse_mknod_in, mode);
    O(fuse_mknod_in, rdev);
    O(fuse_mknod_in, umask);
    O(fuse_mknod_in, padding);
    S(fuse_setxattr_in);
    O(fuse_setxattr_in, size);
    O(fuse_setxattr_in, flags);
    O(fuse_setxattr_in, setxattr_flags);
    O(fuse_setxattr_in, padding);
    S(fuse_getxattr_in);
    O(fuse_getxattr_in, size);
    O(fuse_getxattr_in, padding);
    S(fuse_getxattr_out);
    O(fuse_getxattr_out, size);
    O(fuse_getxattr_out, padding);
    S(fuse_fallocate_in);
    O(fuse_fallocate_in, fh);
    O(fuse_fallocate_in, offset);
    O(fuse_fallocate_in, length);
    O(fuse_fallocate_in, mode);
    O(fuse_fallocate_in, padding);
    S(fuse_lseek_in);
    O(fuse_lseek_in, fh);
    O(fuse_lseek_in, offset);
    O(fuse_lseek_in, whence);
    O(fuse_lseek_in, padding);
    S(fuse_lseek_out);
    O(fuse_lseek_out, offset);
    S(fuse_copy_file_range_in);
    O(fuse_copy_file_range_in, fh_in);
    O(fuse_copy_file_range_in, off_in);
    O(fuse_copy_file_range_in, nodeid_out);
    O(fuse_copy_file_range_in, fh_out);
    O(fuse_copy_file_range_in, off_out);
    O(fuse_copy_file_range_in, len);
    O(fuse_copy_file_range_in, flags);
    S(fuse_sx_time);
    O(fuse_sx_time, tv_sec);
    O(fuse_sx_time, tv_nsec);
    O(fuse_sx_time, __reserved);
    S(fuse_statx);
    O(fuse_statx, mask);
    O(fuse_statx, blksize);
    O(fuse_statx, attributes);
    O(fuse_statx, nlink);
    O(fuse_statx, uid);
    O(fuse_statx, gid);
    O(fuse_statx, mode);
    O(fuse_statx, __spare0);
    O(fuse_statx, ino);
    O(fuse_statx, size);
    O(fuse_statx, blocks);
    O(fuse_statx, attributes_mask);
    O(fuse_statx, atime);
    O(fuse_statx, btime);
    O(fuse_statx, ctime);
    O(fuse_statx, mtime);
    O(fuse_statx, rdev_major);
    O(fuse_statx, rdev_minor);
    O(fuse_statx, dev_major);
    O(fuse_statx, dev_minor);
    O(fuse_statx, __spare2);
    S(fuse_statx_in);
    O(fuse_statx_in, getattr_flags);
    O(fuse_statx_in, reserved);
    O(fuse_statx_in, fh);
    O(fuse_statx_in, sx_flags);
    O(fuse_statx_in, sx_mask);
    S(fuse_statx_out);
    O(fuse_statx_out, attr_valid);
    O(fuse_statx_out, attr_valid_nsec);
    O(fuse_statx_out, flags);
    O(fuse_statx_out, spare);
    O(fuse_statx_out, stat);
    S(fuse_direntplus);
    O(fuse_direntplus, entry_out);
    O(fuse_direntplus, dirent);
    O(fuse_direntplus, dirent.name);

    struct fuse_link_in link_in = { .oldnodeid = UINT64_C(0x0102030405060708) };
    print_hex("fuse_link_in", &link_in, sizeof(link_in));
    struct fuse_mknod_in mknod_in = {
        .mode = 0x11223344u,
        .rdev = 0x55667788u,
        .umask = 0x99aabbccu,
        .padding = 0xddeeff00u,
    };
    print_hex("fuse_mknod_in", &mknod_in, sizeof(mknod_in));
    struct fuse_setxattr_in setxattr_in = {
        .size = 0x11223344u,
        .flags = 0x55667788u,
        .setxattr_flags = 0x99aabbccu,
        .padding = 0xddeeff00u,
    };
    print_hex("fuse_setxattr_in", &setxattr_in, sizeof(setxattr_in));
    struct fuse_getxattr_in getxattr_in = {
        .size = 0x11223344u,
        .padding = 0x55667788u,
    };
    print_hex("fuse_getxattr_in", &getxattr_in, sizeof(getxattr_in));
    struct fuse_getxattr_out getxattr_out = {
        .size = 0x99aabbccu,
        .padding = 0xddeeff00u,
    };
    print_hex("fuse_getxattr_out", &getxattr_out, sizeof(getxattr_out));
    struct fuse_fallocate_in fallocate_in = {
        .fh = UINT64_C(0x0102030405060708),
        .offset = UINT64_C(0x1112131415161718),
        .length = UINT64_C(0x2122232425262728),
        .mode = 0x31323334u,
        .padding = 0x41424344u,
    };
    print_hex("fuse_fallocate_in", &fallocate_in, sizeof(fallocate_in));
    struct fuse_lseek_in lseek_in = {
        .fh = UINT64_C(0x0102030405060708),
        .offset = UINT64_C(0x1112131415161718),
        .whence = 0x21222324u,
        .padding = 0x31323334u,
    };
    print_hex("fuse_lseek_in", &lseek_in, sizeof(lseek_in));
    struct fuse_lseek_out lseek_out = { .offset = UINT64_C(0x0102030405060708) };
    print_hex("fuse_lseek_out", &lseek_out, sizeof(lseek_out));
    struct fuse_copy_file_range_in copy_file_range_in = {
        .fh_in = UINT64_C(0x0102030405060708),
        .off_in = UINT64_C(0x1112131415161718),
        .nodeid_out = UINT64_C(0x2122232425262728),
        .fh_out = UINT64_C(0x3132333435363738),
        .off_out = UINT64_C(0x4142434445464748),
        .len = UINT64_C(0x5152535455565758),
        .flags = UINT64_C(0x6162636465666768),
    };
    print_hex("fuse_copy_file_range_in", &copy_file_range_in, sizeof(copy_file_range_in));
    struct fuse_sx_time sx_time = {
        .tv_sec = INT64_C(-2),
        .tv_nsec = 0x11223344u,
        .__reserved = -3,
    };
    print_hex("fuse_sx_time", &sx_time, sizeof(sx_time));
    struct fuse_statx statx = {
        .mask = 0x11223344u,
        .blksize = 0x55667788u,
        .attributes = UINT64_C(0x0102030405060708),
        .nlink = 0x21222324u,
        .uid = 0x31323334u,
        .gid = 0x41424344u,
        .mode = 0x5152u,
        .__spare0 = { 0x6162u },
        .ino = UINT64_C(0x1112131415161718),
        .size = UINT64_C(0x2122232425262728),
        .blocks = UINT64_C(0x3132333435363738),
        .attributes_mask = UINT64_C(0x4142434445464748),
        .atime = {
            .tv_sec = INT64_C(-2),
            .tv_nsec = 0x61626364u,
            .__reserved = -3,
        },
        .btime = {
            .tv_sec = UINT64_C(0x5152535455565758),
            .tv_nsec = 0x71727374u,
            .__reserved = 0x8182,
        },
        .ctime = {
            .tv_sec = UINT64_C(0x6162636465666768),
            .tv_nsec = 0x91929394u,
            .__reserved = 0xa1a2,
        },
        .mtime = {
            .tv_sec = UINT64_C(0x7172737475767778),
            .tv_nsec = 0xb1b2b3b4u,
            .__reserved = 0xc1c2,
        },
        .rdev_major = 0xd1d2d3d4u,
        .rdev_minor = 0xe1e2e3e4u,
        .dev_major = 0xf1f2f3f4u,
        .dev_minor = 0x01020304u,
    };
    print_hex("fuse_statx", &statx, sizeof(statx));
    struct fuse_statx_in statx_in = {
        .getattr_flags = 0x11223344u,
        .reserved = 0x55667788u,
        .fh = UINT64_C(0x0102030405060708),
        .sx_flags = 0x21222324u,
        .sx_mask = 0x31323334u,
    };
    print_hex("fuse_statx_in", &statx_in, sizeof(statx_in));
    struct fuse_statx_out statx_out = {
        .attr_valid = UINT64_C(0x0102030405060708),
        .attr_valid_nsec = 0x11223344u,
        .flags = 0x55667788u,
        .stat = statx,
    };
    print_hex("fuse_statx_out", &statx_out, sizeof(statx_out));
    unsigned char direntplus[160] = {0};
    struct fuse_direntplus *fdp = (struct fuse_direntplus *)direntplus;
    fdp->entry_out = entry_out;
    fdp->dirent.ino = UINT64_C(0x9192939495969798);
    fdp->dirent.off = UINT64_C(0xa1a2a3a4a5a6a7a8);
    fdp->dirent.namelen = 3;
    fdp->dirent.type = 0xb1b2b3b4u;
    memcpy(fdp->dirent.name, "abc", 3);
    print_hex("fuse_direntplus", direntplus, sizeof(direntplus));

    printf("const.FUSE_COMPAT_SETXATTR_IN_SIZE=%" PRIu32 "\n",
           (uint32_t)FUSE_COMPAT_SETXATTR_IN_SIZE);
    printf("const.FUSE_SETXATTR_EXT=%" PRIu32 "\n",
           (uint32_t)FUSE_SETXATTR_EXT);
    printf("const.FUSE_SETXATTR_ACL_KILL_SGID=%" PRIu32 "\n",
           (uint32_t)FUSE_SETXATTR_ACL_KILL_SGID);
    printf("const.FUSE_READLINK=%" PRIu32 "\n", (uint32_t)FUSE_READLINK);
    printf("const.FUSE_SYMLINK=%" PRIu32 "\n", (uint32_t)FUSE_SYMLINK);
    printf("const.FUSE_MKNOD=%" PRIu32 "\n", (uint32_t)FUSE_MKNOD);
    printf("const.FUSE_LINK=%" PRIu32 "\n", (uint32_t)FUSE_LINK);
    printf("const.FUSE_SETXATTR=%" PRIu32 "\n", (uint32_t)FUSE_SETXATTR);
    printf("const.FUSE_GETXATTR=%" PRIu32 "\n", (uint32_t)FUSE_GETXATTR);
    printf("const.FUSE_LISTXATTR=%" PRIu32 "\n", (uint32_t)FUSE_LISTXATTR);
    printf("const.FUSE_REMOVEXATTR=%" PRIu32 "\n", (uint32_t)FUSE_REMOVEXATTR);
    printf("const.FUSE_FSYNCDIR=%" PRIu32 "\n", (uint32_t)FUSE_FSYNCDIR);
    printf("const.FUSE_FALLOCATE=%" PRIu32 "\n", (uint32_t)FUSE_FALLOCATE);
    printf("const.FUSE_READDIRPLUS=%" PRIu32 "\n", (uint32_t)FUSE_READDIRPLUS);
    printf("const.FUSE_LSEEK=%" PRIu32 "\n", (uint32_t)FUSE_LSEEK);
    printf("const.FUSE_COPY_FILE_RANGE=%" PRIu32 "\n", (uint32_t)FUSE_COPY_FILE_RANGE);
    printf("const.FUSE_STATX=%" PRIu32 "\n", (uint32_t)FUSE_STATX);

    return 0;
}
