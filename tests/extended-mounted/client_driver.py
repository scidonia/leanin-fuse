#!/usr/bin/env python3
"""Client-side mounted extended-operation driver for the projection and passthrough servers.

Projection mode starts the built server over a temporary work directory, waits for the
machine-readable READY report, checks the deterministic extended-operation fixture tree,
exercises symlink/readlink, hard links, mknod, extended-attribute create/replace/size/ERANGE/
name/refusal behavior, fallocate, copy_file_range, fsyncdir, readdirplus, lseek, and statx
through the mounted path, then checks the backing read-open registration branch (the exact
nonterminal unprivileged ``EPERM`` ``BLOCKED phase=backing-open`` refusal bound to READY, or the
privileged kernel backing read path), host permission/policy refusals, and continued extended
operations after the blocker. Passthrough mode mounts the mixed ``Fuse.Mem`` tree with a host
backing file, checks the writable backing open branch (the exact ``EPERM`` refusal on an
unprivileged host while the host backing bytes stay unchanged, or the privileged kernel write
path), and drives the same extended-operation matrix over the virtual tree. It stops the server
with SIGTERM and verifies STATS, DONE, clean unmount, and mountpoint absence from
/proc/self/mountinfo. Every mismatch prints a loud FAIL line and exits nonzero; a bounded wait
that expires is a failure, never a skip.
"""

import argparse
import contextlib
import ctypes
import errno
import os
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import time


EXT_MUTABLE_INITIAL = b"extended mutable initial\n"
EXT_READONLY_BYTES = b"extended readonly initial\n"
EXT_PERM0444_BYTES = b"extended permission 0444\n"
EXT_DENY_BYTES = b"extended policy deny entry\n"
CRED_OWNED_BYTES = b"extended credential owner\n"
CRED_POLICY_BYTES = b"extended credential policy\n"
BACKING_SIZE = 262144
BACKING_WRITE_PATCH = b"KERNEL-PATCH"
BACKING_COMPONENTS = ["data", "backing.bin"]
ROOT_LISTING = [".metadata.json", "cred", "data", "ext"]
EXT_LISTING = [
    ".metadata.json",
    "deny.txt",
    "dir-0555",
    "mutable.txt",
    "perm-0444.txt",
    "readonly.txt",
]
DATA_LISTING = [".metadata.json", "backing.bin"]
CRED_LISTING = [".metadata.json", "dir", "owned.txt", "policy.txt"]
CRED_DIR_LISTING = [".metadata.json"]
DIR0555_LISTING = [".metadata.json"]
PASSTHROUGH_ROOT_LISTING = [".metadata.json", "backing.txt", "cred", "ext", "sub"]
PASSTHROUGH_ROOT_ENTRY_TYPES = {
    "backing.txt": stat.S_IFREG,
    "cred": stat.S_IFDIR,
    "ext": stat.S_IFDIR,
    "sub": stat.S_IFDIR,
}
SUB_LISTING = [".metadata.json"]
EXT_ENTRY_TYPES = {
    "deny.txt": stat.S_IFREG,
    "dir-0555": stat.S_IFDIR,
    "mutable.txt": stat.S_IFREG,
    "perm-0444.txt": stat.S_IFREG,
    "readonly.txt": stat.S_IFREG,
}
ROOT_ENTRY_TYPES = {
    "cred": stat.S_IFDIR,
    "data": stat.S_IFDIR,
    "ext": stat.S_IFDIR,
}
DATA_ENTRY_TYPES = {"backing.bin": stat.S_IFREG}
CRED_ENTRY_TYPES = {
    "dir": stat.S_IFDIR,
    "owned.txt": stat.S_IFREG,
    "policy.txt": stat.S_IFREG,
}
SYMLINK_TARGET = b"mutable.txt"
XATTR_VALUE1 = b"value-one"
XATTR_VALUE2 = b"value-two-longer"
XATTR_LONG_OK_NAME = b"user." + b"x" * 250
XATTR_TOO_LONG_NAME = b"user." + b"x" * 251
XATTR_FLAG_CREATE = 1
XATTR_FLAG_REPLACE = 2
FALLOC_KEEP_SIZE = 0x01
FALLOC_PUNCH_HOLE = 0x02
FALLOC_UNSUPPORTED = 0x08
STATX_BASIC_STATS = 0x7FF
STATX_BTIME = 0x800
STATX_MNT_ID = 0x1000
AT_FDCWD = -100
AT_SYMLINK_NOFOLLOW = 0x100
NS_ENTRIES = [
    "xe-link",
    "xe-loop",
    "xe-hard",
    "xe-mknod",
    "xe-fifo",
    "xt-xattr",
    "xt-xshare",
    "xe-xhard",
    "xt-falloc.bin",
    "xt-src.txt",
    "xt-dst.txt",
    "xt-lseek.bin",
]
BLOCKED_BACKING_RE = re.compile(
    r"^BLOCKED phase=backing-open errno=1 "
    r"detail=registering backing file for logical id 1 failed: errno 1 "
    r"mountTool=fusermount3 protocol=([0-9]+\.[0-9]+) mountpoint=(.+)$"
)
SPECIAL_COUNTERS = [
    "readdirplus", "readlink", "getxattr", "listxattr", "statx", "lseek", "fsyncdir",
    "symlink", "link", "mknod", "setxattr", "removexattr", "fallocate", "copy_file_range",
]
STATS_PRINT_KEYS = SPECIAL_COUNTERS + [
    "opensBacking", "opensBackingWritable", "opensVirtual", "readsBacking", "readsVirtual",
    "metadataRequests", "releases", "deniedOpens", "registerFailures", "releaseFailures",
    "openHandles", "activeEntries", "activeHandles", "scopes", "scopesNegotiated",
    "kernelOpens", "reuses", "kernelCloses", "closeFailures", "adapterRegisterFailures",
    "adapterReleases", "fetches", "cacheHits", "fetchFailures", "writeThroughs",
    "writeThroughFailures", "metadataLoads", "metadataPersists", "invalidations",
    "permissionRefusals", "metadataRefusals",
]
PASSTHROUGH_STATS_KEYS = SPECIAL_COUNTERS + [
    "opensBacking", "opensBackingWritable", "opensVirtual", "readsBacking", "readsVirtual",
    "writeRequests", "userspaceWrites", "backingWriteRefusals", "metadataRequests",
    "releases", "deniedOpens", "registerFailures", "releaseFailures", "kernelOpens",
    "reuses", "kernelCloses", "closeFailures", "activeEntries", "activeHandles",
    "adapterRegisterFailures", "adapterReleases",
]
METRIC_LATENCY_COUNT = 64
METRIC_CHUNK_SIZE = 4096
METRIC_CHUNK = bytes(range(256)) * (METRIC_CHUNK_SIZE // 256)
METRIC_THROUGHPUT_BYTES = 1024 * 1024
METRIC_THROUGHPUT_COUNT = METRIC_THROUGHPUT_BYTES // METRIC_CHUNK_SIZE
KERNEL_BACKING_CHUNK_COUNT = BACKING_SIZE // METRIC_CHUNK_SIZE
METRIC_XATTR_NAME = b"user.metric"
METRIC_XATTR_VALUE = XATTR_VALUE1
METRIC_GETXATTR_BYTES = METRIC_LATENCY_COUNT * len(METRIC_XATTR_VALUE)
METRIC_QUANTILES = (
    ("minNs", 0, 1),
    ("p50Ns", 1, 2),
    ("p95Ns", 95, 100),
    ("p99Ns", 99, 100),
    ("maxNs", 1, 1),
)
KERNEL_WRITE_PATTERN_A = bytes(
    (index * 13 + 7) % 251 for index in range(METRIC_CHUNK_SIZE))
KERNEL_WRITE_PATTERN_B = bytes(
    (index * 11 + 5) % 251 for index in range(BACKING_SIZE))
CRED_OWNER_UID = 1000
CRED_OWNER_GID = 100
CRED_GROUP_UID = 2000
CRED_GROUP_GID = 100
CRED_OTHER_UID = 3001
CRED_OTHER_GID = 3001
CRED_WRITE_BYTES = b"credential owner write\n"
CRED_XATTR_NAME = b"user.cred"
CRED_XATTR_VALUE = b"cred-owner"
READY_TIMEOUT = 30.0
STOP_TIMEOUT = 30.0

LIBC = ctypes.CDLL(None, use_errno=True)


class SuiteFailure(Exception):
    pass


def require(condition, message):
    if not condition:
        raise SuiteFailure(message)


def parse_kv(line):
    fields = {}
    for token in line.split():
        if "=" in token:
            key, value = token.split("=", 1)
            fields[key] = value
    return fields


def read_text(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            return handle.read()
    except FileNotFoundError:
        return ""


def read_lines(path):
    return read_text(path).splitlines()


def read_bytes(path):
    with open(path, "rb") as handle:
        return handle.read()


def mountpoint_listed(mountpoint):
    try:
        with open("/proc/self/mountinfo", "r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                parts = line.split()
                if len(parts) > 4 and parts[4] == mountpoint:
                    return True
    except OSError:
        return True
    return False


def find_line(lines, prefix):
    for line in reversed(lines):
        if line.startswith(prefix):
            return line
    return None


def copy_report(report_path, report_out):
    if report_out and os.path.isfile(report_path):
        parent = os.path.dirname(report_out)
        if parent:
            os.makedirs(parent, exist_ok=True)
        shutil.copyfile(report_path, report_out)


def show_diagnostics(report_path, server_log):
    report = read_text(report_path)
    if report:
        print("--- server report ---", file=sys.stderr)
        print(report.rstrip("\n"), file=sys.stderr)
    log = read_text(server_log)
    if log:
        print("--- server log (tail) ---", file=sys.stderr)
        print("\n".join(log.splitlines()[-80:]), file=sys.stderr)


def percent_encode(component):
    safe = set(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
    out = []
    for byte in component.encode("utf-8"):
        if byte in safe:
            out.append(chr(byte))
        else:
            out.append(f"%{byte:02X}")
    return "".join(out)


def remote_path(state_root, uid, gid, components):
    parts = [percent_encode(component) for component in components]
    return os.path.join(state_root, "remote", str(uid), str(gid), *parts)


def cache_path(state_root, uid, gid, components):
    parts = [percent_encode(component) for component in components]
    return os.path.join(
        state_root, "cache", "users", str(uid), str(gid), *parts)


def backing_payload():
    return bytes((index * 7 + 3) % 251 for index in range(BACKING_SIZE))


def expect_oserror(action, expected, description):
    try:
        action()
    except OSError as error:
        require(error.errno == expected,
                f"{description}: expected errno {expected}, observed {error.errno} ({error})")
        return error.errno
    raise SuiteFailure(f"{description}: expected errno {expected}, operation succeeded")


def check_readdirplus_listing(path, expected, types, description):
    try:
        entries = sorted(os.scandir(path), key=lambda entry: entry.name)
    except OSError as error:
        raise SuiteFailure(f"scandir {description} ({path}): {error}")
    names = [entry.name for entry in entries]
    require(names == expected,
            f"scandir {description} ({path}): observed {names!r}, expected {expected!r}")
    for entry in entries:
        if entry.name == ".metadata.json":
            continue
        child = os.path.join(path, entry.name)
        try:
            st = entry.stat(follow_symlinks=False)
            lstat = os.lstat(child)
        except OSError as error:
            raise SuiteFailure(f"stat {description}/{entry.name}: {error}")
        require(st.st_ino == lstat.st_ino and st.st_mode == lstat.st_mode and
                st.st_size == lstat.st_size and st.st_uid == lstat.st_uid and
                st.st_gid == lstat.st_gid,
                f"readdirplus stat mismatch {child}: entry.stat={st} lstat={lstat}")
        expected_type = types.get(entry.name)
        if expected_type is not None:
            require(stat.S_IFMT(st.st_mode) == expected_type,
                    f"{child}: mode type {stat.S_IFMT(st.st_mode):#x} != {expected_type:#x}")
            if expected_type == stat.S_IFDIR:
                require(entry.is_dir(follow_symlinks=False),
                        f"{entry.path}: dir entry is_dir(follow_symlinks=False) is false")
            elif expected_type == stat.S_IFREG:
                require(entry.is_file(follow_symlinks=False),
                        f"{entry.path}: file entry is_file(follow_symlinks=False) is false")


def read_fd_all(fd):
    chunks = []
    while True:
        chunk = os.read(fd, 65536)
        if not chunk:
            break
        chunks.append(chunk)
    return b"".join(chunks)


def write_fd_all(fd, data):
    written = 0
    while written < len(data):
        count = os.write(fd, data[written:])
        require(count > 0, f"write to fd {fd} returned {count}")
        written += count


def make_file(path, data, mode=0o644):
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_TRUNC, mode)
    try:
        write_fd_all(fd, data)
    finally:
        os.close(fd)


def read_path(path):
    with open(path, "rb") as handle:
        return handle.read()


def fsync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def statx_call(path, flags=0):
    if not hasattr(LIBC, "statx"):
        raise SuiteFailure("libc.statx is unavailable")
    LIBC.statx.argtypes = [
        ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_uint, ctypes.c_void_p,
    ]
    LIBC.statx.restype = ctypes.c_int
    buf = ctypes.create_string_buffer(256)
    request_mask = STATX_BASIC_STATS | STATX_BTIME | STATX_MNT_ID
    ctypes.set_errno(0)
    rc = LIBC.statx(AT_FDCWD, os.fsencode(path), flags, request_mask, buf)
    if rc != 0:
        return (-1, ctypes.get_errno(), None)
    raw = buf.raw
    mask, blksize, _attributes = struct.unpack_from("<IIQ", raw, 0)
    nlink, uid, gid = struct.unpack_from("<III", raw, 16)
    mode = struct.unpack_from("<H", raw, 28)[0]
    ino = struct.unpack_from("<Q", raw, 32)[0]
    size = struct.unpack_from("<Q", raw, 40)[0]
    return (0, 0, {
        "mask": mask,
        "blksize": blksize,
        "nlink": nlink,
        "uid": uid,
        "gid": gid,
        "mode": mode,
        "ino": ino,
        "size": size,
    })


def fallocate_call(fd, mode, offset, length):
    if not hasattr(LIBC, "fallocate"):
        raise SuiteFailure("libc.fallocate is unavailable")
    LIBC.fallocate.argtypes = [
        ctypes.c_int, ctypes.c_int, ctypes.c_longlong, ctypes.c_longlong,
    ]
    LIBC.fallocate.restype = ctypes.c_int
    ctypes.set_errno(0)
    rc = LIBC.fallocate(fd, mode, offset, length)
    if rc != 0:
        return ctypes.get_errno()
    return 0


def copy_file_range_call(fd_in, offset_in, fd_out, offset_out, length, flags=0):
    if not hasattr(LIBC, "copy_file_range"):
        raise SuiteFailure("libc.copy_file_range is unavailable")
    LIBC.copy_file_range.argtypes = [
        ctypes.c_int,
        ctypes.POINTER(ctypes.c_longlong),
        ctypes.c_int,
        ctypes.POINTER(ctypes.c_longlong),
        ctypes.c_size_t,
        ctypes.c_uint,
    ]
    LIBC.copy_file_range.restype = ctypes.c_ssize_t
    in_off = ctypes.c_longlong(offset_in)
    out_off = ctypes.c_longlong(offset_out)
    ctypes.set_errno(0)
    rc = LIBC.copy_file_range(
        fd_in, ctypes.byref(in_off), fd_out, ctypes.byref(out_off), length, flags)
    if rc < 0:
        return (-1, ctypes.get_errno())
    return (rc, 0)


LIBC.setxattr.argtypes = [
    ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_int,
]
LIBC.setxattr.restype = ctypes.c_int
LIBC.getxattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t]
LIBC.getxattr.restype = ctypes.c_ssize_t
LIBC.listxattr.argtypes = [ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t]
LIBC.listxattr.restype = ctypes.c_ssize_t
LIBC.removexattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
LIBC.removexattr.restype = ctypes.c_int


def setxattr_call(path, name, value, flags=0):
    ctypes.set_errno(0)
    rc = LIBC.setxattr(os.fsencode(path), name, value, len(value), flags)
    if rc != 0:
        return ctypes.get_errno()
    return 0


def getxattr_call(path, name, size):
    buf = ctypes.create_string_buffer(size) if size > 0 else None
    ctypes.set_errno(0)
    rc = LIBC.getxattr(os.fsencode(path), name, buf, size)
    if rc < 0:
        return (-1, ctypes.get_errno(), b"")
    if size == 0:
        return (rc, 0, b"")
    return (rc, 0, buf.raw[:rc])


def listxattr_call(path, size):
    buf = ctypes.create_string_buffer(size) if size > 0 else None
    ctypes.set_errno(0)
    rc = LIBC.listxattr(os.fsencode(path), buf, size)
    if rc < 0:
        return (-1, ctypes.get_errno(), b"")
    if size == 0:
        return (rc, 0, b"")
    return (rc, 0, buf.raw[:rc])


def removexattr_call(path, name):
    ctypes.set_errno(0)
    rc = LIBC.removexattr(os.fsencode(path), name)
    if rc != 0:
        return ctypes.get_errno()
    return 0


def parse_xattr_names(payload):
    return [part.decode("utf-8") for part in payload.split(b"\x00") if part]


def wait_for_ready(proc, report_path, server_log):
    deadline = time.monotonic() + READY_TIMEOUT
    while time.monotonic() < deadline:
        lines = read_lines(report_path)
        for line in lines:
            if line.startswith("BLOCKED "):
                raise SuiteFailure(f"server reported blocker before READY: {line}")
            if line.startswith("ERROR "):
                raise SuiteFailure(f"server reported error before READY: {line}")
            if line.startswith("READY "):
                return line
        rc = proc.poll()
        if rc is not None:
            raise SuiteFailure(f"server exited with {rc} before reporting READY")
        time.sleep(0.05)
    raise SuiteFailure(f"server did not report READY within {READY_TIMEOUT:.0f}s")


def validate_ready(ready_line, mountpoint, proc_pid):
    fields = parse_kv(ready_line)
    require(fields.get("mountTool") == "fusermount3",
            f"READY mountTool={fields.get('mountTool')!r} (expected fusermount3)")
    version = fields.get("mountToolVersion", "")
    require(re.fullmatch(r"[0-9]+(\.[0-9]+)+", version) is not None,
            f"READY mountToolVersion={version!r} is not dotted-numeric")
    protocol = fields.get("protocol", "")
    require(re.fullmatch(r"7\.[0-9]+", protocol) is not None,
            f"READY protocol={protocol!r} is not 7.x")
    flags = fields.get("flags", "")
    require(re.fullmatch(r"[0-9]+", flags) is not None,
            f"READY flags={flags!r} is not numeric")
    require((int(flags) & 8192) != 0,
            f"READY flags={flags} does not carry FUSE_DO_READDIRPLUS bit 8192")
    flags2 = fields.get("flags2", "")
    require(re.fullmatch(r"[0-9]+", flags2) is not None,
            f"READY flags2={flags2!r} is not numeric")
    require((int(flags2) & 32) != 0,
            f"READY flags2={flags2} does not carry FUSE_PASSTHROUGH bit 32")
    require(fields.get("maxStackDepth") == "1",
            f"READY maxStackDepth={fields.get('maxStackDepth')!r} (expected 1)")
    require(fields.get("passthrough") == "negotiated",
            f"READY passthrough={fields.get('passthrough')!r} (expected negotiated)")
    require(fields.get("mode") == "writable",
            f"READY mode={fields.get('mode')!r} (expected writable)")
    require(fields.get("pump") == "leanin-iosource",
            f"READY pump={fields.get('pump')!r} (expected leanin-iosource)")
    require(fields.get("mountpoint") == mountpoint,
            f"READY mountpoint={fields.get('mountpoint')!r} != {mountpoint!r}")
    pid = fields.get("pid", "")
    require(re.fullmatch(r"[0-9]+", pid) is not None,
            f"READY pid={pid!r} is not numeric")
    require(int(pid) == proc_pid,
            f"READY pid={pid} does not match server process pid {proc_pid}")
    return fields


def validate_done(done_line, ready_fields, mountpoint):
    fields = parse_kv(done_line)
    require(fields.get("status") == "ok",
            f"DONE status={fields.get('status')!r} (expected ok)")
    require(fields.get("cleanUnmount") == "ok",
            f"DONE cleanUnmount={fields.get('cleanUnmount')!r} (expected ok)")
    require(fields.get("mountTool") == "fusermount3",
            f"DONE mountTool={fields.get('mountTool')!r} (expected fusermount3)")
    require(fields.get("mountToolVersion") == ready_fields.get("mountToolVersion"),
            f"DONE mountToolVersion={fields.get('mountToolVersion')!r} != READY "
            f"{ready_fields.get('mountToolVersion')!r}")
    require(fields.get("protocol") == ready_fields.get("protocol"),
            f"DONE protocol={fields.get('protocol')!r} != READY {ready_fields.get('protocol')!r}")
    require(fields.get("mountpoint") == mountpoint,
            f"DONE mountpoint={fields.get('mountpoint')!r} != {mountpoint!r}")
    return fields


def validate_report_lines(lines, ready_fields, mountpoint, branch):
    ready_lines = [line for line in lines if line.startswith("READY ")]
    stats_lines = [line for line in lines if line.startswith("STATS ")]
    done_lines = [line for line in lines if line.startswith("DONE ")]
    blocked_lines = [line for line in lines if line.startswith("BLOCKED ")]
    error_lines = [line for line in lines if line.startswith("ERROR ")]
    detail_lines = [line for line in lines if line.startswith("ERROR-DETAIL ")]
    require(len(ready_lines) == 1, f"report has {len(ready_lines)} READY lines (expected 1)")
    require(len(stats_lines) == 1, f"report has {len(stats_lines)} STATS lines (expected 1)")
    require(len(done_lines) == 1, f"report has {len(done_lines)} DONE lines (expected 1)")
    require(not error_lines, f"report contains ERROR line: {error_lines[0] if error_lines else ''}")
    require(not detail_lines,
            f"report contains ERROR-DETAIL line: {detail_lines[0] if detail_lines else ''}")
    ready_fields_report = parse_kv(ready_lines[0])
    require(ready_fields_report.get("protocol") == ready_fields["protocol"],
            "report READY protocol differs from relayed READY")
    require(ready_fields_report.get("mountpoint") == mountpoint,
            "report READY mountpoint differs from relayed READY")
    if branch == "blocked":
        require(len(blocked_lines) == 1,
                f"report has {len(blocked_lines)} BLOCKED lines (expected 1)")
        match = BLOCKED_BACKING_RE.fullmatch(blocked_lines[0])
        require(match is not None,
                f"BLOCKED line does not match exact expected shape: {blocked_lines[0]!r}")
        require(match.group(1) == ready_fields["protocol"],
                f"BLOCKED protocol {match.group(1)!r} != READY protocol "
                f"{ready_fields['protocol']!r}")
        require(match.group(2) == mountpoint,
                f"BLOCKED mountpoint {match.group(2)!r} != READY mountpoint {mountpoint!r}")
    elif branch == "privileged":
        require(len(blocked_lines) == 0,
                f"privileged report contains {len(blocked_lines)} BLOCKED lines (expected 0)")
    else:
        raise SuiteFailure(f"unknown backing branch {branch!r}")
    return blocked_lines


def validate_stats(stats_line, branch):
    fields = parse_kv(stats_line)
    for key in STATS_PRINT_KEYS:
        value = fields.get(key, "")
        require(re.fullmatch(r"[0-9]+", value) is not None,
                f"STATS {key}={value!r} is not numeric")
    for key in SPECIAL_COUNTERS:
        require(int(fields[key]) >= 1,
                f"STATS {key}={fields[key]} (expected >= 1)")
    require(int(fields["opensVirtual"]) >= 1,
            f"STATS opensVirtual={fields['opensVirtual']} (expected >= 1)")
    require(int(fields["readsVirtual"]) >= 1,
            f"STATS readsVirtual={fields['readsVirtual']} (expected >= 1)")
    require(int(fields["releases"]) >= 1,
            f"STATS releases={fields['releases']} (expected >= 1)")
    require(int(fields["metadataRequests"]) >= 1,
            f"STATS metadataRequests={fields['metadataRequests']} (expected >= 1)")
    require(int(fields["deniedOpens"]) >= 1,
            f"STATS deniedOpens={fields['deniedOpens']} (expected >= 1)")
    require(int(fields["writeThroughs"]) >= 1,
            f"STATS writeThroughs={fields['writeThroughs']} (expected >= 1)")
    require(int(fields["permissionRefusals"]) >= 1,
            f"STATS permissionRefusals={fields['permissionRefusals']} (expected >= 1)")
    require(int(fields["fetches"]) >= 1,
            f"STATS fetches={fields['fetches']} (expected >= 1)")
    for key in ("openHandles", "activeEntries", "activeHandles", "releaseFailures",
                "closeFailures", "writeThroughFailures", "fetchFailures", "readsBacking",
                "opensBackingWritable"):
        require(fields[key] == "0",
                f"STATS {key}={fields[key]} (expected 0)")
    if branch == "blocked":
        require(fields["registerFailures"] == "1",
                f"STATS registerFailures={fields['registerFailures']} (expected 1)")
        require(fields["opensBacking"] == "0",
                f"STATS opensBacking={fields['opensBacking']} (expected 0 on blocked host)")
        require(fields["kernelOpens"] == "0",
                f"STATS kernelOpens={fields['kernelOpens']} (expected 0 on blocked host)")
        require(fields["kernelCloses"] == "0",
                f"STATS kernelCloses={fields['kernelCloses']} (expected 0 on blocked host)")
        require(fields["adapterRegisterFailures"] == "1",
                f"STATS adapterRegisterFailures={fields['adapterRegisterFailures']} "
                "(expected 1 on blocked host)")
    elif branch == "privileged":
        require(fields["registerFailures"] == "0",
                f"STATS registerFailures={fields['registerFailures']} (expected 0)")
        require(int(fields["opensBacking"]) >= 1,
                f"STATS opensBacking={fields['opensBacking']} (expected >= 1)")
        require(int(fields["kernelOpens"]) >= 1,
                f"STATS kernelOpens={fields['kernelOpens']} (expected >= 1)")
        require(fields["kernelCloses"] == fields["kernelOpens"],
                f"STATS kernelCloses={fields['kernelCloses']} != kernelOpens="
                f"{fields['kernelOpens']}")
        require(fields["adapterRegisterFailures"] == "0",
                f"STATS adapterRegisterFailures={fields['adapterRegisterFailures']} "
                "(expected 0)")
    else:
        raise SuiteFailure(f"unknown backing branch {branch!r}")
    return fields


class MountedServer:
    def __init__(self, args, label, workdir, report_out, mode="projection"):
        self.args = args
        self.label = label
        self.workdir = os.path.abspath(workdir)
        self.report_out = report_out
        self.mode = mode
        self.uid = os.getuid()
        self.gid = os.getgid()
        self.mountpoint = os.path.join(self.workdir, "mnt")
        self.state_root = os.path.join(self.workdir, "state")
        self.cache_root = os.path.join(self.state_root, "cache")
        self.backing_path = os.path.join(self.workdir, "backing.txt")
        self.report_path = os.path.join(self.workdir, "report")
        self.server_log = os.path.join(self.workdir, "server.log")
        self.proc = None
        self.log_handle = None
        self.ready_fields = None

    def prepare(self):
        os.makedirs(self.workdir, exist_ok=True)
        os.makedirs(self.mountpoint, exist_ok=True)
        if self.mode == "projection":
            os.makedirs(self.cache_root, exist_ok=True)
            remote_scope = os.path.join(self.state_root, "remote", str(self.uid), str(self.gid))
            os.makedirs(remote_scope, exist_ok=True)
            os.makedirs(
                os.path.join(self.state_root, "metadata", str(self.uid), str(self.gid)),
                exist_ok=True)
        else:
            with open(self.backing_path, "wb") as handle:
                handle.write(backing_payload())
        for stale in [self.report_path, self.server_log]:
            if os.path.exists(stale):
                os.unlink(stale)
        if self.mode == "projection":
            self.seed_backing()

    def seed_backing(self):
        target = remote_path(self.state_root, self.uid, self.gid, BACKING_COMPONENTS)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "wb") as handle:
            handle.write(backing_payload())

    def backing_remote_path(self):
        return remote_path(self.state_root, self.uid, self.gid, BACKING_COMPONENTS)

    def backing_cache_path(self):
        return cache_path(self.state_root, self.uid, self.gid, BACKING_COMPONENTS)

    def start(self):
        require(os.path.exists("/dev/fuse"), "/dev/fuse is missing; a FUSE device is required")
        require(os.path.isfile(self.args.server) and os.access(self.args.server, os.X_OK),
                f"server executable is missing or not executable: {self.args.server}")
        if self.args.lib_dir:
            for entry in self.args.lib_dir.split(":"):
                require(os.path.isdir(entry), f"lib directory is missing: {entry}")
        if self.args.loader:
            require(os.path.isfile(self.args.loader),
                    f"dynamic loader is missing: {self.args.loader}")
            require(bool(self.args.lib_dir),
                    "--lib-dir is required when --loader is supplied")
        env = os.environ.copy()
        if self.args.lib_dir and not self.args.loader:
            existing = env.get("LD_LIBRARY_PATH", "")
            env["LD_LIBRARY_PATH"] = self.args.lib_dir + (":" + existing if existing else "")
        if self.mode == "passthrough":
            server_args = [
                self.args.server, "passthrough", self.mountpoint, self.backing_path,
                self.report_path,
            ]
        else:
            server_args = [
                self.args.server, "projection", self.mountpoint, self.state_root,
                self.report_path,
            ]
        if self.args.loader:
            command = [self.args.loader, "--library-path", self.args.lib_dir] + server_args
        else:
            command = server_args
        self.log_handle = open(self.server_log, "wb")
        self.proc = subprocess.Popen(
            command, stdout=self.log_handle, stderr=subprocess.STDOUT, env=env)
        ready_line = wait_for_ready(self.proc, self.report_path, self.server_log)
        self.ready_fields = validate_ready(ready_line, self.mountpoint, self.proc.pid)
        fields = self.ready_fields
        print(
            f"ok {self.label}: READY mountTool={fields['mountTool']} "
            f"mountToolVersion={fields['mountToolVersion']} "
            f"protocol={fields['protocol']} flags={fields['flags']} "
            f"flags2={fields['flags2']} maxStackDepth={fields['maxStackDepth']} "
            f"passthrough={fields['passthrough']} mode={fields['mode']} "
            f"pump={fields['pump']} mountpoint={self.mountpoint}"
        )

    def stop_and_report(self, branch, stats_validator, stats_keys=STATS_PRINT_KEYS):
        require(self.proc.poll() is None,
                f"server exited with {self.proc.returncode} before SIGTERM")
        self.proc.send_signal(signal.SIGTERM)
        try:
            rc = self.proc.wait(timeout=STOP_TIMEOUT)
        except subprocess.TimeoutExpired:
            raise SuiteFailure(f"server did not exit within {STOP_TIMEOUT:.0f}s after SIGTERM")
        require(rc == 0, f"server exited {rc} after SIGTERM (expected 0)")
        report_lines = read_lines(self.report_path)
        stats_line = find_line(report_lines, "STATS ")
        require(stats_line is not None, "server did not report a STATS line")
        stats_fields = stats_validator(stats_line, branch)
        validate_report_lines(report_lines, self.ready_fields, self.mountpoint, branch)
        print(
            f"ok {self.label}: STATS "
            + " ".join(f"{key}={stats_fields[key]}" for key in stats_keys)
        )
        done_line = find_line(report_lines, "DONE ")
        require(done_line is not None, "server did not report a DONE line")
        done_fields = validate_done(done_line, self.ready_fields, self.mountpoint)
        print(
            f"ok {self.label}: DONE status={done_fields['status']} "
            f"cleanUnmount={done_fields['cleanUnmount']} mountTool={done_fields['mountTool']} "
            f"mountToolVersion={done_fields['mountToolVersion']} "
            f"protocol={done_fields['protocol']} mountpoint={self.mountpoint}"
        )
        require(not mountpoint_listed(self.mountpoint),
                f"mountpoint {self.mountpoint} is still listed in /proc/self/mountinfo")
        print(f"ok {self.label}: clean-unmount mountpoint={self.mountpoint} gone=1")

    def cleanup(self):
        if self.proc is not None and self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        if self.log_handle is not None:
            self.log_handle.close()
        if os.path.isdir(self.mountpoint) and mountpoint_listed(self.mountpoint):
            fusermount = shutil.which("fusermount3")
            if fusermount:
                subprocess.run([fusermount, "-u", "-z", "--", self.mountpoint],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        copy_report(self.report_path, self.report_out)

    def __enter__(self):
        self.prepare()
        self.start()
        return self

    def __exit__(self, exc_type, exc, traceback):
        self.cleanup()
        return False


def check_fixture(mnt):
    check_readdirplus_listing(mnt, ROOT_LISTING, ROOT_ENTRY_TYPES, "root")
    check_readdirplus_listing(os.path.join(mnt, "ext"), EXT_LISTING, EXT_ENTRY_TYPES, "ext")
    check_readdirplus_listing(os.path.join(mnt, "data"), DATA_LISTING, DATA_ENTRY_TYPES, "data")
    check_readdirplus_listing(os.path.join(mnt, "cred"), CRED_LISTING, CRED_ENTRY_TYPES, "cred")
    check_readdirplus_listing(os.path.join(mnt, "cred", "dir"), CRED_DIR_LISTING, {}, "cred/dir")
    check_readdirplus_listing(
        os.path.join(mnt, "ext", "dir-0555"), DIR0555_LISTING, {}, "ext/dir-0555")


def check_passthrough_fixture(mnt):
    check_readdirplus_listing(
        mnt, PASSTHROUGH_ROOT_LISTING, PASSTHROUGH_ROOT_ENTRY_TYPES, "root")
    check_readdirplus_listing(os.path.join(mnt, "ext"), EXT_LISTING, EXT_ENTRY_TYPES, "ext")
    check_readdirplus_listing(os.path.join(mnt, "cred"), CRED_LISTING, CRED_ENTRY_TYPES, "cred")
    check_readdirplus_listing(os.path.join(mnt, "cred", "dir"), CRED_DIR_LISTING, {}, "cred/dir")
    check_readdirplus_listing(
        os.path.join(mnt, "ext", "dir-0555"), DIR0555_LISTING, {}, "ext/dir-0555")
    check_readdirplus_listing(os.path.join(mnt, "sub"), SUB_LISTING, {}, "sub")


def read_passthrough_fixture_checks(mnt, label):
    check_passthrough_fixture(mnt)
    for path in ["/", "/ext", "/cred", "/sub"]:
        print(f"ok {label}: readdirplus path={path} exact=1 attrs=exact")
    mutable = os.path.join(mnt, "ext", "mutable.txt")
    readonly = os.path.join(mnt, "ext", "readonly.txt")
    perm = os.path.join(mnt, "ext", "perm-0444.txt")
    deny = os.path.join(mnt, "ext", "deny.txt")
    backing = os.path.join(mnt, "backing.txt")
    owned = os.path.join(mnt, "cred", "owned.txt")
    policy = os.path.join(mnt, "cred", "policy.txt")
    require(read_path(mutable) == EXT_MUTABLE_INITIAL,
            f"ext/mutable.txt bytes differ from {EXT_MUTABLE_INITIAL!r}")
    print(f"ok {label}: fixture path=ext/mutable.txt bytes={len(EXT_MUTABLE_INITIAL)} exact=1")
    require(read_path(readonly) == EXT_READONLY_BYTES,
            f"ext/readonly.txt bytes differ from {EXT_READONLY_BYTES!r}")
    print(f"ok {label}: fixture path=ext/readonly.txt bytes={len(EXT_READONLY_BYTES)} exact=1")
    require(read_path(perm) == EXT_PERM0444_BYTES,
            f"ext/perm-0444.txt bytes differ from {EXT_PERM0444_BYTES!r}")
    print(f"ok {label}: fixture path=ext/perm-0444.txt bytes={len(EXT_PERM0444_BYTES)} exact=1")
    deny_stat = os.lstat(deny)
    require(deny_stat.st_size == len(EXT_DENY_BYTES) and
            stat.S_IMODE(deny_stat.st_mode) == 0o666 and
            stat.S_IFMT(deny_stat.st_mode) == stat.S_IFREG,
            f"ext/deny.txt metadata mismatch: size={deny_stat.st_size} "
            f"mode={oct(deny_stat.st_mode)}")
    print(f"ok {label}: fixture path=ext/deny.txt size={len(EXT_DENY_BYTES)} mode=438 "
          "policy=deny-perm")
    backing_stat = os.lstat(backing)
    require(backing_stat.st_size == BACKING_SIZE and
            stat.S_IMODE(backing_stat.st_mode) == 0o666 and
            stat.S_IFMT(backing_stat.st_mode) == stat.S_IFREG,
            f"backing.txt metadata mismatch: size={backing_stat.st_size} "
            f"mode={oct(backing_stat.st_mode)}")
    print(f"ok {label}: fixture path=backing.txt size={BACKING_SIZE} mode=438")
    require(read_path(owned) == CRED_OWNED_BYTES,
            f"cred/owned.txt bytes differ from {CRED_OWNED_BYTES!r}")
    owned_stat = os.lstat(owned)
    require(stat.S_IMODE(owned_stat.st_mode) == 0o644,
            f"cred/owned.txt mode mismatch: {oct(owned_stat.st_mode)}")
    print(f"ok {label}: fixture path=cred/owned.txt bytes={len(CRED_OWNED_BYTES)} mode=420")
    policy_stat = os.lstat(policy)
    require(policy_stat.st_size == len(CRED_POLICY_BYTES) and
            stat.S_IMODE(policy_stat.st_mode) == 0o666,
            f"cred/policy.txt metadata mismatch: size={policy_stat.st_size} "
            f"mode={oct(policy_stat.st_mode)}")
    print(f"ok {label}: fixture path=cred/policy.txt size={len(CRED_POLICY_BYTES)} mode=438 "
          "policy=deny-perm")
    cred_dir_stat = os.lstat(os.path.join(mnt, "cred"))
    cred_sub_stat = os.lstat(os.path.join(mnt, "cred", "dir"))
    require(stat.S_IMODE(cred_dir_stat.st_mode) == 0o755 and
            stat.S_IMODE(cred_sub_stat.st_mode) == 0o755,
            "cred directory mode mismatch")


def read_fixture_checks(mnt, label):
    check_fixture(mnt)
    for path in ["/", "/ext", "/data", "/cred"]:
        print(f"ok {label}: readdirplus path={path} exact=1 attrs=exact")
    mutable = os.path.join(mnt, "ext", "mutable.txt")
    readonly = os.path.join(mnt, "ext", "readonly.txt")
    perm = os.path.join(mnt, "ext", "perm-0444.txt")
    deny = os.path.join(mnt, "ext", "deny.txt")
    backing = os.path.join(mnt, "data", "backing.bin")
    owned = os.path.join(mnt, "cred", "owned.txt")
    policy = os.path.join(mnt, "cred", "policy.txt")
    require(read_path(mutable) == EXT_MUTABLE_INITIAL,
            f"ext/mutable.txt bytes differ from {EXT_MUTABLE_INITIAL!r}")
    print(f"ok {label}: fixture path=ext/mutable.txt bytes={len(EXT_MUTABLE_INITIAL)} exact=1")
    require(read_path(readonly) == EXT_READONLY_BYTES,
            f"ext/readonly.txt bytes differ from {EXT_READONLY_BYTES!r}")
    print(f"ok {label}: fixture path=ext/readonly.txt bytes={len(EXT_READONLY_BYTES)} exact=1")
    require(read_path(perm) == EXT_PERM0444_BYTES,
            f"ext/perm-0444.txt bytes differ from {EXT_PERM0444_BYTES!r}")
    print(f"ok {label}: fixture path=ext/perm-0444.txt bytes={len(EXT_PERM0444_BYTES)} exact=1")
    deny_stat = os.lstat(deny)
    require(deny_stat.st_size == len(EXT_DENY_BYTES) and
            stat.S_IMODE(deny_stat.st_mode) == 0o666 and
            stat.S_IFMT(deny_stat.st_mode) == stat.S_IFREG,
            f"ext/deny.txt metadata mismatch: size={deny_stat.st_size} "
            f"mode={oct(deny_stat.st_mode)}")
    print(f"ok {label}: fixture path=ext/deny.txt size={len(EXT_DENY_BYTES)} mode=438 "
          "policy=deny-perm")
    backing_stat = os.lstat(backing)
    require(backing_stat.st_size == BACKING_SIZE and
            stat.S_IMODE(backing_stat.st_mode) == 0o666 and
            stat.S_IFMT(backing_stat.st_mode) == stat.S_IFREG,
            f"data/backing.bin metadata mismatch: size={backing_stat.st_size} "
            f"mode={oct(backing_stat.st_mode)}")
    print(f"ok {label}: fixture path=data/backing.bin size={BACKING_SIZE} mode=438")
    require(read_path(owned) == CRED_OWNED_BYTES,
            f"cred/owned.txt bytes differ from {CRED_OWNED_BYTES!r}")
    owned_stat = os.lstat(owned)
    require(stat.S_IMODE(owned_stat.st_mode) == 0o644,
            f"cred/owned.txt mode mismatch: {oct(owned_stat.st_mode)}")
    print(f"ok {label}: fixture path=cred/owned.txt bytes={len(CRED_OWNED_BYTES)} mode=420")
    policy_stat = os.lstat(policy)
    require(policy_stat.st_size == len(CRED_POLICY_BYTES) and
            stat.S_IMODE(policy_stat.st_mode) == 0o666,
            f"cred/policy.txt metadata mismatch: size={policy_stat.st_size} "
            f"mode={oct(policy_stat.st_mode)}")
    print(f"ok {label}: fixture path=cred/policy.txt size={len(CRED_POLICY_BYTES)} mode=438 "
          "policy=deny-perm")
    cred_dir_stat = os.lstat(os.path.join(mnt, "cred"))
    cred_sub_stat = os.lstat(os.path.join(mnt, "cred", "dir"))
    require(stat.S_IMODE(cred_dir_stat.st_mode) == 0o755 and
            stat.S_IMODE(cred_sub_stat.st_mode) == 0o755,
            "cred directory mode mismatch")


def check_statx_normal(mnt, label):
    path = os.path.join(mnt, "ext", "mutable.txt")
    rc, err, observed = statx_call(path)
    require(rc == 0, f"statx({path}) failed: errno {err}")
    expected = os.stat(path)
    require((observed["mask"] & STATX_BASIC_STATS) == STATX_BASIC_STATS,
            f"statx({path}) mask {observed['mask']:#x} does not cover basic stats")
    require(observed["blksize"] == 4096 and observed["blksize"] == expected.st_blksize,
            f"statx({path}).blksize={observed['blksize']} expected 4096")
    require(observed["ino"] == expected.st_ino,
            f"statx({path}).ino={observed['ino']} != os.stat ino={expected.st_ino}")
    require(observed["size"] == expected.st_size and observed["size"] == len(EXT_MUTABLE_INITIAL),
            f"statx({path}).size={observed['size']} expected {len(EXT_MUTABLE_INITIAL)}")
    require(observed["nlink"] == expected.st_nlink and observed["nlink"] == 1,
            f"statx({path}).nlink={observed['nlink']} != {expected.st_nlink}")
    require(observed["uid"] == expected.st_uid and observed["gid"] == expected.st_gid,
            f"statx({path}) uid/gid {observed['uid']}/{observed['gid']} != "
            f"{expected.st_uid}/{expected.st_gid}")
    require(stat.S_IFMT(observed["mode"]) == stat.S_IFREG,
            f"statx({path}) mode type {stat.S_IFMT(observed['mode']):#x} != S_IFREG")
    print(f"ok {label}: statx path=ext/mutable.txt mask=0x7ff blksize=4096 type=S_IFREG "
          "attrs=exact")
    cred = os.path.join(mnt, "cred", "owned.txt")
    rc, err, observed = statx_call(cred)
    require(rc == 0, f"statx({cred}) failed: errno {err}")
    expected = os.stat(cred)
    require(observed["uid"] == expected.st_uid and
            observed["gid"] == expected.st_gid and
            observed["ino"] == expected.st_ino and observed["size"] == expected.st_size,
            f"statx({cred}) attrs mismatch: {observed} vs {expected}")
    print(f"ok {label}: statx path=cred/owned.txt attrs=exact")
    missing = os.path.join(mnt, "ext", "xe-missing")
    rc, err, _ = statx_call(missing)
    require(rc == -1 and err == errno.ENOENT,
            f"statx({missing}) expected ENOENT (2), observed rc={rc} errno={err}")
    print(f"ok {label}: statx path=ext/xe-missing errno=2")


def check_backing_open(session, label):
    mnt = session.mountpoint
    path = os.path.join(mnt, "data", "backing.bin")
    payload = backing_payload()
    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError as error:
        if error.errno != errno.EPERM:
            raise SuiteFailure(
                f"backing read open failed with unexpected errno {error.errno}: {error}")
        lines = read_lines(session.report_path)
        blocked = [line for line in lines if line.startswith("BLOCKED ")]
        require(len(blocked) == 1,
                f"blocked backing open report has {len(blocked)} BLOCKED lines (expected 1)")
        match = BLOCKED_BACKING_RE.fullmatch(blocked[0])
        require(match is not None,
                f"blocker line does not match exact expected shape: {blocked[0]!r}")
        ready = session.ready_fields
        require(match.group(1) == ready["protocol"],
                f"backing-open BLOCKED protocol {match.group(1)!r} != READY "
                f"{ready['protocol']!r}")
        require(match.group(2) == mnt,
                f"backing-open BLOCKED mountpoint {match.group(2)!r} != READY {mnt!r}")
        error_lines = [line for line in lines if line.startswith("ERROR ")]
        detail_lines = [line for line in lines if line.startswith("ERROR-DETAIL ")]
        require(not error_lines and not detail_lines,
                "blocked backing open report contains ERROR or ERROR-DETAIL lines")
        remote = session.backing_remote_path()
        cache = session.backing_cache_path()
        require(read_bytes(remote) == payload,
                "seeded backing remote record bytes differ from deterministic payload")
        require(os.path.isfile(cache) and read_bytes(cache) == payload,
                "backing cache file is missing or differs from deterministic payload")
        print(f"ok {label}: backing-read-open path=data/backing.bin mode=blocked errno=1 "
              "blocked-lines=1 cache=exact remote=exact")
        print(f"ok {label}: blocker phase=backing-open errno=1 "
              "detail=registering backing file for logical id 1 failed: errno 1 "
              f"mountTool=fusermount3 protocol={ready['protocol']} mountpoint={mnt} "
              "blocked-lines=1")
        return "blocked"
    try:
        data = read_fd_all(fd)
    finally:
        os.close(fd)
    require(data == payload,
            f"privileged backing read returned {len(data)} bytes differing from "
            f"{len(payload)} deterministic bytes")
    lines = read_lines(session.report_path)
    blocked = [line for line in lines if line.startswith("BLOCKED ")]
    require(not blocked, "privileged backing open report contains a BLOCKED line")
    remote = session.backing_remote_path()
    cache = session.backing_cache_path()
    require(read_bytes(remote) == payload,
            "seeded backing remote record bytes differ from deterministic payload")
    require(os.path.isfile(cache) and read_bytes(cache) == payload,
            "backing cache file is missing or differs from deterministic payload")
    print(f"ok {label}: backing-read-open path=data/backing.bin mode=privileged "
          f"bytes={len(payload)} exact=1 blocked-lines=0 cache=exact remote=exact")
    return "privileged"


def check_backing_write_open(session, label):
    mnt = session.mountpoint
    host_backing = session.backing_path
    initial = backing_payload()
    require(read_bytes(host_backing) == initial,
            "seeded host backing file bytes differ from deterministic payload")
    backing_mount = os.path.join(mnt, "backing.txt")
    mode = "blocked"
    try:
        fd = os.open(backing_mount, os.O_RDWR)
    except OSError as error:
        if error.errno != errno.EPERM:
            raise SuiteFailure(
                f"backing write-open failed with unexpected errno {error.errno}: {error}")
    else:
        mode = "privileged"
        try:
            require(os.lseek(fd, 0, os.SEEK_SET) == 0,
                    "privileged backing write-open lseek to 0 failed")
            write_fd_all(fd, BACKING_WRITE_PATCH)
            os.fsync(fd)
            expected = BACKING_WRITE_PATCH + initial[len(BACKING_WRITE_PATCH):]
            require(read_bytes(host_backing) == expected,
                    "host backing bytes after kernel passthrough write differ from expected")
            require(read_bytes(backing_mount) == expected,
                    "mounted backing.txt bytes differ from kernel-written host backing file")
            lines = read_lines(session.report_path)
            blocked = [line for line in lines if line.startswith("BLOCKED ")]
            require(not blocked,
                    "privileged passthrough session emitted a BLOCKED line")
            print(f"ok {label}: backing-write-open path=backing.txt mode=privileged "
                  f"patch={len(BACKING_WRITE_PATCH)} host-exact=1 mounted-exact=1")
        finally:
            os.close(fd)
    if mode == "blocked":
        require(read_bytes(host_backing) == initial,
                "host backing file bytes changed during blocked backing write-open")
        lines = read_lines(session.report_path)
        blocked = [line for line in lines if line.startswith("BLOCKED ")]
        require(len(blocked) == 1,
                f"blocked backing write-open report has {len(blocked)} BLOCKED lines "
                "(expected 1)")
        match = BLOCKED_BACKING_RE.fullmatch(blocked[0])
        require(match is not None,
                f"blocker line does not match exact expected shape: {blocked[0]!r}")
        ready = session.ready_fields
        require(match.group(1) == ready["protocol"],
                f"backing-open BLOCKED protocol {match.group(1)!r} != READY "
                f"{ready['protocol']!r}")
        require(match.group(2) == mnt,
                f"backing-open BLOCKED mountpoint {match.group(2)!r} != READY {mnt!r}")
        error_lines = [line for line in lines if line.startswith("ERROR ")]
        detail_lines = [line for line in lines if line.startswith("ERROR-DETAIL ")]
        require(not error_lines and not detail_lines,
                "blocked backing write-open report contains ERROR or ERROR-DETAIL lines")
        print(f"ok {label}: backing-write-open path=backing.txt mode=blocked errno=1 "
              "blocked-lines=1 backing=unchanged")
        print(f"ok {label}: blocker phase=backing-open errno=1 "
              "detail=registering backing file for logical id 1 failed: errno 1 "
              f"mountTool=fusermount3 protocol={ready['protocol']} mountpoint={mnt} "
              "blocked-lines=1")
    return mode


def snapshot_refusal_state(mnt):
    ext = os.path.join(mnt, "ext")
    readonly = os.path.join(ext, "readonly.txt")
    perm = os.path.join(ext, "perm-0444.txt")
    deny = os.path.join(ext, "deny.txt")
    dir0555 = os.path.join(ext, "dir-0555")
    return {
        "ext_listing": sorted(os.listdir(ext)),
        "dir0555_listing": sorted(os.listdir(dir0555)),
        "readonly_bytes": read_path(readonly),
        "perm_bytes": read_path(perm),
        "deny_size": os.lstat(deny).st_size,
        "readonly_xattrs": listxattr_call(readonly, 4096),
        "perm_xattrs": listxattr_call(perm, 4096),
    }


def check_refusals(mnt, label):
    ext = os.path.join(mnt, "ext")
    readonly = os.path.join(ext, "readonly.txt")
    perm = os.path.join(ext, "perm-0444.txt")
    deny = os.path.join(ext, "deny.txt")
    dir0555 = os.path.join(ext, "dir-0555")
    before = snapshot_refusal_state(mnt)

    expect_oserror(lambda: os.open(readonly, os.O_WRONLY), errno.EROFS,
                   "open write ext/readonly.txt")
    require(setxattr_call(readonly, b"user.refused", b"v") == errno.EROFS,
            "setxattr ext/readonly.txt expected EROFS")
    require(removexattr_call(readonly, b"user.refused") == errno.EROFS,
            "removexattr ext/readonly.txt expected EROFS")
    print(f"ok {label}: perm-readonly path=ext/readonly.txt open-write=30 setxattr=30 "
          "removexattr=30 bytes=unchanged xattrs=unchanged")

    expect_oserror(lambda: os.open(perm, os.O_WRONLY), errno.EACCES,
                   "open write ext/perm-0444.txt")
    require(setxattr_call(perm, b"user.refused", b"v") == errno.EACCES,
            "setxattr ext/perm-0444.txt expected EACCES")
    require(removexattr_call(perm, b"user.refused") == errno.EACCES,
            "removexattr ext/perm-0444.txt expected EACCES")
    print(f"ok {label}: perm-mode path=ext/perm-0444.txt open-write=13 setxattr=13 "
          "removexattr=13 bytes=unchanged xattrs=unchanged")

    expect_oserror(lambda: os.open(deny, os.O_RDONLY), errno.EPERM,
                   "open read ext/deny.txt")
    require(getxattr_call(deny, b"user.a", 64)[1] == errno.EPERM,
            "getxattr ext/deny.txt expected EPERM")
    require(listxattr_call(deny, 64)[1] == errno.EPERM,
            "listxattr ext/deny.txt expected EPERM")
    require(setxattr_call(deny, b"user.a", b"v") == errno.EPERM,
            "setxattr ext/deny.txt expected EPERM")
    require(removexattr_call(deny, b"user.a") == errno.EPERM,
            "removexattr ext/deny.txt expected EPERM")
    print(f"ok {label}: perm-policy path=ext/deny.txt open=1 getxattr=1 listxattr=1 "
          "setxattr=1 removexattr=1 size=unchanged listing=unchanged")

    expect_oserror(lambda: os.symlink("target", os.path.join(dir0555, "xe-denied")),
                   errno.EACCES, "symlink in ext/dir-0555")
    expect_oserror(lambda: os.mknod(os.path.join(dir0555, "xe-denied"),
                                    stat.S_IFREG | 0o600),
                   errno.EACCES, "mknod in ext/dir-0555")
    expect_oserror(lambda: os.link(os.path.join(ext, "mutable.txt"),
                                   os.path.join(dir0555, "xe-denied")),
                   errno.EACCES, "link into ext/dir-0555")
    print(f"ok {label}: perm-dir path=ext/dir-0555 symlink=13 mknod=13 link=13 "
          "listing=unchanged")

    after = snapshot_refusal_state(mnt)
    require(after["ext_listing"] == before["ext_listing"],
            f"ext listing changed across refusals: {before['ext_listing']} -> "
            f"{after['ext_listing']}")
    require(after["dir0555_listing"] == before["dir0555_listing"] == DIR0555_LISTING,
            f"ext/dir-0555 listing changed across refusals: {after['dir0555_listing']}")
    require(after["readonly_bytes"] == before["readonly_bytes"] == EXT_READONLY_BYTES,
            "ext/readonly.txt bytes changed across refusals")
    require(after["perm_bytes"] == before["perm_bytes"] == EXT_PERM0444_BYTES,
            "ext/perm-0444.txt bytes changed across refusals")
    require(after["deny_size"] == before["deny_size"] == len(EXT_DENY_BYTES),
            "ext/deny.txt size changed across refusals")
    require(after["readonly_xattrs"][0] == 0 and before["readonly_xattrs"][0] == 0,
            "ext/readonly.txt xattrs changed across refusals")
    require(after["perm_xattrs"][0] == 0 and before["perm_xattrs"][0] == 0,
            "ext/perm-0444.txt xattrs changed across refusals")
    print(f"ok {label}: refusal-state ext-listing=unchanged dir0555-listing=unchanged "
          "bytes=unchanged xattrs=unchanged")


def check_namespace(mnt, label):
    ext = os.path.join(mnt, "ext")
    mutable = os.path.join(ext, "mutable.txt")
    link = os.path.join(ext, "xe-link")
    loop = os.path.join(ext, "xe-loop")
    hard = os.path.join(ext, "xe-hard")
    mknod_path = os.path.join(ext, "xe-mknod")
    fifo_path = os.path.join(ext, "xe-fifo")
    dir0555 = os.path.join(ext, "dir-0555")

    # SYMLINK / READLINK
    os.symlink(SYMLINK_TARGET, link)
    require(os.readlink(link) == SYMLINK_TARGET.decode("utf-8"),
            f"readlink({link}) did not return exact target {SYMLINK_TARGET!r}")
    lst = os.lstat(link)
    require(stat.S_IFMT(lst.st_mode) == stat.S_IFLNK, "symlink lstat type is not S_IFLNK")
    require(read_path(link) == EXT_MUTABLE_INITIAL,
            "reading through symlink did not resolve target bytes")
    expect_oserror(lambda: os.readlink(mutable), errno.EINVAL,
                   "readlink on regular file ext/mutable.txt")
    expect_oserror(lambda: os.symlink("", os.path.join(ext, "xe-empty-link")),
                   errno.ENOENT, "symlink with empty target (kernel VFS rejection)")
    require(not os.path.exists(os.path.join(ext, "xe-empty-link")),
            "empty-target symlink left ext/xe-empty-link present")
    os.symlink(b"xe-loop", loop)
    expect_oserror(lambda: os.open(loop, os.O_RDONLY), errno.ELOOP,
                   "opening self-referential symlink ext/xe-loop")
    expect_oserror(lambda: os.open(link, os.O_RDONLY | os.O_NOFOLLOW), errno.ELOOP,
                   "opening symlink ext/xe-link with O_NOFOLLOW")
    listing = sorted(os.listdir(ext))
    require({"xe-link", "xe-loop"}.issubset(set(listing)),
            "listing does not include created symlinks")
    # STATX on the symlink with AT_SYMLINK_NOFOLLOW.
    rc, err, observed = statx_call(link, flags=AT_SYMLINK_NOFOLLOW)
    require(rc == 0, f"statx({link}, NOFOLLOW) failed: errno {err}")
    lst = os.lstat(link)
    require((observed["mask"] & STATX_BASIC_STATS) == STATX_BASIC_STATS,
            "statx symlink mask does not cover basic stats")
    require(stat.S_IFMT(observed["mode"]) == stat.S_IFLNK,
            f"statx symlink mode type {stat.S_IFMT(observed['mode']):#x} != S_IFLNK")
    require(observed["size"] == len(SYMLINK_TARGET) and
            observed["ino"] == lst.st_ino and
            observed["uid"] == lst.st_uid and observed["gid"] == lst.st_gid and
            observed["nlink"] == lst.st_nlink,
            f"statx symlink attrs mismatch: {observed} vs lstat {lst}")
    print(f"ok {label}: symlink path=ext/xe-link target=mutable.txt readlink=exact lstat=lnk "
          "read=exact einval=1 eloop=1 empty-target-errno=2 kernel-filtered=1 "
          "nofollow-statx=lnk")
    os.unlink(link)
    os.unlink(loop)

    # LINK
    os.link(mutable, hard)
    mutable_stat = os.stat(mutable)
    hard_stat = os.stat(hard)
    require(hard_stat.st_ino == mutable_stat.st_ino,
            f"hard link inode {hard_stat.st_ino} != source inode {mutable_stat.st_ino}")
    require(hard_stat.st_nlink == 2 and mutable_stat.st_nlink == 2,
            f"hard link nlink {hard_stat.st_nlink}/{mutable_stat.st_nlink} (expected 2)")
    require(read_path(hard) == EXT_MUTABLE_INITIAL, "hard link bytes differ from source bytes")
    fd = os.open(hard, os.O_WRONLY | os.O_TRUNC)
    try:
        write_fd_all(fd, b"HARDLINK\n")
    finally:
        os.close(fd)
    require(read_path(mutable) == b"HARDLINK\n" and read_path(hard) == b"HARDLINK\n",
            "write through hard link not visible through both paths")
    os.unlink(hard)
    require(os.stat(mutable).st_nlink == 1,
            f"source nlink after unlinking hard link is {os.stat(mutable).st_nlink} (expected 1)")
    make_file(mutable, EXT_MUTABLE_INITIAL)
    require(read_path(mutable) == EXT_MUTABLE_INITIAL, "ext/mutable.txt restore failed")
    expect_oserror(lambda: os.link(os.path.join(ext, "xe-missing"),
                                   os.path.join(ext, "xe-linkmissing")),
                   errno.ENOENT, "link of missing source")
    expect_oserror(lambda: os.link(ext, os.path.join(ext, "xe-dirlink")),
                   errno.EPERM, "link of directory")
    expect_oserror(lambda: os.link(mutable, os.path.join(dir0555, "xe-dirhard")),
                   errno.EACCES, "link into mode 0555 directory")
    require(not os.path.exists(os.path.join(dir0555, "xe-dirhard")),
            "link into 0o555 dir left an entry behind")
    print(f"ok {label}: hardlink path=ext/xe-hard source=ext/mutable.txt ino=shared nlink=2 "
          "bytes=exact write-shared=1 unlink-nlink=1 missing-enoent=1 dir-eperm=1 "
          "dir0555-eacces=1")

    # MKNOD
    os.mknod(mknod_path, stat.S_IFREG | 0o600)
    mknod_stat = os.lstat(mknod_path)
    require(stat.S_IFMT(mknod_stat.st_mode) == stat.S_IFREG and
            stat.S_IMODE(mknod_stat.st_mode) == 0o600 and mknod_stat.st_size == 0,
            f"mknod regular metadata mismatch: mode={oct(mknod_stat.st_mode)} "
            f"size={mknod_stat.st_size}")
    fd = os.open(mknod_path, os.O_RDWR)
    try:
        write_fd_all(fd, b"m")
        os.lseek(fd, 0, os.SEEK_SET)
        require(read_fd_all(fd) == b"m", "mknod regular file is not readable/writable")
    finally:
        os.close(fd)
    require("xe-mknod" in os.listdir(ext), "listing does not include mknod regular file")
    os.unlink(mknod_path)
    expect_oserror(lambda: os.mknod(fifo_path, stat.S_IFIFO | 0o600),
                   errno.EOPNOTSUPP, "mknod FIFO")
    require(not os.path.exists(fifo_path), "mknod FIFO refusal left ext/xe-fifo present")
    expect_oserror(lambda: os.mknod(os.path.join(dir0555, "xe-dirmknod"),
                                    stat.S_IFREG | 0o600),
                   errno.EACCES, "mknod in mode 0555 directory")
    print(f"ok {label}: mknod path=ext/xe-mknod kind=reg size=0 mode=384 readwrite=1 "
          "fifo-eopnotsupp=1 dir0555-eacces=1")

    # FSYNCDIR after namespace activity.
    fsync_dir(mnt)
    fsync_dir(ext)
    print(f"ok {label}: fsyncdir paths=root,ext ok=1")


def check_xattrs(mnt, label):
    ext = os.path.join(mnt, "ext")
    xfile = os.path.join(ext, "xt-xattr")
    make_file(xfile, b"xattr base bytes\n")
    require(setxattr_call(xfile, b"user.a", XATTR_VALUE1) == 0,
            "setxattr user.a value1 failed")
    rc, err, value = getxattr_call(xfile, b"user.a", 256)
    require(rc == len(XATTR_VALUE1) and value == XATTR_VALUE1,
            f"getxattr user.a value1 mismatch: rc={rc} err={err} value={value!r}")
    rc, err, payload = listxattr_call(xfile, 4096)
    require(rc == len(b"user.a\x00") and err == 0 and
            parse_xattr_names(payload) == ["user.a"],
            f"listxattr user.a mismatch: rc={rc} err={err} payload={payload!r}")
    size_rc, size_err, _ = getxattr_call(xfile, b"user.a", 0)
    require(size_rc == len(XATTR_VALUE1) and size_err == 0,
            f"getxattr size-0 query returned rc={size_rc} err={size_err}")
    rc, err, _ = getxattr_call(xfile, b"user.a", 1)
    require(rc == -1 and err == errno.ERANGE,
            f"getxattr 1-byte buffer expected ERANGE, observed rc={rc} err={err}")
    list_rc, list_err, _ = listxattr_call(xfile, 0)
    require(list_rc == len(b"user.a\x00") and list_err == 0,
            f"listxattr size-0 query returned rc={list_rc} err={list_err}")
    rc, err, _ = listxattr_call(xfile, 1)
    require(rc == -1 and err == errno.ERANGE,
            f"listxattr 1-byte buffer expected ERANGE, observed rc={rc} err={err}")
    require(setxattr_call(xfile, b"user.a", XATTR_VALUE2) == 0, "setxattr replace failed")
    rc, err, value = getxattr_call(xfile, b"user.a", 256)
    require(rc == len(XATTR_VALUE2) and value == XATTR_VALUE2,
            f"getxattr after replace mismatch: rc={rc} value={value!r}")
    require(setxattr_call(xfile, b"user.a", b"v", flags=XATTR_FLAG_CREATE) == errno.EEXIST,
            "setxattr XATTR_CREATE on existing expected EEXIST")
    require(setxattr_call(xfile, b"user.missing", b"v", flags=XATTR_FLAG_REPLACE) ==
            errno.ENODATA,
            "setxattr XATTR_REPLACE on missing expected ENODATA")
    rc, err, _ = getxattr_call(xfile, b"user.missing", 64)
    require(rc == -1 and err == errno.ENODATA,
            f"getxattr missing expected ENODATA, observed rc={rc} err={err}")
    # Kernel-level mounted name validation: empty and over-long names are refused with ERANGE;
    # a 255-byte name is accepted. (The wire-level EINVAL/ENAMETOOLONG semantics of the handler
    # are not reachable through the mounted syscall path.)
    empty_set = setxattr_call(xfile, b"", b"v")
    empty_get = getxattr_call(xfile, b"", 64)[1]
    long_set = setxattr_call(xfile, XATTR_TOO_LONG_NAME, b"v")
    long_get = getxattr_call(xfile, XATTR_TOO_LONG_NAME, 64)[1]
    require(empty_set == errno.ERANGE and empty_get == errno.ERANGE,
            f"empty xattr name expected mounted ERANGE, observed set={empty_set} get={empty_get}")
    require(long_set == errno.ERANGE and long_get == errno.ERANGE,
            f"over-long xattr name expected mounted ERANGE, observed set={long_set} get={long_get}")
    require(setxattr_call(xfile, XATTR_LONG_OK_NAME, b"v") == 0,
            "255-byte xattr name set failed")
    rc, err, value = getxattr_call(xfile, XATTR_LONG_OK_NAME, 64)
    require(rc == 1 and value == b"v", "255-byte xattr name get mismatch")
    require(removexattr_call(xfile, XATTR_LONG_OK_NAME) == 0,
            "255-byte xattr name remove failed")
    require(removexattr_call(xfile, b"user.a") == 0, "removexattr user.a failed")
    rc, err, _ = getxattr_call(xfile, b"user.a", 64)
    require(rc == -1 and err == errno.ENODATA,
            f"getxattr after remove expected ENODATA, observed rc={rc} err={err}")
    require(removexattr_call(xfile, b"user.missing") == errno.ENODATA,
            "removexattr missing expected ENODATA")
    print(f"ok {label}: xattr path=ext/xt-xattr set=1 get=1 replace=1 list=1 create-eexist=1 "
          "replace-enodata=1 get-missing-enodata=1 size0=1 erange-get=1 erange-list=1 "
          f"empty-name-errno={empty_set} long-name-errno={long_set} long255=ok remove=1 "
          "remove-missing-enodata=1")

    # Xattrs shared across a hard link.
    share = os.path.join(ext, "xt-xshare")
    hard = os.path.join(ext, "xe-xhard")
    make_file(share, b"xattr share\n")
    os.link(share, hard)
    require(setxattr_call(share, b"user.link", b"shared") == 0,
            "setxattr on hard-link source failed")
    rc, err, value = getxattr_call(hard, b"user.link", 64)
    require(rc == 6 and value == b"shared",
            f"getxattr through hard link mismatch: rc={rc} err={err} value={value!r}")
    require(setxattr_call(hard, b"user.link", b"replaced") == 0,
            "replace xattr through hard link failed")
    rc, err, value = getxattr_call(share, b"user.link", 64)
    require(rc == 8 and value == b"replaced",
            f"xattr replace not visible through source link: rc={rc} value={value!r}")
    require(removexattr_call(hard, b"user.link") == 0,
            "remove xattr through hard link failed")
    rc, err, payload = listxattr_call(share, 64)
    require(rc == 0 and payload == b"",
            f"xattr remove not visible through source link: rc={rc} payload={payload!r}")
    os.unlink(hard)
    os.unlink(share)
    os.unlink(xfile)
    print(f"ok {label}: xattr-link path=ext/xt-xshare shared=1 replace=1 remove=1")


def check_fallocate(mnt, label):
    ext = os.path.join(mnt, "ext")
    path = os.path.join(ext, "xt-falloc.bin")
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
    os.close(fd)
    fd = os.open(path, os.O_RDWR)
    try:
        require(fallocate_call(fd, 0, 0, 4096) == 0, "fallocate allocate failed")
        require(os.fstat(fd).st_size == 4096,
                f"fallocate allocate size {os.fstat(fd).st_size} != 4096")
        require(os.pread(fd, 4096, 0) == b"\x00" * 4096,
                "fallocate allocate did not zero-fill 4096 bytes")
        require(os.pwrite(fd, b"abc", 0) == 3, "write abc at offset 0 failed")
        require(fallocate_call(fd, FALLOC_KEEP_SIZE, 4096, 4096) == 0,
                "fallocate KEEP_SIZE failed")
        require(os.fstat(fd).st_size == 4096,
                f"fallocate KEEP_SIZE changed size to {os.fstat(fd).st_size}")
        require(os.pread(fd, 4096, 0) == b"abc" + b"\x00" * 4093,
                "fallocate KEEP_SIZE altered existing bytes")
        require(fallocate_call(fd, FALLOC_PUNCH_HOLE | FALLOC_KEEP_SIZE, 0, 2) == 0,
                "fallocate PUNCH_HOLE|KEEP_SIZE failed")
        require(os.fstat(fd).st_size == 4096,
                f"fallocate punch-hole changed size to {os.fstat(fd).st_size}")
        expected = b"\x00\x00c" + b"\x00" * 4093
        require(os.pread(fd, 4096, 0) == expected,
                "fallocate punch-hole bytes differ from expected")
        zero_len = fallocate_call(fd, 0, 0, 0)
        require(zero_len == errno.EINVAL,
                f"fallocate zero-length expected mounted EINVAL, observed {zero_len}")
        require(os.fstat(fd).st_size == 4096 and os.pread(fd, 4096, 0) == expected,
                "fallocate zero-length changed size or bytes")
        unsupported = fallocate_call(fd, FALLOC_UNSUPPORTED, 0, 4096)
        require(unsupported == errno.EOPNOTSUPP,
                f"fallocate unsupported mode expected EOPNOTSUPP, observed {unsupported}")
        require(os.fstat(fd).st_size == 4096 and os.pread(fd, 4096, 0) == expected,
                "fallocate unsupported mode changed size or bytes")
    finally:
        os.close(fd)
    os.unlink(path)
    print(f"ok {label}: fallocate path=ext/xt-falloc.bin allocate=1 keep-size=1 "
          "punch-hole=1 zero-length-errno=22 kernel-filtered=1 unsupported-errno=95 "
          "size=4096 exact=1")


def check_copy_file_range(mnt, label):
    ext = os.path.join(mnt, "ext")
    src = os.path.join(ext, "xt-src.txt")
    dst = os.path.join(ext, "xt-dst.txt")
    source_bytes = b"0123456789abcdef"
    make_file(src, source_bytes)
    make_file(dst, b"")
    fd_in = os.open(src, os.O_RDONLY)
    fd_out = os.open(dst, os.O_RDWR)
    try:
        count, err = copy_file_range_call(fd_in, 0, fd_out, 0, 8)
        require(count == 8 and err == 0,
                f"copy_file_range exact copy returned count={count} err={err}")
        require(os.fstat(fd_out).st_size == 8,
                f"copy_file_range dest size {os.fstat(fd_out).st_size} != 8")
        require(os.pread(fd_out, 8, 0) == source_bytes[:8],
                "copy_file_range dest bytes differ from source slice")
    finally:
        os.close(fd_out)
        os.close(fd_in)
    fd_in = os.open(src, os.O_RDONLY)
    fd_out = os.open(dst, os.O_RDWR | os.O_TRUNC)
    try:
        count, err = copy_file_range_call(fd_in, 5, fd_out, 3, 6)
        require(count == 6 and err == 0,
                f"copy_file_range offset copy returned count={count} err={err}")
        require(os.fstat(fd_out).st_size == 9,
                f"copy_file_range offset dest size {os.fstat(fd_out).st_size} != 9")
        expected = b"\x00\x00\x00" + source_bytes[5:11]
        require(os.pread(fd_out, 9, 0) == expected,
                "copy_file_range offset dest bytes differ from expected")
        count, err = copy_file_range_call(fd_in, 0, fd_out, 0, 0)
        require(count == 0 and err == 0,
                f"copy_file_range zero-length returned count={count} err={err}")
        require(os.fstat(fd_out).st_size == 9 and os.pread(fd_out, 9, 0) == expected,
                "copy_file_range zero-length changed destination")
        count, err = copy_file_range_call(fd_in, 0, fd_out, 0, 4, flags=1)
        require(count == -1 and err == errno.EINVAL,
                f"copy_file_range flags=1 expected EINVAL, observed count={count} err={err}")
        require(os.fstat(fd_out).st_size == 9 and os.pread(fd_out, 9, 0) == expected,
                "copy_file_range flags=1 changed destination")
    finally:
        os.close(fd_out)
        os.close(fd_in)
    require(read_path(src) == source_bytes,
            "copy_file_range changed source bytes")
    readonly = os.path.join(ext, "readonly.txt")
    perm = os.path.join(ext, "perm-0444.txt")
    expect_oserror(lambda: os.open(readonly, os.O_WRONLY), errno.EROFS,
                   "copy_file_range non-writable destination open")
    expect_oserror(lambda: os.open(perm, os.O_WRONLY), errno.EACCES,
                   "copy_file_range mode-0444 destination open")
    require(read_path(readonly) == EXT_READONLY_BYTES and
            read_path(perm) == EXT_PERM0444_BYTES,
            "copy_file_range destination refusals changed file bytes")
    os.unlink(src)
    os.unlink(dst)
    print(f"ok {label}: copy-file-range exact=8 offset=6 zero=0 flags-errno=22 "
          "dest-readonly=30 dest-mode=13 src-unchanged=1 dest-bytes=exact")


def check_lseek(mnt, label):
    ext = os.path.join(mnt, "ext")
    path = os.path.join(ext, "xt-lseek.bin")
    payload = b"0123456789"
    make_file(path, payload)
    fd = os.open(path, os.O_RDONLY)
    try:
        require(os.lseek(fd, 0, os.SEEK_DATA) == 0, "lseek SEEK_DATA(0) != 0")
        require(os.lseek(fd, 0, os.SEEK_HOLE) == len(payload),
                "lseek SEEK_HOLE(0) != size")
        require(os.lseek(fd, 0, os.SEEK_END) == len(payload),
                "lseek SEEK_END(0) != size")
        require(os.lseek(fd, 3, os.SEEK_SET) == 3, "lseek SEEK_SET(3) != 3")
        require(os.lseek(fd, 2, os.SEEK_CUR) == 5, "lseek SEEK_CUR(2) != 5")
        require(os.lseek(fd, -4, os.SEEK_END) == 6, "lseek SEEK_END(-4) != 6")
        require(os.lseek(fd, len(payload), os.SEEK_HOLE) == len(payload),
                "lseek SEEK_HOLE(size) != size")
        expect_oserror(lambda: os.lseek(fd, len(payload), os.SEEK_DATA), errno.ENODATA,
                       "lseek SEEK_DATA(size)")
    finally:
        os.close(fd)
    os.unlink(path)
    print(f"ok {label}: lseek path=ext/xt-lseek.bin data=0 hole=10 set=3 cur=5 end=6 "
          "end-neg=6 data-at-end=61 exact=1")


def cleanup_dynamic(mnt):
    ext = os.path.join(mnt, "ext")
    for name in NS_ENTRIES:
        try:
            os.unlink(os.path.join(ext, name))
        except OSError:
            pass
    try:
        for entry in os.listdir(ext):
            if entry.startswith("xe-") or entry.startswith("xt-"):
                try:
                    os.unlink(os.path.join(ext, entry))
                except OSError:
                    pass
        dir0555 = os.path.join(ext, "dir-0555")
        for entry in os.listdir(dir0555):
            if entry.startswith("xe-") or entry.startswith("xt-"):
                try:
                    os.unlink(os.path.join(dir0555, entry))
                except OSError:
                    pass
    except OSError:
        pass


def quantile_ns(sorted_values, numerator, denominator):
    n = len(sorted_values)
    index = (numerator * n + denominator - 1) // denominator - 1
    if index < 0:
        index = 0
    if index >= n:
        index = n - 1
    return sorted_values[index]


def emit_metric(label, ready_fields, scope, op, phase, count, total_bytes, elapsed_ns,
                latencies=None, rate_mibps=None):
    require(count > 0, f"METRIC {scope} {op} {phase} count={count} (expected positive)")
    require(total_bytes > 0,
            f"METRIC {scope} {op} {phase} bytes={total_bytes} (expected positive)")
    require(elapsed_ns > 0,
            f"METRIC {scope} {op} {phase} elapsedNs={elapsed_ns} (expected positive)")
    parts = [
        f"mountTool={ready_fields['mountTool']}",
        f"mountToolVersion={ready_fields['mountToolVersion']}",
        f"protocol={ready_fields['protocol']}",
        f"pump={ready_fields['pump']}",
        f"scope={scope}",
        f"op={op}",
        f"phase={phase}",
        f"count={count}",
        f"bytes={total_bytes}",
        f"elapsedNs={elapsed_ns}",
    ]
    if phase == "latency":
        require(latencies is not None and len(latencies) == count,
                f"METRIC {scope} {op} latency has {len(latencies or [])} samples for "
                f"count={count}")
        ordered = sorted(latencies)
        require(ordered[0] >= 0,
                f"METRIC {scope} {op} latency has negative sample {ordered[0]}")
        require(ordered[-1] <= elapsed_ns,
                f"METRIC {scope} {op} latency maxNs={ordered[-1]} exceeds "
                f"elapsedNs={elapsed_ns}")
        quantiles = []
        for key, numerator, denominator in METRIC_QUANTILES:
            value = quantile_ns(ordered, numerator, denominator)
            if quantiles:
                require(value >= quantiles[-1],
                        f"METRIC {scope} {op} latency quantile {key}={value} is not ordered")
            quantiles.append(value)
            parts.append(f"{key}={value}")
    elif phase == "throughput":
        require(rate_mibps is not None and rate_mibps > 0,
                f"METRIC {scope} {op} throughput rateMiBps={rate_mibps} (expected positive)")
        parts.append(f"rateMiBps={rate_mibps:.3f}")
    else:
        raise SuiteFailure(f"unknown METRIC phase {phase!r}")
    print(f"ok {label}: METRIC " + " ".join(parts))


def measure_copy_file_range_metrics(label, ready_fields, mountpoint, scope):
    ext = os.path.join(mountpoint, "ext")
    src = os.path.join(ext, "xt-metric-src.bin")
    make_file(src, METRIC_CHUNK)
    latency_dst = os.path.join(ext, "xt-metric-copy-lat.bin")
    fd_in = os.open(src, os.O_RDONLY)
    fd_out = os.open(latency_dst, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
    latencies = []
    total_bytes = METRIC_LATENCY_COUNT * METRIC_CHUNK_SIZE
    try:
        start_ns = time.monotonic_ns()
        for index in range(METRIC_LATENCY_COUNT):
            copy_start = time.monotonic_ns()
            count, err = copy_file_range_call(
                fd_in, 0, fd_out, index * METRIC_CHUNK_SIZE, METRIC_CHUNK_SIZE)
            copy_end = time.monotonic_ns()
            require(count == METRIC_CHUNK_SIZE and err == 0,
                    f"METRIC {scope} copy_file_range latency copy {index} returned "
                    f"count={count} err={err}")
            latencies.append(copy_end - copy_start)
        os.fsync(fd_out)
        end_ns = time.monotonic_ns()
        require(os.fstat(fd_out).st_size == total_bytes,
                f"METRIC {scope} copy_file_range latency size differs from {total_bytes}")
        require(os.pread(fd_out, METRIC_CHUNK_SIZE,
                         (METRIC_LATENCY_COUNT - 1) * METRIC_CHUNK_SIZE) == METRIC_CHUNK,
                f"METRIC {scope} copy_file_range latency bytes differ from source chunk")
    finally:
        os.close(fd_out)
        os.close(fd_in)
    emit_metric(label, ready_fields, scope, "copy_file_range", "latency",
                METRIC_LATENCY_COUNT, total_bytes, max(1, end_ns - start_ns),
                latencies=latencies)

    throughput_dst = os.path.join(ext, "xt-metric-copy-thr.bin")
    total_bytes = METRIC_THROUGHPUT_COUNT * METRIC_CHUNK_SIZE
    fd_in = os.open(src, os.O_RDONLY)
    fd_out = os.open(throughput_dst, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
    try:
        start_ns = time.monotonic_ns()
        for index in range(METRIC_THROUGHPUT_COUNT):
            count, err = copy_file_range_call(
                fd_in, 0, fd_out, index * METRIC_CHUNK_SIZE, METRIC_CHUNK_SIZE)
            require(count == METRIC_CHUNK_SIZE and err == 0,
                    f"METRIC {scope} copy_file_range throughput copy {index} returned "
                    f"count={count} err={err}")
        os.fsync(fd_out)
        end_ns = time.monotonic_ns()
        require(os.fstat(fd_out).st_size == total_bytes,
                f"METRIC {scope} copy_file_range throughput size differs from {total_bytes}")
        require(os.pread(fd_out, METRIC_CHUNK_SIZE,
                         (METRIC_THROUGHPUT_COUNT - 1) * METRIC_CHUNK_SIZE) == METRIC_CHUNK,
                f"METRIC {scope} copy_file_range throughput bytes differ from source chunk")
    finally:
        os.close(fd_out)
        os.close(fd_in)
    elapsed_ns = max(1, end_ns - start_ns)
    rate_mibps = total_bytes * 1_000_000_000 / (elapsed_ns * 1024 * 1024)
    emit_metric(label, ready_fields, scope, "copy_file_range", "throughput",
                METRIC_THROUGHPUT_COUNT, total_bytes, elapsed_ns, rate_mibps=rate_mibps)


def measure_getxattr_metrics(label, ready_fields, mountpoint, scope):
    ext = os.path.join(mountpoint, "ext")
    path = os.path.join(ext, "xt-metric-xattr.bin")
    make_file(path, b"metric xattr file\n")
    require(setxattr_call(path, METRIC_XATTR_NAME, METRIC_XATTR_VALUE) == 0,
            "METRIC getxattr setup setxattr failed")
    value_len = len(METRIC_XATTR_VALUE)
    total_bytes = METRIC_GETXATTR_BYTES
    latencies = []
    start_ns = time.monotonic_ns()
    for index in range(METRIC_LATENCY_COUNT):
        get_start = time.monotonic_ns()
        rc, err, value = getxattr_call(path, METRIC_XATTR_NAME, 64)
        get_end = time.monotonic_ns()
        require(rc == value_len and err == 0 and value == METRIC_XATTR_VALUE,
                f"METRIC {scope} getxattr latency call {index} returned rc={rc} err={err} "
                f"value={value!r}")
        latencies.append(get_end - get_start)
    end_ns = time.monotonic_ns()
    emit_metric(label, ready_fields, scope, "getxattr", "latency",
                METRIC_LATENCY_COUNT, total_bytes, max(1, end_ns - start_ns),
                latencies=latencies)


def emit_userspace_metrics(label, ready_fields, mountpoint, scope):
    measure_copy_file_range_metrics(label, ready_fields, mountpoint, scope)
    measure_getxattr_metrics(label, ready_fields, mountpoint, scope)


def measure_kernel_backing_read_metrics(session, label):
    ready_fields = session.ready_fields
    mountpoint = session.mountpoint
    path = os.path.join(mountpoint, "data", "backing.bin")
    payload = backing_payload()
    chunk = payload[:METRIC_CHUNK_SIZE]
    total_bytes = METRIC_LATENCY_COUNT * METRIC_CHUNK_SIZE
    fd = os.open(path, os.O_RDONLY)
    latencies = []
    try:
        start_ns = time.monotonic_ns()
        for index in range(METRIC_LATENCY_COUNT):
            read_start = time.monotonic_ns()
            data = os.pread(fd, METRIC_CHUNK_SIZE, 0)
            read_end = time.monotonic_ns()
            require(len(data) == METRIC_CHUNK_SIZE and data == chunk,
                    f"METRIC kernel-backing-read latency read {index} returned "
                    f"{len(data)} bytes differing from backing chunk")
            latencies.append(read_end - read_start)
        end_ns = time.monotonic_ns()
    finally:
        os.close(fd)
    emit_metric(label, ready_fields, "kernel-backing-read", "read", "latency",
                METRIC_LATENCY_COUNT, total_bytes, max(1, end_ns - start_ns),
                latencies=latencies)

    fd = os.open(path, os.O_RDONLY)
    throughput_count = KERNEL_BACKING_CHUNK_COUNT
    total_bytes = throughput_count * METRIC_CHUNK_SIZE
    require(total_bytes == BACKING_SIZE,
            f"METRIC kernel-backing-read throughput bytes={total_bytes} != BACKING_SIZE="
            f"{BACKING_SIZE}")
    try:
        start_ns = time.monotonic_ns()
        for index in range(throughput_count):
            offset = index * METRIC_CHUNK_SIZE
            data = os.pread(fd, METRIC_CHUNK_SIZE, offset)
            require(len(data) == METRIC_CHUNK_SIZE and
                    data == payload[offset:offset + METRIC_CHUNK_SIZE],
                    f"METRIC kernel-backing-read throughput read {index} returned "
                    f"{len(data)} bytes differing from backing slice")
        end_ns = time.monotonic_ns()
    finally:
        os.close(fd)
    elapsed_ns = max(1, end_ns - start_ns)
    rate_mibps = total_bytes * 1_000_000_000 / (elapsed_ns * 1024 * 1024)
    emit_metric(label, ready_fields, "kernel-backing-read", "read", "throughput",
                throughput_count, total_bytes, elapsed_ns, rate_mibps=rate_mibps)


def measure_kernel_backing_write_metrics(session, label):
    ready_fields = session.ready_fields
    mountpoint = session.mountpoint
    path = os.path.join(mountpoint, "backing.txt")
    pattern_a = KERNEL_WRITE_PATTERN_A
    pattern_b = KERNEL_WRITE_PATTERN_B
    total_bytes = METRIC_LATENCY_COUNT * len(pattern_a)
    fd = os.open(path, os.O_RDWR)
    latencies = []
    try:
        start_ns = time.monotonic_ns()
        for index in range(METRIC_LATENCY_COUNT):
            write_start = time.monotonic_ns()
            written = os.pwrite(fd, pattern_a, 0)
            write_end = time.monotonic_ns()
            require(written == len(pattern_a),
                    f"METRIC kernel-backing-write latency write {index} wrote {written} bytes")
            latencies.append(write_end - write_start)
        os.fsync(fd)
        end_ns = time.monotonic_ns()
    finally:
        os.close(fd)
    emit_metric(label, ready_fields, "kernel-backing-write", "write", "latency",
                METRIC_LATENCY_COUNT, total_bytes, max(1, end_ns - start_ns),
                latencies=latencies)

    throughput_count = KERNEL_BACKING_CHUNK_COUNT
    total_bytes = throughput_count * METRIC_CHUNK_SIZE
    require(total_bytes == BACKING_SIZE and len(pattern_b) == BACKING_SIZE,
            f"METRIC kernel-backing-write throughput bytes={total_bytes} pattern="
            f"{len(pattern_b)} != BACKING_SIZE={BACKING_SIZE}")
    fd = os.open(path, os.O_RDWR)
    try:
        start_ns = time.monotonic_ns()
        for index in range(throughput_count):
            offset = index * METRIC_CHUNK_SIZE
            chunk = pattern_b[offset:offset + METRIC_CHUNK_SIZE]
            require(len(chunk) == METRIC_CHUNK_SIZE,
                    f"METRIC kernel-backing-write throughput chunk {index} has "
                    f"{len(chunk)} bytes (expected {METRIC_CHUNK_SIZE})")
            written = os.pwrite(fd, chunk, offset)
            require(written == METRIC_CHUNK_SIZE,
                    f"METRIC kernel-backing-write throughput write {index} wrote "
                    f"{written} bytes")
        os.fsync(fd)
        end_ns = time.monotonic_ns()
    finally:
        os.close(fd)
    elapsed_ns = max(1, end_ns - start_ns)
    require(read_bytes(session.backing_path) == pattern_b,
            "host backing bytes after kernel-backing-write differ from deterministic pattern B")
    require(read_path(path) == pattern_b,
            "mounted backing.txt bytes after kernel-backing-write differ from pattern B")
    rate_mibps = total_bytes * 1_000_000_000 / (elapsed_ns * 1024 * 1024)
    emit_metric(label, ready_fields, "kernel-backing-write", "write", "throughput",
                throughput_count, total_bytes, elapsed_ns, rate_mibps=rate_mibps)
    print(f"ok {label}: backing-write-final pattern=b host-exact=1 mounted-exact=1")


_CRED_LIBC = None


def credential_libc():
    global _CRED_LIBC
    if _CRED_LIBC is None:
        libc = ctypes.CDLL(None, use_errno=True)
        libc.setfsuid.argtypes = [ctypes.c_uint]
        libc.setfsuid.restype = ctypes.c_int
        libc.setfsgid.argtypes = [ctypes.c_uint]
        libc.setfsgid.restype = ctypes.c_int
        _CRED_LIBC = libc
    return _CRED_LIBC


def current_fsids():
    status_path = "/proc/thread-self/status"
    if not os.path.exists(status_path):
        status_path = "/proc/self/status"
    fsuid = None
    fsgid = None
    with open(status_path, "r", encoding="utf-8") as handle:
        for line in handle:
            parts = line.split()
            if len(parts) < 5:
                continue
            if parts[0] == "Uid:":
                fsuid = int(parts[4])
            elif parts[0] == "Gid:":
                fsgid = int(parts[4])
    require(fsuid is not None and fsgid is not None,
            f"could not read fsuid/fsgid from {status_path}")
    return fsuid, fsgid


def set_fsids(uid, gid, context):
    libc = credential_libc()
    ctypes.set_errno(0)
    previous_gid = libc.setfsgid(gid)
    previous_uid = libc.setfsuid(uid)
    observed = current_fsids()
    require(observed == (uid, gid),
            f"{context}: setfsuid/setfsgid to ({uid},{gid}) failed; observed {observed}, "
            f"returns=({previous_uid},{previous_gid}), errno={ctypes.get_errno()}")


@contextlib.contextmanager
def as_user(uid, gid, context="credential"):
    old_uid, old_gid = current_fsids()
    if (old_uid, old_gid) != (uid, gid):
        set_fsids(uid, gid, context)
    try:
        yield
    finally:
        if (old_uid, old_gid) != current_fsids():
            set_fsids(old_uid, old_gid, f"restore after {context}")


def tree_snapshot(root):
    entries = []
    for current, dirs, files in os.walk(root):
        dirs.sort()
        rel_dir = os.path.relpath(current, root)
        entries.append(("dir", rel_dir, b""))
        for name in sorted(files):
            path = os.path.join(current, name)
            entries.append(("file", os.path.relpath(path, root), read_bytes(path)))
    return sorted(entries)


def validate_credentials_stats(stats_line, branch):
    fields = parse_kv(stats_line)
    for key in STATS_PRINT_KEYS:
        value = fields.get(key, "")
        require(re.fullmatch(r"[0-9]+", value) is not None,
                f"STATS {key}={value!r} is not numeric")
    for key in ("openHandles", "activeEntries", "activeHandles", "releaseFailures",
                "closeFailures", "readsBacking", "registerFailures", "opensBacking",
                "opensBackingWritable"):
        require(fields[key] == "0",
                f"STATS {key}={fields[key]} (expected 0)")
    require(int(fields["permissionRefusals"]) >= 1,
            f"STATS permissionRefusals={fields['permissionRefusals']} (expected >= 1)")
    require(int(fields["deniedOpens"]) >= 1,
            f"STATS deniedOpens={fields['deniedOpens']} (expected >= 1)")
    for key in ("getxattr", "listxattr", "setxattr", "removexattr", "symlink", "link",
                "mknod", "fallocate", "copy_file_range"):
        require(int(fields[key]) >= 1,
                f"STATS {key}={fields[key]} (expected >= 1)")
    require(int(fields["opensVirtual"]) >= 1,
            f"STATS opensVirtual={fields['opensVirtual']} (expected >= 1)")
    require(int(fields["writeThroughs"]) >= 1,
            f"STATS writeThroughs={fields['writeThroughs']} (expected >= 1)")
    require(int(fields["releases"]) >= 1,
            f"STATS releases={fields['releases']} (expected >= 1)")
    return fields


def validate_passthrough_stats(stats_line, branch):
    fields = parse_kv(stats_line)
    for key in PASSTHROUGH_STATS_KEYS:
        value = fields.get(key, "")
        require(re.fullmatch(r"[0-9]+", value) is not None,
                f"STATS {key}={value!r} is not numeric")
    for key in SPECIAL_COUNTERS:
        require(int(fields[key]) >= 1,
                f"STATS {key}={fields[key]} (expected >= 1)")
    for key in ("activeEntries", "activeHandles", "releaseFailures", "closeFailures",
                "readsBacking", "backingWriteRefusals"):
        require(fields[key] == "0",
                f"STATS {key}={fields[key]} (expected 0)")
    for key in ("opensVirtual", "readsVirtual", "releases", "metadataRequests",
                "writeRequests", "userspaceWrites", "deniedOpens"):
        require(int(fields[key]) >= 1,
                f"STATS {key}={fields[key]} (expected >= 1)")
    if branch == "blocked":
        require(int(fields["registerFailures"]) >= 1,
                f"STATS registerFailures={fields['registerFailures']} (expected >= 1)")
        require(int(fields["adapterRegisterFailures"]) >= 1,
                f"STATS adapterRegisterFailures={fields['adapterRegisterFailures']} "
                "(expected >= 1)")
        require(fields["opensBacking"] == "0",
                f"STATS opensBacking={fields['opensBacking']} (expected 0 on blocked host)")
        require(fields["opensBackingWritable"] == "0",
                f"STATS opensBackingWritable={fields['opensBackingWritable']} "
                "(expected 0 on blocked host)")
        require(fields["kernelOpens"] == "0",
                f"STATS kernelOpens={fields['kernelOpens']} (expected 0 on blocked host)")
        require(fields["kernelCloses"] == "0",
                f"STATS kernelCloses={fields['kernelCloses']} (expected 0 on blocked host)")
    elif branch == "privileged":
        require(fields["registerFailures"] == "0",
                f"STATS registerFailures={fields['registerFailures']} (expected 0)")
        require(fields["adapterRegisterFailures"] == "0",
                f"STATS adapterRegisterFailures={fields['adapterRegisterFailures']} "
                "(expected 0)")
        require(int(fields["opensBacking"]) >= 1,
                f"STATS opensBacking={fields['opensBacking']} (expected >= 1)")
        require(int(fields["opensBackingWritable"]) >= 1,
                f"STATS opensBackingWritable={fields['opensBackingWritable']} "
                "(expected >= 1)")
        require(int(fields["kernelOpens"]) >= 1,
                f"STATS kernelOpens={fields['kernelOpens']} (expected >= 1)")
        require(fields["kernelCloses"] == fields["kernelOpens"],
                f"STATS kernelCloses={fields['kernelCloses']} != kernelOpens="
                f"{fields['kernelOpens']}")
    else:
        raise SuiteFailure(f"unknown passthrough branch {branch!r}")
    return fields


def run_passthrough_suite(args, label, workdir, report_out):
    with MountedServer(args, label, workdir, report_out, mode="passthrough") as session:
        mnt = session.mountpoint
        branch = None
        try:
            branch = check_backing_write_open(session, label)
            if branch == "privileged":
                measure_kernel_backing_write_metrics(session, label)
            read_passthrough_fixture_checks(mnt, label)
            check_statx_normal(mnt, label)
            check_refusals(mnt, label)
            check_namespace(mnt, label)
            check_xattrs(mnt, label)
            check_fallocate(mnt, label)
            check_copy_file_range(mnt, label)
            check_lseek(mnt, label)
            fsync_dir(mnt)
            fsync_dir(os.path.join(mnt, "ext"))
            require(read_path(os.path.join(mnt, "ext", "mutable.txt")) == EXT_MUTABLE_INITIAL,
                    "ext/mutable.txt bytes differ after extended-operation checks")
            check_passthrough_fixture(mnt)
            emit_userspace_metrics(label, session.ready_fields, mnt, "extended-virtual")
            cleanup_dynamic(mnt)
            check_passthrough_fixture(mnt)
        finally:
            cleanup_dynamic(mnt)
        require(branch is not None, "backing branch was not established")
        session.stop_and_report(
            branch, validate_passthrough_stats, PASSTHROUGH_STATS_KEYS)
        print(f"ok {label}: suite complete")


def run_projection_suite(args, label, workdir, report_out):
    with MountedServer(args, label, workdir, report_out) as session:
        mnt = session.mountpoint
        branch = None
        try:
            branch = check_backing_open(session, label)
            if branch == "privileged":
                measure_kernel_backing_read_metrics(session, label)
            read_fixture_checks(mnt, label)
            check_statx_normal(mnt, label)
            check_refusals(mnt, label)
            check_namespace(mnt, label)
            check_xattrs(mnt, label)
            check_fallocate(mnt, label)
            check_copy_file_range(mnt, label)
            check_lseek(mnt, label)
            fsync_dir(mnt)
            fsync_dir(os.path.join(mnt, "ext"))
            require(read_path(os.path.join(mnt, "ext", "mutable.txt")) == EXT_MUTABLE_INITIAL,
                    "ext/mutable.txt bytes differ after extended-operation checks")
            check_fixture(mnt)
            emit_userspace_metrics(label, session.ready_fields, mnt, "extended-projection")
            cleanup_dynamic(mnt)
            check_fixture(mnt)
        finally:
            cleanup_dynamic(mnt)
        require(branch is not None, "backing branch was not established")
        session.stop_and_report(branch, validate_stats, STATS_PRINT_KEYS)
        print(f"ok {label}: suite complete")


def run_credentials_suite(args, label, workdir, report_out):
    require(os.geteuid() == 0,
            "credentials mode requires root for per-thread setfsuid/setfsgid")
    with MountedServer(args, label, workdir, report_out) as session:
        mnt = session.mountpoint
        state_root = session.state_root
        cred = os.path.join(mnt, "cred")
        cred_dir = os.path.join(cred, "dir")
        owned = os.path.join(cred, "owned.txt")
        policy = os.path.join(cred, "policy.txt")

        require(read_path(owned) == CRED_OWNED_BYTES,
                f"cred/owned.txt initial bytes differ from {CRED_OWNED_BYTES!r}")
        owned_stat = os.lstat(owned)
        require(stat.S_IFMT(owned_stat.st_mode) == stat.S_IFREG and
                stat.S_IMODE(owned_stat.st_mode) == 0o644 and
                owned_stat.st_uid == CRED_OWNER_UID and owned_stat.st_gid == CRED_OWNER_GID,
                f"cred/owned.txt fixture metadata mismatch: mode={oct(owned_stat.st_mode)} "
                f"uid={owned_stat.st_uid} gid={owned_stat.st_gid}")
        cred_stat = os.lstat(cred)
        cred_dir_stat = os.lstat(cred_dir)
        policy_stat = os.lstat(policy)
        require(stat.S_IMODE(cred_stat.st_mode) == 0o755 and
                cred_stat.st_uid == CRED_OWNER_UID and cred_stat.st_gid == CRED_OWNER_GID,
                f"cred directory fixture metadata mismatch: mode={oct(cred_stat.st_mode)} "
                f"uid={cred_stat.st_uid} gid={cred_stat.st_gid}")
        require(stat.S_IMODE(cred_dir_stat.st_mode) == 0o755 and
                cred_dir_stat.st_uid == CRED_OWNER_UID and
                cred_dir_stat.st_gid == CRED_OWNER_GID,
                f"cred/dir fixture metadata mismatch: mode={oct(cred_dir_stat.st_mode)} "
                f"uid={cred_dir_stat.st_uid} gid={cred_dir_stat.st_gid}")
        require(stat.S_IFMT(policy_stat.st_mode) == stat.S_IFREG and
                stat.S_IMODE(policy_stat.st_mode) == 0o666 and
                policy_stat.st_uid == CRED_OWNER_UID and policy_stat.st_gid == CRED_OWNER_GID
                and policy_stat.st_size == len(CRED_POLICY_BYTES),
                f"cred/policy.txt fixture metadata mismatch: mode={oct(policy_stat.st_mode)} "
                f"uid={policy_stat.st_uid} gid={policy_stat.st_gid} size={policy_stat.st_size}")

        owner_remote = remote_path(
            state_root, CRED_OWNER_UID, CRED_OWNER_GID, ["cred", "owned.txt"])
        owner_cache = cache_path(
            state_root, CRED_OWNER_UID, CRED_OWNER_GID, ["cred", "owned.txt"])

        with as_user(CRED_OWNER_UID, CRED_OWNER_GID, "credential owner"):
            require(read_path(owned) == CRED_OWNED_BYTES,
                    "credential owner initial read mismatch")
            require(setxattr_call(owned, CRED_XATTR_NAME, CRED_XATTR_VALUE) == 0,
                    "credential owner setxattr failed")
            rc, err, value = getxattr_call(owned, CRED_XATTR_NAME, 64)
            require(rc == len(CRED_XATTR_VALUE) and err == 0 and value == CRED_XATTR_VALUE,
                    f"credential owner getxattr mismatch: rc={rc} err={err} value={value!r}")
            rc, err, payload = listxattr_call(owned, 4096)
            require(rc > 0 and err == 0 and
                    "user.cred" in parse_xattr_names(payload),
                    f"credential owner listxattr mismatch: rc={rc} err={err} payload={payload!r}")
            fd = os.open(owned, os.O_WRONLY | os.O_TRUNC)
            try:
                write_fd_all(fd, CRED_WRITE_BYTES)
                os.fsync(fd)
            finally:
                os.close(fd)
            require(read_path(owned) == CRED_WRITE_BYTES,
                    "credential owner write did not update mounted cred/owned.txt")
        require(os.path.isfile(owner_remote) and read_bytes(owner_remote) == CRED_WRITE_BYTES,
                "credential owner remote record differs from written bytes")
        require(os.path.isfile(owner_cache) and read_bytes(owner_cache) == CRED_WRITE_BYTES,
                "credential owner cache file differs from written bytes")
        print(f"ok {label}: cred-owner user=uid{CRED_OWNER_UID}/gid{CRED_OWNER_GID} "
              f"role=owner read=ok write=ok bytes={len(CRED_WRITE_BYTES)} remote=exact "
              "cache=exact xattr-set=1 xattr-get=1 xattr-list=1")

        with as_user(CRED_OWNER_UID, CRED_OWNER_GID, "credential policy"):
            expect_oserror(lambda: os.open(policy, os.O_RDONLY), errno.EPERM,
                           "credential owner policy file open")
            require(setxattr_call(policy, CRED_XATTR_NAME, b"v") == errno.EPERM,
                    "credential owner policy setxattr expected EPERM")
            require(getxattr_call(policy, CRED_XATTR_NAME, 64)[1] == errno.EPERM,
                    "credential owner policy getxattr expected EPERM")
            require(listxattr_call(policy, 64)[1] == errno.EPERM,
                    "credential owner policy listxattr expected EPERM")
            require(removexattr_call(policy, CRED_XATTR_NAME) == errno.EPERM,
                    "credential owner policy removexattr expected EPERM")
            policy_after = os.lstat(policy)
            require(policy_after.st_size == policy_stat.st_size and
                    policy_after.st_mode == policy_stat.st_mode and
                    policy_after.st_uid == policy_stat.st_uid and
                    policy_after.st_gid == policy_stat.st_gid and
                    policy_after.st_ino == policy_stat.st_ino,
                    "credential policy denial changed cred/policy.txt metadata")
        print(f"ok {label}: cred-policy user=uid{CRED_OWNER_UID}/gid{CRED_OWNER_GID} "
              "path=cred/policy.txt open-errno=1 setxattr-errno=1 getxattr-errno=1 "
              "listxattr-errno=1 removexattr-errno=1 unchanged=1")

        symlink_path = os.path.join(cred_dir, "xe-cred-sym")
        mknod_path = os.path.join(cred_dir, "xe-cred-mknod")
        hard_path = os.path.join(cred_dir, "xe-cred-hard")
        falloc_path = os.path.join(cred_dir, "xe-cred-falloc.bin")
        copy_path = os.path.join(cred_dir, "xe-cred-copy.bin")
        with as_user(CRED_OWNER_UID, CRED_OWNER_GID, "credential owner namespace"):
            os.symlink(b"../owned.txt", symlink_path)
            require(os.readlink(symlink_path) == "../owned.txt",
                    "credential owner symlink readlink mismatch")
            os.mknod(mknod_path, stat.S_IFREG | 0o600)
            mknod_stat = os.lstat(mknod_path)
            require(stat.S_IFMT(mknod_stat.st_mode) == stat.S_IFREG and
                    stat.S_IMODE(mknod_stat.st_mode) == 0o600 and
                    mknod_stat.st_uid == CRED_OWNER_UID and
                    mknod_stat.st_gid == CRED_OWNER_GID and mknod_stat.st_size == 0,
                    f"credential owner mknod metadata mismatch: mode={oct(mknod_stat.st_mode)} "
                    f"uid={mknod_stat.st_uid} gid={mknod_stat.st_gid}")
            os.link(mknod_path, hard_path)
            require(os.lstat(mknod_path).st_nlink == 2 and
                    os.lstat(hard_path).st_nlink == 2,
                    "credential owner hard link nlink is not 2")
            fd = os.open(falloc_path, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
            try:
                require(fallocate_call(fd, 0, 0, 4096) == 0,
                        "credential owner fallocate failed")
                require(os.fstat(fd).st_size == 4096,
                        "credential owner fallocate size is not 4096")
            finally:
                os.close(fd)
            fd_in = os.open(owned, os.O_RDONLY)
            fd_out = os.open(copy_path, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
            try:
                count, err = copy_file_range_call(fd_in, 0, fd_out, 0, 8)
                require(count == 8 and err == 0,
                        f"credential owner copy destination returned count={count} err={err}")
                require(os.pread(fd_out, 8, 0) == CRED_WRITE_BYTES[:8],
                        "credential owner copy destination bytes differ from source")
            finally:
                os.close(fd_out)
                os.close(fd_in)
            listing = sorted(os.listdir(cred_dir))
            for name in ("xe-cred-sym", "xe-cred-mknod", "xe-cred-hard",
                         "xe-cred-falloc.bin", "xe-cred-copy.bin"):
                require(name in listing,
                        f"credential owner namespace listing lacks {name}: {listing!r}")
            for path in (symlink_path, hard_path, mknod_path, falloc_path, copy_path):
                os.unlink(path)
            require(sorted(os.listdir(cred_dir)) == CRED_DIR_LISTING,
                    f"credential owner namespace cleanup left entries: "
                    f"{os.listdir(cred_dir)!r}")
        print(f"ok {label}: cred-owner-namespace user=uid{CRED_OWNER_UID}/gid{CRED_OWNER_GID} "
              "symlink=ok mknod=ok hardlink=ok fallocate=ok copy-destination=ok cleanup=1")

        ops_path = os.path.join(cred_dir, "xe-cred-ops.bin")
        ops_bytes = b"credential denied baseline\n"
        with as_user(CRED_OWNER_UID, CRED_OWNER_GID, "credential denied setup"):
            make_file(ops_path, ops_bytes, 0o644)
            fd_src = os.open(owned, os.O_RDONLY)
            fd_dst = os.open(ops_path, os.O_RDWR)
        ops_listing = sorted(os.listdir(cred_dir))
        cred_listing = sorted(os.listdir(cred))
        policy_before = os.lstat(policy)
        policy_key = (policy_before.st_size, policy_before.st_mode, policy_before.st_uid,
                      policy_before.st_gid, policy_before.st_ino)
        state_before = tree_snapshot(state_root)

        def verify_denied_unchanged(tag):
            require(tree_snapshot(state_root) == state_before,
                    f"credential {tag} requests changed remote/cache state")
            require(read_path(owned) == CRED_WRITE_BYTES,
                    f"credential {tag} requests changed cred/owned.txt bytes")
            rc, err, value = getxattr_call(owned, CRED_XATTR_NAME, 64)
            require(rc == len(CRED_XATTR_VALUE) and err == 0 and value == CRED_XATTR_VALUE,
                    f"credential {tag} requests changed cred/owned.txt xattr: "
                    f"rc={rc} err={err} value={value!r}")
            rc, err, payload = listxattr_call(owned, 4096)
            require(err == 0 and parse_xattr_names(payload) == ["user.cred"],
                    f"credential {tag} requests changed cred/owned.txt xattr list: "
                    f"err={err} payload={payload!r}")
            policy_after = os.lstat(policy)
            require((policy_after.st_size, policy_after.st_mode, policy_after.st_uid,
                     policy_after.st_gid, policy_after.st_ino) == policy_key,
                    f"credential {tag} requests changed cred/policy.txt metadata")
            require(read_path(ops_path) == ops_bytes,
                    f"credential {tag} requests changed cred/dir scratch bytes")
            require(sorted(os.listdir(cred)) == cred_listing,
                    f"credential {tag} requests changed cred listing")
            require(sorted(os.listdir(cred_dir)) == ops_listing,
                    f"credential {tag} requests changed cred/dir listing")

        def denied_round(uid, gid, role, context):
            with as_user(uid, gid, context):
                require(read_path(owned) == CRED_WRITE_BYTES,
                        f"credential {context} read mismatch")
                rc, err, value = getxattr_call(owned, CRED_XATTR_NAME, 64)
                require(rc == len(CRED_XATTR_VALUE) and err == 0 and
                        value == CRED_XATTR_VALUE,
                        f"credential {context} getxattr mismatch: rc={rc} err={err} "
                        f"value={value!r}")
                rc, err, payload = listxattr_call(owned, 4096)
                require(err == 0 and "user.cred" in parse_xattr_names(payload),
                        f"credential {context} listxattr mismatch: err={err} "
                        f"payload={payload!r}")
                set_err = setxattr_call(owned, b"user.refused", b"v")
                require(set_err == errno.EACCES,
                        f"credential {context} setxattr expected EACCES, observed {set_err}")
                remove_err = removexattr_call(owned, CRED_XATTR_NAME)
                require(remove_err == errno.EACCES,
                        f"credential {context} removexattr expected EACCES, "
                        f"observed {remove_err}")
                open_err = expect_oserror(lambda: os.open(owned, os.O_WRONLY), errno.EACCES,
                                          f"credential {context} open write")
                falloc_err = fallocate_call(fd_dst, 0, 0, 4096)
                require(falloc_err == errno.EACCES,
                        f"credential {context} fallocate expected EACCES, observed {falloc_err}")
                count, copy_err = copy_file_range_call(fd_src, 0, fd_dst, 0, 4)
                require(count == -1 and copy_err == errno.EACCES,
                        f"credential {context} copy destination expected EACCES, observed "
                        f"count={count} err={copy_err}")
                symlink_denied = os.path.join(cred, "xe-cred-denied-link")
                mknod_denied = os.path.join(cred, "xe-cred-denied-node")
                hard_denied = os.path.join(cred, "xe-cred-denied-hard")
                expect_oserror(lambda: os.symlink("owned.txt", symlink_denied), errno.EACCES,
                               f"credential {context} namespace symlink")
                expect_oserror(lambda: os.mknod(mknod_denied, stat.S_IFREG | 0o600),
                               errno.EACCES, f"credential {context} namespace mknod")
                expect_oserror(lambda: os.link(owned, hard_denied), errno.EACCES,
                               f"credential {context} namespace hardlink")
                for path in (symlink_denied, mknod_denied, hard_denied):
                    require(not os.path.exists(path),
                            f"credential {context} denied namespace left {path}")
            verify_denied_unchanged(context)
            print(f"ok {label}: cred-{role} user=uid{uid}/gid{gid} role={role} read=ok "
                  f"getxattr=ok setxattr-errno={set_err} removexattr-errno={remove_err} "
                  f"open-write-errno={open_err} fallocate-errno={falloc_err} "
                  f"copy-destination-errno={copy_err} namespace-eacces=1")

        denied_round(CRED_GROUP_UID, CRED_GROUP_GID, "group", "credential group")
        denied_round(CRED_OTHER_UID, CRED_OTHER_GID, "other", "credential other")
        verify_denied_unchanged("group and other")
        print(f"ok {label}: cred-denied state=unchanged bytes=unchanged xattrs=unchanged "
              "remote=unchanged cache=unchanged")

        os.close(fd_src)
        os.close(fd_dst)
        with as_user(CRED_OWNER_UID, CRED_OWNER_GID, "credential owner cleanup"):
            os.unlink(ops_path)
            require(removexattr_call(owned, CRED_XATTR_NAME) == 0,
                    "credential owner removexattr failed")
            rc, err, _ = getxattr_call(owned, CRED_XATTR_NAME, 64)
            require(rc == -1 and err == errno.ENODATA,
                    f"credential owner getxattr after remove expected ENODATA, observed "
                    f"rc={rc} err={err}")
            require(sorted(os.listdir(cred)) == cred_listing,
                    "credential owner cleanup changed cred listing")
            require(sorted(os.listdir(cred_dir)) == CRED_DIR_LISTING,
                    "credential owner cleanup left cred/dir entries")
        print(f"ok {label}: cred-owner-xattr-remove user=uid{CRED_OWNER_UID}/"
              f"gid{CRED_OWNER_GID} remove=1 get-missing-errno={err}")

        session.stop_and_report("privileged", validate_credentials_stats, STATS_PRINT_KEYS)
        print(f"ok {label}: suite complete")


def main():
    parser = argparse.ArgumentParser(
        description="Mounted extended-operation client verification driver")
    parser.add_argument("--mode", default="projection",
                        choices=["projection", "passthrough", "credentials"],
                        help="mounted suite mode")
    parser.add_argument("--server", required=True, help="built extended-mounted server")
    parser.add_argument("--lib-dir", default="", help="directory holding server shared libraries")
    parser.add_argument("--loader", default="", help="dynamic loader used to launch the server")
    parser.add_argument("--workdir", required=True, help="temporary local directory for the run")
    parser.add_argument("--report-out", default="", help="path to copy the server report to")
    parser.add_argument("--label", default="extended-mounted-host-projection",
                        help="ok-line evidence label")
    args = parser.parse_args()
    if args.mode not in ("projection", "passthrough", "credentials"):
        print(f"FAIL {args.label}: unsupported mode {args.mode!r}", file=sys.stderr)
        return 1
    os.umask(0)
    label = args.label
    try:
        if args.mode == "passthrough":
            run_passthrough_suite(args, label, args.workdir, args.report_out)
        elif args.mode == "credentials":
            run_credentials_suite(args, label, args.workdir, args.report_out)
        else:
            run_projection_suite(args, label, args.workdir, args.report_out)
        return 0
    except SuiteFailure as failure:
        print(f"FAIL {label}: {failure}", file=sys.stderr)
        workdir = os.path.abspath(args.workdir)
        show_diagnostics(os.path.join(workdir, "report"),
                         os.path.join(workdir, "server.log"))
        return 1
    except Exception as failure:
        print(f"FAIL {label}: unexpected error: {failure}", file=sys.stderr)
        workdir = os.path.abspath(args.workdir)
        show_diagnostics(os.path.join(workdir, "report"),
                         os.path.join(workdir, "server.log"))
        return 1


if __name__ == "__main__":
    sys.exit(main())
