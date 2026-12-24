#!/usr/bin/env python3
"""Extended-operation client for the mounted smoke tests.

Usage: extended_client.py read-only <mnt> <tmp>
       extended_client.py writable <mnt> <tmp>

Exercises the extended FUSE operations through the mounted filesystem and
exits 0 only when every assertion holds. Uses only the Python standard
library and ctypes; no clock, sleep, or network access.
"""

import ctypes
import errno
import os
import stat
import struct
import sys

HELLO_BYTES = b"hello from leanin-fuse mounted smoke\n"
XATTR_BYTES = b"xattr content\n"
XATTR_NAME = "user.smoke"
XATTR_VALUE = b"value"
XATTR_VALUE2 = b"value2"

STATX_BASIC_STATS = 0x7FF
STATX_BTIME = 0x800
STATX_MNT_ID = 0x1000
AT_FDCWD = -100
FALLOC_FL_KEEP_SIZE = 0x01
FALLOC_FL_PUNCH_HOLE = 0x02

READ_ONLY_ROOT = [
    ".metadata.json",
    "answer.txt",
    "hello.txt",
    "link-to-hello",
    "sub",
    "xattr.txt",
]
SUB_LISTING = [".metadata.json", "nested.txt"]
# The writable fixture starts with answer.txt, hello.txt, sub, and write.txt; earlier
# writable smoke steps create created.txt and fsync.bin before this client runs.
WRITABLE_ROOT = [
    ".metadata.json",
    "answer.txt",
    "created.txt",
    "fsync.bin",
    "hello.txt",
    "sub",
    "write.txt",
]
EXT_ENTRIES = [
    "ext-link",
    "ext-hard",
    "ext-fifo",
    "ext-xattr.txt",
    "ext-falloc.bin",
    "ext-src.txt",
    "ext-dst.txt",
]

libc = ctypes.CDLL(None, use_errno=True)


class Failure(Exception):
    pass


def fail(message):
    raise Failure(message)


def check_equal(label, actual, expected):
    if actual != expected:
        fail(f"{label}: observed {actual!r}, expected {expected!r}")


def read_path(path):
    with open(path, "rb") as handle:
        return handle.read()


def read_fd_all(fd, length):
    chunks = []
    remaining = length
    while remaining > 0:
        chunk = os.read(fd, remaining)
        if not chunk:
            break
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def call(label, action):
    try:
        return action()
    except OSError as exc:
        fail(f"{label}: {exc.strerror} (errno {exc.errno})")


def expect_errno(label, expected, action):
    try:
        action()
    except OSError as exc:
        if exc.errno != expected:
            name = errno.errorcode.get(expected, str(expected))
            fail(f"{label}: expected {name} ({expected}), observed errno {exc.errno} ({exc.strerror})")
        return
    name = errno.errorcode.get(expected, str(expected))
    fail(f"{label}: expected {name} ({expected}), call succeeded")


def check_listing(path, expected):
    actual = sorted(os.listdir(path))
    check_equal(f"listing of {path}", actual, expected)


def statx_call(path):
    if not hasattr(libc, "statx"):
        fail("libc.statx is unavailable")
    libc.statx.argtypes = [
        ctypes.c_int,
        ctypes.c_char_p,
        ctypes.c_int,
        ctypes.c_uint,
        ctypes.c_void_p,
    ]
    libc.statx.restype = ctypes.c_int
    buf = ctypes.create_string_buffer(256)
    request_mask = STATX_BASIC_STATS | STATX_BTIME | STATX_MNT_ID
    rc = libc.statx(AT_FDCWD, os.fsencode(path), 0, request_mask, buf)
    if rc != 0:
        err = ctypes.get_errno()
        fail(f"statx({path}) failed: {os.strerror(err)} (errno {err})")
    raw = buf.raw
    mask, blksize, _attributes = struct.unpack_from("<IIQ", raw, 0)
    return {
        "mask": mask,
        "blksize": blksize,
        "ino": struct.unpack_from("<Q", raw, 32)[0],
        "size": struct.unpack_from("<Q", raw, 40)[0],
        "mode": struct.unpack_from("<H", raw, 28)[0],
    }


def check_statx(path):
    observed = statx_call(path)
    expected = os.stat(path)
    if (observed["mask"] & STATX_BASIC_STATS) != STATX_BASIC_STATS:
        fail(f"statx({path}) mask {observed['mask']:#x} does not cover basic stats")
    check_equal(f"statx({path}).blksize", observed["blksize"], expected.st_blksize)
    check_equal(f"statx({path}).ino", observed["ino"], expected.st_ino)
    check_equal(f"statx({path}).size", observed["size"], expected.st_size)
    if stat.S_IFMT(observed["mode"]) != stat.S_IFREG:
        fail(f"statx({path}).mode type bits {stat.S_IFMT(observed['mode']):#x} != S_IFREG")


def check_lseek(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        size = os.fstat(fd).st_size
        check_equal(f"lseek({path}, 0, SEEK_DATA)", os.lseek(fd, 0, os.SEEK_DATA), 0)
        check_equal(f"lseek({path}, 0, SEEK_HOLE)", os.lseek(fd, 0, os.SEEK_HOLE), size)
        check_equal(f"lseek({path}, size, SEEK_HOLE)", os.lseek(fd, size, os.SEEK_HOLE), size)
    finally:
        os.close(fd)


def fsync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def make_file(path, data=b""):
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
    try:
        if data:
            written = os.write(fd, data)
            if written != len(data):
                fail(f"write to {path} wrote {written} of {len(data)} bytes")
    finally:
        os.close(fd)


def libc_fallocate(fd, mode, offset, length):
    if not hasattr(libc, "fallocate"):
        fail("libc.fallocate is unavailable")
    libc.fallocate.argtypes = [
        ctypes.c_int,
        ctypes.c_int,
        ctypes.c_longlong,
        ctypes.c_longlong,
    ]
    libc.fallocate.restype = ctypes.c_int
    rc = libc.fallocate(fd, mode, offset, length)
    if rc != 0:
        err = ctypes.get_errno()
        fail(
            f"fallocate(fd={fd}, mode={mode}, offset={offset}, length={length}) failed: "
            f"{os.strerror(err)} (errno {err})"
        )


def copy_file_range_exact(fd_in, offset_in, fd_out, offset_out, length):
    if hasattr(os, "copy_file_range"):
        return os.copy_file_range(fd_in, fd_out, length, offset_in, offset_out)
    if not hasattr(libc, "copy_file_range"):
        fail("neither os.copy_file_range nor libc.copy_file_range is available")
    libc.copy_file_range.argtypes = [
        ctypes.c_int,
        ctypes.POINTER(ctypes.c_longlong),
        ctypes.c_int,
        ctypes.POINTER(ctypes.c_longlong),
        ctypes.c_size_t,
        ctypes.c_uint,
    ]
    libc.copy_file_range.restype = ctypes.c_ssize_t
    in_off = ctypes.c_longlong(offset_in)
    out_off = ctypes.c_longlong(offset_out)
    rc = libc.copy_file_range(
        fd_in, ctypes.byref(in_off), fd_out, ctypes.byref(out_off), length, 0
    )
    if rc < 0:
        err = ctypes.get_errno()
        fail(f"copy_file_range failed: {os.strerror(err)} (errno {err})")
    return rc


def cleanup_ext(mnt):
    for name in EXT_ENTRIES:
        path = os.path.join(mnt, name)
        try:
            os.unlink(path)
        except OSError as exc:
            if exc.errno != errno.ENOENT:
                raise


def read_only_checks(mnt):
    hello = os.path.join(mnt, "hello.txt")
    link = os.path.join(mnt, "link-to-hello")
    xattr_file = os.path.join(mnt, "xattr.txt")

    check_listing(mnt, READ_ONLY_ROOT)
    check_listing(os.path.join(mnt, "sub"), SUB_LISTING)

    check_equal("readlink(link-to-hello)", os.readlink(link), "hello.txt")
    check_equal("reading link-to-hello", read_path(link), HELLO_BYTES)
    expect_errno("readlink(hello.txt)", errno.EINVAL, lambda: os.readlink(hello))

    check_equal(f"getxattr(xattr.txt, {XATTR_NAME})", os.getxattr(xattr_file, XATTR_NAME), XATTR_VALUE)
    check_equal(f"listxattr(xattr.txt)", sorted(os.listxattr(xattr_file)), [XATTR_NAME])
    expect_errno(
        "getxattr(xattr.txt, user.missing)",
        errno.ENODATA,
        lambda: os.getxattr(xattr_file, "user.missing"),
    )
    check_equal("listxattr(hello.txt)", os.listxattr(hello), [])
    check_equal("xattr.txt bytes", read_path(xattr_file), XATTR_BYTES)

    check_lseek(hello)
    check_statx(hello)
    fsync_dir(mnt)

    # Every mutation must be refused by the read-only mount and leave the tree unchanged.
    expect_errno(
        "symlink on read-only mount",
        errno.EROFS,
        lambda: os.symlink("hello.txt", os.path.join(mnt, "refused-link")),
    )
    expect_errno(
        "link on read-only mount",
        errno.EROFS,
        lambda: os.link(hello, os.path.join(mnt, "refused-hard")),
    )
    expect_errno(
        "mknod FIFO on read-only mount",
        errno.EROFS,
        lambda: os.mknod(os.path.join(mnt, "refused-fifo"), stat.S_IFIFO | 0o600),
    )
    expect_errno(
        "setxattr on read-only mount",
        errno.EROFS,
        lambda: os.setxattr(hello, XATTR_NAME, XATTR_VALUE),
    )
    expect_errno(
        "removexattr on read-only mount",
        errno.EROFS,
        lambda: os.removexattr(xattr_file, XATTR_NAME),
    )
    expect_errno(
        "create on read-only mount",
        errno.EROFS,
        lambda: os.open(os.path.join(mnt, "refused-create.txt"), os.O_WRONLY | os.O_CREAT, 0o644),
    )
    expect_errno(
        "open for writing on read-only mount",
        errno.EROFS,
        lambda: os.open(hello, os.O_WRONLY),
    )

    check_listing(mnt, READ_ONLY_ROOT)
    check_listing(os.path.join(mnt, "sub"), SUB_LISTING)
    check_equal("hello.txt bytes after refusals", read_path(hello), HELLO_BYTES)
    check_equal("xattr.txt bytes after refusals", read_path(xattr_file), XATTR_BYTES)
    check_equal(
        f"getxattr(xattr.txt, {XATTR_NAME}) after refusals",
        os.getxattr(xattr_file, XATTR_NAME),
        XATTR_VALUE,
    )


def writable_checks(mnt):
    hello = os.path.join(mnt, "hello.txt")
    sub = os.path.join(mnt, "sub")

    check_listing(mnt, WRITABLE_ROOT)
    check_listing(sub, SUB_LISTING)
    check_lseek(hello)
    check_statx(hello)

    try:
        # SYMLINK / READLINK
        link = os.path.join(mnt, "ext-link")
        os.symlink("hello.txt", link)
        check_equal("readlink(ext-link)", os.readlink(link), "hello.txt")
        check_equal("reading ext-link", read_path(link), HELLO_BYTES)
        os.unlink(link)

        # LINK
        hard = os.path.join(mnt, "ext-hard")
        hello_stat = os.stat(hello)
        os.link(hello, hard)
        hard_stat = os.stat(hard)
        shared_stat = os.stat(hello)
        check_equal("hard link inode", hard_stat.st_ino, hello_stat.st_ino)
        check_equal("hard link nlink", shared_stat.st_nlink, 2)
        check_equal("ext-hard bytes", read_path(hard), HELLO_BYTES)
        check_equal("hello.txt bytes with link", read_path(hello), HELLO_BYTES)
        os.unlink(hard)
        check_equal("hello.txt nlink after unlink", os.stat(hello).st_nlink, 1)

        # MKNOD: the kernel routes FIFO creation to MKNOD, which Mem refuses by type.
        fifo = os.path.join(mnt, "ext-fifo")
        expect_errno(
            "mknod FIFO",
            errno.EOPNOTSUPP,
            lambda: os.mknod(fifo, stat.S_IFIFO | 0o600),
        )
        if os.path.exists(fifo):
            fail("mknod FIFO left ext-fifo present after refusal")

        # xattr write/read/remove
        xattr_file = os.path.join(mnt, "ext-xattr.txt")
        call("create ext-xattr.txt", lambda: make_file(xattr_file))
        call("setxattr value", lambda: os.setxattr(xattr_file, XATTR_NAME, XATTR_VALUE))
        check_equal(
            "getxattr after set",
            call("getxattr value", lambda: os.getxattr(xattr_file, XATTR_NAME)),
            XATTR_VALUE,
        )
        call("setxattr replace", lambda: os.setxattr(xattr_file, XATTR_NAME, XATTR_VALUE2))
        check_equal(
            "getxattr after replace",
            call("getxattr replace", lambda: os.getxattr(xattr_file, XATTR_NAME)),
            XATTR_VALUE2,
        )
        expect_errno(
            "setxattr XATTR_CREATE on existing",
            errno.EEXIST,
            lambda: os.setxattr(xattr_file, XATTR_NAME, XATTR_VALUE, os.XATTR_CREATE),
        )
        expect_errno(
            "setxattr XATTR_REPLACE on missing",
            errno.ENODATA,
            lambda: os.setxattr(xattr_file, "user.missing", XATTR_VALUE, os.XATTR_REPLACE),
        )
        check_equal(
            "listxattr after set",
            sorted(call("listxattr", lambda: os.listxattr(xattr_file))),
            [XATTR_NAME],
        )
        call("removexattr", lambda: os.removexattr(xattr_file, XATTR_NAME))
        expect_errno(
            "getxattr after remove",
            errno.ENODATA,
            lambda: os.getxattr(xattr_file, XATTR_NAME),
        )
        expect_errno(
            "removexattr missing",
            errno.ENODATA,
            lambda: os.removexattr(xattr_file, "user.missing"),
        )
        os.unlink(xattr_file)

        # FALLOCATE
        falloc = os.path.join(mnt, "ext-falloc.bin")
        fd = os.open(falloc, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
        try:
            libc_fallocate(fd, 0, 0, 4096)
            size = os.fstat(fd).st_size
            check_equal("fallocate size", size, 4096)
            os.lseek(fd, 0, os.SEEK_SET)
            data = read_fd_all(fd, 4096)
            check_equal("fallocate zeros length", len(data), 4096)
            check_equal("fallocate zeros content", data, b"\x00" * 4096)
            os.lseek(fd, 0, os.SEEK_SET)
            written = os.write(fd, b"abc")
            check_equal("fallocate test write count", written, 3)
            libc_fallocate(fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE, 0, 2)
            size = os.fstat(fd).st_size
            check_equal("fallocate punch-hole size", size, 4096)
            os.lseek(fd, 0, os.SEEK_SET)
            data = read_fd_all(fd, 4096)
            check_equal("fallocate punch-hole length", len(data), 4096)
            check_equal("fallocate punch-hole first bytes", data[:3], b"\x00\x00c")
            check_equal("fallocate punch-hole tail", data[3:], b"\x00" * 4093)
        finally:
            os.close(fd)
        os.unlink(falloc)

        # COPY_FILE_RANGE
        src = os.path.join(mnt, "ext-src.txt")
        dst = os.path.join(mnt, "ext-dst.txt")
        src_bytes = b"0123456789abcdef"
        make_file(src, src_bytes)
        make_file(dst)
        src_fd = os.open(src, os.O_RDONLY)
        try:
            dst_fd = os.open(dst, os.O_RDWR)
            try:
                copied = copy_file_range_exact(src_fd, 0, dst_fd, 0, 8)
                check_equal("copy_file_range count", copied, 8)
            finally:
                os.close(dst_fd)
        finally:
            os.close(src_fd)
        check_equal("copy_file_range dst bytes", read_path(dst), src_bytes[:8])
        check_equal("copy_file_range dst size", os.stat(dst).st_size, 8)
        check_equal("copy_file_range src bytes", read_path(src), src_bytes)
        os.unlink(src)
        os.unlink(dst)

        # FSYNCDIR on root and sub
        fsync_dir(mnt)
        fsync_dir(sub)
    finally:
        cleanup_ext(mnt)

    check_listing(mnt, WRITABLE_ROOT)
    check_listing(sub, SUB_LISTING)


def main(argv):
    if len(argv) != 4 or argv[1] not in ("read-only", "writable"):
        print("usage: extended_client.py <read-only|writable> <mnt> <tmp>", file=sys.stderr)
        return 2
    mode = argv[1]
    mnt = argv[2]
    tmp = argv[3]
    if not os.path.isdir(mnt):
        print(f"FAIL extended client: mountpoint {mnt} is not a directory", file=sys.stderr)
        return 1
    if not os.path.isdir(tmp):
        print(f"FAIL extended client: temporary directory {tmp} is not a directory", file=sys.stderr)
        return 1
    try:
        if mode == "read-only":
            read_only_checks(mnt)
        else:
            writable_checks(mnt)
    except Failure as exc:
        print(f"FAIL extended client ({mode}): {exc}", file=sys.stderr)
        return 1
    except Exception as exc:  # unexpected client failure is still a loud failure
        print(
            f"FAIL extended client ({mode}): {type(exc).__name__}: {exc}",
            file=sys.stderr,
        )
        return 1
    print(f"ok extended client ({mode})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
