#!/usr/bin/env python3
"""Client-side mounted verification driver for the writable-projection server.

Projection mode starts the built server over a temporary work directory, waits for the
machine-readable READY report, checks the deterministic fixture tree, exercises overwrite,
append, write+fsync, and truncate writes on the mounted writable file, namespace mutations
(create/mkdir/unlink/rmdir/rename/rename2), virtual ``.metadata.json`` reads, listings, snapshot
pinning, write/unlink refusal and updates, permission and policy changes on reopen with pinned
open handles and unchanged remote/cache state on denied requests, concurrent writers to distinct
files, invalidation controls, and injected errors, then stops the server with SIGTERM and verifies
the DONE clean-unmount report, STATS counters, and mountpoint absence from
/proc/self/mountinfo. A second fault-injection server session in the same driver run injects
remote put, delete, and move faults and a cache-path directory failure, verifies typed errors and
recovery, and cleanly unmounts. A third backing session in its own work directory exercises a
backing entry cache-miss fetch, kernel read-passthrough registration (or the exact unprivileged
``EPERM`` ``BLOCKED phase=backing-open`` refusal with rollback and continued userspace writes),
promotion to a writable virtual shadow, and exact write-through bytes. Every mismatch prints a
loud FAIL line and exits nonzero; a bounded wait that expires is a failure, never a skip.
"""

import argparse
import contextlib
import ctypes
import errno
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor


NOTES_PATH = "notes.txt"
NOTES_INITIAL = b"writable notes initial\n"
OVERWRITE_PAYLOAD = b"OVERWRITE:"
APPEND_PAYLOAD = b"APPENDED\n"
FSYNC_BYTE = b"~"
TRUNCATE_SIZE = 6
VIRTUAL_BYTES = b"mounted writable projection virtual file\n"
DOCS_README_BYTES = b"mounted writable projection docs readme\n"
PERM_BYTES = b"permission controlled writable file\n"
PERM_READONLY_MODE = 292
PERM_BASE_MODE = 420
PERM_WRITE_PAYLOAD = b"PERM-OK\n"
CRED_GROUP_WRITE = b"CRED-OK\n"
CRED_OWNER_UID = 1000
CRED_OWNER_GID = 100
CRED_GROUP_UID = 2000
CRED_GROUP_GID = 200
CRED_OTHER_UID = 3001
CRED_OTHER_GID = 3001
CRED_ROUND1_MODE = 416
CRED_ROUND2_MODE = 304
FAULTABLE_BYTES = b"faultable initial\n"
FAULTABLE_FAIL_PAYLOAD = b"PUTFAULT"
FAULTABLE_OK_PAYLOAD = b"PUTOK\n"
CACHEFAULT_BYTES = b"cache fault initial\n"
CACHEFAULT_FAIL_PAYLOAD = b"CACHEFAIL"
CACHEFAULT_OK_PAYLOAD = b"CACHEOK\n"
BLOB_SIZE = 64
BLOB_OVERWRITE = b"BACKING-OVERWRITE\n"
BLOB_APPEND = b"BACKING-APPEND\n"
BLOB_TRUNCATE = 32
BACKING_AFTER_PATH = "backing-after.txt"
BACKING_AFTER_BYTES = b"backing-after\n"
BACKING_NS_DIR = "backing-ns-dir"
BACKING_NS_ITEM = b"ns-item\n"
PASSTHROUGH_BACKING_INITIAL = b"backing payload for kernel passthrough\n"
PASSTHROUGH_BACKING_PATCH = b"KERNEL-PATCH"
PASSTHROUGH_VIRTUAL_BYTES = b"hello from virtual passthrough tree\n"
PASSTHROUGH_VIRTUAL_OVERWRITE = b"virtual overwrite\n"
PASSTHROUGH_VIRTUAL_APPEND = b"appended virtual line\n"
PASSTHROUGH_VIRTUAL_TRUNCATE = 8
PASSTHROUGH_FSYNC_BYTES = b"\x00" * 4096
PASSTHROUGH_NS_DIR = "pt-dir"
PASSTHROUGH_NS_FILE = "pt-file.txt"
PASSTHROUGH_NS_MOVED = "moved.txt"
PASSTHROUGH_NS_BYTES = b"pt-file payload\n"
METRIC_LATENCY_COUNT = 64
METRIC_CHUNK_SIZE = 4096
METRIC_CHUNK = bytes(range(256)) * (METRIC_CHUNK_SIZE // 256)
METRIC_THROUGHPUT_BYTES = 2 * 1024 * 1024
METRIC_THROUGHPUT_COUNT = METRIC_THROUGHPUT_BYTES // METRIC_CHUNK_SIZE
METRIC_QUANTILES = (
    ("minNs", 0, 1),
    ("p50Ns", 1, 2),
    ("p95Ns", 95, 100),
    ("p99Ns", 99, 100),
    ("maxNs", 1, 1),
)
BLOCKED_BACKING_RE = re.compile(
    r"BLOCKED phase=backing-open errno=1 detail=(.+) mountTool=fusermount3 "
    r"protocol=([0-9]+\.[0-9]+) mountpoint=(.+)")
PASSTHROUGH_STATS_KEYS = [
    "opensBacking", "opensBackingWritable", "opensVirtual", "readsBacking", "readsVirtual",
    "metadataRequests", "releases", "deniedOpens", "registerFailures", "releaseFailures",
    "writeRequests", "userspaceWrites", "backingWriteRefusals", "kernelOpens", "reuses",
    "kernelCloses", "activeEntries", "activeHandles", "closeFailures",
]
NS_CREATE_PAYLOAD = b"created payload\n"
NS_INSIDE_PAYLOAD = b"inside payload\n"
NS_RENAME_PAYLOAD = b"rename payload\n"
NS_RENAME2_PAYLOAD = b"rename2 payload\n"
CONCURRENT_WRITERS = 6
INVAL_PAYLOAD = b"invalidate payload\n"
INVAL2_PAYLOAD = b"invalidate again\n"
FAULT_DEL_PAYLOAD = b"delete me\n"
FAULT_MV_PAYLOAD = b"move me\n"
HEALTH_PAYLOAD = b"healthy\n"
ROOT_ENTRIES = [
    ".metadata.json",
    "cachefault.txt",
    "data",
    "docs",
    "faultable.txt",
    "missing-fetch.bin",
    "notes.txt",
    "perm.txt",
    "virtual.txt",
]
READY_TIMEOUT = 30.0
STOP_TIMEOUT = 30.0
STATS_KEYS = [
    "opensBacking", "opensVirtual", "readsBacking", "readsVirtual", "metadataRequests",
    "releases", "deniedOpens", "registerFailures", "releaseFailures", "controlApplied",
    "activeEntries", "activeHandles", "kernelOpens", "kernelCloses",
    "fetches", "cacheHits", "fetchFailures",
    "writeThroughs", "writeThroughFailures", "metadataLoads", "metadataPersists",
    "invalidations", "permissionRefusals", "metadataRefusals",
]
RENAME_NOREPLACE = 1
AT_FDCWD = -100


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
    return os.path.join(state_root, "cache", "users", str(uid), str(gid), *parts)


def metadata_record_path(state_root, uid, gid, directory):
    parts = [percent_encode(component) for component in list(directory) + [".metadata.json"]]
    return os.path.join(state_root, "metadata", str(uid), str(gid), *parts)


def expected_metadata_bytes(uid, gid, directory, version):
    entries = sorted([
        ("directory", directory),
        ("generated-for", f"uid={uid},gid={gid}"),
        ("metadata-version", str(version)),
    ], key=lambda pair: pair[0])
    rendered = (
        '{"version":' + str(version) + ',"entries":['
        + ",".join(f'["{key}","{value}"]' for key, value in entries)
        + "]}"
    )
    return rendered.encode("utf-8")


def expect_oserror(action, expected, description):
    try:
        action()
    except OSError as error:
        require(error.errno == expected,
                f"{description}: expected errno {expected}, observed {error.errno} ({error})")
        return error.errno
    raise SuiteFailure(f"{description}: expected errno {expected}, operation succeeded")


def quantile_ns(sorted_values, numerator, denominator):
    n = len(sorted_values)
    index = (numerator * n + denominator - 1) // denominator - 1
    if index < 0:
        index = 0
    if index >= n:
        index = n - 1
    return sorted_values[index]


def emit_metric(label, ready_fields, scope, phase, count, total_bytes, elapsed_ns,
                latencies=None, rate_mibps=None):
    require(count > 0, f"METRIC {scope} {phase} count={count} (expected positive)")
    require(total_bytes > 0, f"METRIC {scope} {phase} bytes={total_bytes} (expected positive)")
    require(elapsed_ns > 0, f"METRIC {scope} {phase} elapsedNs={elapsed_ns} (expected positive)")
    parts = [
        f"mountTool={ready_fields['mountTool']}",
        f"mountToolVersion={ready_fields['mountToolVersion']}",
        f"protocol={ready_fields['protocol']}",
        f"pump={ready_fields['pump']}",
        f"scope={scope}",
        "op=write",
        f"phase={phase}",
        f"count={count}",
        f"bytes={total_bytes}",
        f"elapsedNs={elapsed_ns}",
    ]
    if phase == "latency":
        require(latencies is not None and len(latencies) == count,
                f"METRIC {scope} latency has {len(latencies or [])} samples for count={count}")
        ordered = sorted(latencies)
        require(ordered[0] >= 0, f"METRIC {scope} latency has negative sample {ordered[0]}")
        require(ordered[-1] <= elapsed_ns,
                f"METRIC {scope} latency maxNs={ordered[-1]} exceeds elapsedNs={elapsed_ns}")
        for key, numerator, denominator in METRIC_QUANTILES:
            parts.append(f"{key}={quantile_ns(ordered, numerator, denominator)}")
    elif phase == "throughput":
        require(rate_mibps is not None and rate_mibps > 0,
                f"METRIC {scope} throughput rateMiBps={rate_mibps} (expected positive)")
        parts.append(f"rateMiBps={rate_mibps:.3f}")
    else:
        raise SuiteFailure(f"unknown METRIC phase {phase!r}")
    print(f"ok {label}: METRIC " + " ".join(parts))


def measure_userspace_writes(label, ready_fields, scope, mountpoint):
    latency_path = os.path.join(mountpoint, f"metric-{scope}-latency.bin")
    latencies = []
    total_bytes = METRIC_LATENCY_COUNT * len(METRIC_CHUNK)
    fd = os.open(latency_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o666)
    try:
        start_ns = time.monotonic_ns()
        for index in range(METRIC_LATENCY_COUNT):
            offset = index * len(METRIC_CHUNK)
            write_start = time.monotonic_ns()
            written = os.pwrite(fd, METRIC_CHUNK, offset)
            write_end = time.monotonic_ns()
            require(written == len(METRIC_CHUNK),
                    f"METRIC {scope} latency write {index} wrote {written} bytes")
            latencies.append(write_end - write_start)
        os.fsync(fd)
        end_ns = time.monotonic_ns()
    finally:
        os.close(fd)
    require(os.stat(latency_path).st_size == total_bytes,
            f"METRIC {scope} latency file size differs from {total_bytes}")
    emit_metric(label, ready_fields, scope, "latency", METRIC_LATENCY_COUNT, total_bytes,
                max(1, end_ns - start_ns), latencies=latencies)

    throughput_path = os.path.join(mountpoint, f"metric-{scope}-throughput.bin")
    total_bytes = METRIC_THROUGHPUT_COUNT * len(METRIC_CHUNK)
    fd = os.open(throughput_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o666)
    try:
        start_ns = time.monotonic_ns()
        for index in range(METRIC_THROUGHPUT_COUNT):
            offset = index * len(METRIC_CHUNK)
            written = os.pwrite(fd, METRIC_CHUNK, offset)
            require(written == len(METRIC_CHUNK),
                    f"METRIC {scope} throughput write {index} wrote {written} bytes")
        os.fsync(fd)
        end_ns = time.monotonic_ns()
    finally:
        os.close(fd)
    require(os.stat(throughput_path).st_size == total_bytes,
            f"METRIC {scope} throughput file size differs from {total_bytes}")
    elapsed_ns = max(1, end_ns - start_ns)
    rate_mibps = total_bytes * 1_000_000_000 / (elapsed_ns * 1024 * 1024)
    emit_metric(label, ready_fields, scope, "throughput", METRIC_THROUGHPUT_COUNT,
                total_bytes, elapsed_ns, rate_mibps=rate_mibps)


def measure_kernel_passthrough_writes(label, ready_fields, fd, expected_bytes):
    payload = expected_bytes
    payload_len = len(payload)
    latencies = []
    count = METRIC_LATENCY_COUNT
    total_bytes = count * payload_len
    start_ns = time.monotonic_ns()
    for index in range(count):
        write_start = time.monotonic_ns()
        written = os.pwrite(fd, payload, 0)
        write_end = time.monotonic_ns()
        require(written == payload_len,
                f"METRIC kernel-passthrough latency write {index} wrote {written} bytes")
        latencies.append(write_end - write_start)
    os.fsync(fd)
    end_ns = time.monotonic_ns()
    emit_metric(label, ready_fields, "kernel-passthrough", "latency", count, total_bytes,
                max(1, end_ns - start_ns), latencies=latencies)

    count = max(1, (METRIC_THROUGHPUT_BYTES + payload_len - 1) // payload_len)
    total_bytes = count * payload_len
    start_ns = time.monotonic_ns()
    for index in range(count):
        written = os.pwrite(fd, payload, 0)
        require(written == payload_len,
                f"METRIC kernel-passthrough throughput write {index} wrote {written} bytes")
    os.fsync(fd)
    end_ns = time.monotonic_ns()
    elapsed_ns = max(1, end_ns - start_ns)
    rate_mibps = total_bytes * 1_000_000_000 / (elapsed_ns * 1024 * 1024)
    emit_metric(label, ready_fields, "kernel-passthrough", "throughput", count,
                total_bytes, elapsed_ns, rate_mibps=rate_mibps)


def counter_delta(before, after, key):
    return int(after[key]) - int(before[key])


def no_temp_files(root):
    for current, _dirs, files in os.walk(root):
        for name in files:
            if name.endswith(".~tmp"):
                return False
    return True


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


def renameat2(source, destination, flags):
    libc = ctypes.CDLL(None, use_errno=True)
    libc.renameat2.argtypes = [
        ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint,
    ]
    libc.renameat2.restype = ctypes.c_int
    rc = libc.renameat2(
        AT_FDCWD, os.fsencode(source), AT_FDCWD, os.fsencode(destination), flags)
    if rc != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), source, None, destination)


def wait_for_ready(proc, report_path, server_log):
    deadline = time.monotonic() + READY_TIMEOUT
    while time.monotonic() < deadline:
        lines = read_lines(report_path)
        for line in lines:
            if line.startswith("BLOCKED "):
                raise SuiteFailure(f"server reported blocker instead of READY: {line}")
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


def validate_common_stats(fields):
    for key in STATS_KEYS:
        value = fields.get(key, "")
        require(re.fullmatch(r"[0-9]+", value) is not None,
                f"STATS {key}={value!r} is not numeric")
    require(fields["opensBacking"] == "0",
            f"STATS opensBacking={fields['opensBacking']} (expected 0)")
    require(fields["readsBacking"] == "0",
            f"STATS readsBacking={fields['readsBacking']} (expected 0)")
    require(fields["registerFailures"] == "0",
            f"STATS registerFailures={fields['registerFailures']} (expected 0)")
    require(fields["releaseFailures"] == "0",
            f"STATS releaseFailures={fields['releaseFailures']} (expected 0)")
    require(int(fields["opensVirtual"]) >= 1,
            f"STATS opensVirtual={fields['opensVirtual']} (expected >= 1)")
    require(int(fields["readsVirtual"]) >= 1,
            f"STATS readsVirtual={fields['readsVirtual']} (expected >= 1)")
    require(int(fields["releases"]) >= 1,
            f"STATS releases={fields['releases']} (expected >= 1)")
    require(fields["activeEntries"] == "0",
            f"STATS activeEntries={fields['activeEntries']} (expected 0)")
    require(fields["activeHandles"] == "0",
            f"STATS activeHandles={fields['activeHandles']} (expected 0)")


def validate_stats(stats_line):
    fields = parse_kv(stats_line)
    validate_common_stats(fields)
    require(int(fields["writeThroughs"]) >= 4,
            f"STATS writeThroughs={fields['writeThroughs']} (expected >= 4)")
    require(fields["writeThroughFailures"] == "0",
            f"STATS writeThroughFailures={fields['writeThroughFailures']} (expected 0)")
    require(int(fields["fetches"]) >= 1,
            f"STATS fetches={fields['fetches']} (expected >= 1)")
    require(int(fields["fetchFailures"]) >= 1,
            f"STATS fetchFailures={fields['fetchFailures']} (expected >= 1)")
    require(int(fields["metadataLoads"]) >= 1,
            f"STATS metadataLoads={fields['metadataLoads']} (expected >= 1)")
    require(int(fields["metadataPersists"]) >= 1,
            f"STATS metadataPersists={fields['metadataPersists']} (expected >= 1)")
    require(int(fields["invalidations"]) >= 1,
            f"STATS invalidations={fields['invalidations']} (expected >= 1)")
    require(int(fields["permissionRefusals"]) >= 1,
            f"STATS permissionRefusals={fields['permissionRefusals']} (expected >= 1)")
    require(int(fields["metadataRefusals"]) >= 1,
            f"STATS metadataRefusals={fields['metadataRefusals']} (expected >= 1)")
    require(int(fields["controlApplied"]) >= 10,
            f"STATS controlApplied={fields['controlApplied']} (expected >= 10)")
    return fields


def validate_fault_stats(stats_line):
    fields = parse_kv(stats_line)
    validate_common_stats(fields)
    require(int(fields["writeThroughFailures"]) >= 4,
            f"STATS writeThroughFailures={fields['writeThroughFailures']} (expected >= 4)")
    require(int(fields["writeThroughs"]) >= 1,
            f"STATS writeThroughs={fields['writeThroughs']} (expected >= 1)")
    require(int(fields["controlApplied"]) >= 5,
            f"STATS controlApplied={fields['controlApplied']} (expected >= 5)")
    return fields


def blob_payload():
    return bytes((index * 7 + 3) % 251 for index in range(BLOB_SIZE))


def validate_backing_stats(stats_line, branch):
    fields = parse_kv(stats_line)
    for key in STATS_KEYS:
        value = fields.get(key, "")
        require(re.fullmatch(r"[0-9]+", value) is not None,
                f"STATS {key}={value!r} is not numeric")
    require(fields["activeEntries"] == "0",
            f"STATS activeEntries={fields['activeEntries']} (expected 0)")
    require(fields["activeHandles"] == "0",
            f"STATS activeHandles={fields['activeHandles']} (expected 0)")
    require(fields["releaseFailures"] == "0",
            f"STATS releaseFailures={fields['releaseFailures']} (expected 0)")
    require(fields["readsBacking"] == "0",
            f"STATS readsBacking={fields['readsBacking']} (expected 0: kernel passthrough "
            "serves backing reads and userspace must not fall back)")
    require(fields["writeThroughFailures"] == "0",
            f"STATS writeThroughFailures={fields['writeThroughFailures']} (expected 0)")
    require(fields["fetchFailures"] == "0",
            f"STATS fetchFailures={fields['fetchFailures']} (expected 0)")
    require(int(fields["writeThroughs"]) >= 5,
            f"STATS writeThroughs={fields['writeThroughs']} (expected >= 5)")
    require(int(fields["fetches"]) >= 2,
            f"STATS fetches={fields['fetches']} (expected >= 2)")
    require(int(fields["cacheHits"]) >= 1,
            f"STATS cacheHits={fields['cacheHits']} (expected >= 1)")
    require(int(fields["invalidations"]) >= 1,
            f"STATS invalidations={fields['invalidations']} (expected >= 1)")
    require(int(fields["opensVirtual"]) >= 1,
            f"STATS opensVirtual={fields['opensVirtual']} (expected >= 1)")
    require(int(fields["readsVirtual"]) >= 1,
            f"STATS readsVirtual={fields['readsVirtual']} (expected >= 1)")
    require(int(fields["releases"]) >= 1,
            f"STATS releases={fields['releases']} (expected >= 1)")
    if branch == "blocked":
        require(fields["opensBacking"] == "0",
                f"STATS opensBacking={fields['opensBacking']} (expected 0 on blocked host)")
        require(int(fields["registerFailures"]) >= 1,
                f"STATS registerFailures={fields['registerFailures']} (expected >= 1)")
        require(fields["kernelOpens"] == "0",
                f"STATS kernelOpens={fields['kernelOpens']} (expected 0 on blocked host)")
        require(fields["kernelCloses"] == "0",
                f"STATS kernelCloses={fields['kernelCloses']} (expected 0 on blocked host)")
    elif branch == "privileged":
        require(int(fields["opensBacking"]) >= 1,
                f"STATS opensBacking={fields['opensBacking']} (expected >= 1)")
        require(int(fields["kernelOpens"]) >= 1,
                f"STATS kernelOpens={fields['kernelOpens']} (expected >= 1)")
        require(fields["kernelCloses"] == fields["kernelOpens"],
                f"STATS kernelCloses={fields['kernelCloses']} != kernelOpens="
                f"{fields['kernelOpens']}")
        require(fields["registerFailures"] == "0",
                f"STATS registerFailures={fields['registerFailures']} (expected 0)")
    else:
        raise SuiteFailure(f"unknown backing branch {branch!r}")
    return fields


def validate_credentials_stats(stats_line):
    fields = parse_kv(stats_line)
    for key in STATS_KEYS:
        value = fields.get(key, "")
        require(re.fullmatch(r"[0-9]+", value) is not None,
                f"STATS {key}={value!r} is not numeric")
    for key in ("activeEntries", "activeHandles", "releaseFailures", "opensBacking",
                "readsBacking", "registerFailures"):
        require(fields[key] == "0",
                f"STATS {key}={fields[key]} (expected 0)")
    require(int(fields["opensVirtual"]) >= 1,
            f"STATS opensVirtual={fields['opensVirtual']} (expected >= 1)")
    require(int(fields["readsVirtual"]) >= 1,
            f"STATS readsVirtual={fields['readsVirtual']} (expected >= 1)")
    require(int(fields["releases"]) >= 1,
            f"STATS releases={fields['releases']} (expected >= 1)")
    require(int(fields["permissionRefusals"]) >= 1,
            f"STATS permissionRefusals={fields['permissionRefusals']} (expected >= 1)")
    require(int(fields["writeThroughs"]) >= 2,
            f"STATS writeThroughs={fields['writeThroughs']} (expected >= 2)")
    require(fields["writeThroughFailures"] == "0",
            f"STATS writeThroughFailures={fields['writeThroughFailures']} (expected 0)")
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


class ControlChannel:
    def __init__(self, control_path, report_path, mountpoint, label):
        self.control_path = control_path
        self.report_path = report_path
        self.mountpoint = mountpoint
        self.label = label
        self.seq = 0

    def apply(self, command, expected_detail=None):
        self.seq += 1
        with open(self.control_path, "w", encoding="utf-8") as handle:
            handle.write(command + "\n")
        magic = os.path.join(self.mountpoint, f".control-apply-{self.seq}")
        try:
            os.lstat(magic)
        except OSError:
            pass
        expected = expected_detail or command.split()[0]
        control_prefix = f"CONTROL seq={self.seq} "
        counters_prefix = f"COUNTERS seq={self.seq} "
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            lines = read_lines(self.report_path)
            control_line = find_line(lines, control_prefix)
            if control_line is not None:
                fields = parse_kv(control_line)
                require(fields.get("status") == "ok",
                        f"control command {command!r} failed with detail="
                        f"{fields.get('detail')!r}")
                require(fields.get("detail") == expected,
                        f"control command {command!r} detail={fields.get('detail')!r} "
                        f"!= expected {expected!r}")
                if expected == "counters":
                    counters_line = find_line(lines, counters_prefix)
                    require(counters_line is not None,
                            f"control counters seq={self.seq} emitted no COUNTERS line")
                    return parse_kv(counters_line)
                return fields.get("detail")
            time.sleep(0.02)
        raise SuiteFailure(f"control command {command!r} (seq={self.seq}) produced no CONTROL line")


class MountedServer:
    def __init__(self, args, label, workdir, report_out, seed_fn=None, mode="projection"):
        self.args = args
        self.label = label
        self.workdir = os.path.abspath(workdir)
        self.report_out = report_out
        self.seed_fn = seed_fn
        self.mode = mode
        self.uid = os.getuid()
        self.gid = os.getgid()
        self.mountpoint = os.path.join(self.workdir, "mnt")
        self.state_root = os.path.join(self.workdir, "state")
        self.cache_root = os.path.join(self.state_root, "cache")
        self.remote_scope = os.path.join(self.state_root, "remote", str(self.uid), str(self.gid))
        self.metadata_scope = os.path.join(
            self.state_root, "metadata", str(self.uid), str(self.gid))
        self.backing_path = os.path.join(self.workdir, "backing.txt")
        self.control_path = os.path.join(self.workdir, "control")
        self.report_path = os.path.join(self.workdir, "report")
        self.server_log = os.path.join(self.workdir, "server.log")
        self.proc = None
        self.log_handle = None
        self.ready_fields = None

    def prepare(self):
        os.makedirs(self.mountpoint, exist_ok=True)
        if self.mode == "projection":
            os.makedirs(self.cache_root, exist_ok=True)
            os.makedirs(self.remote_scope, exist_ok=True)
            os.makedirs(self.metadata_scope, exist_ok=True)
            with open(self.control_path, "w", encoding="utf-8"):
                pass
            os.chmod(self.control_path, 0o666)
        for stale in [self.report_path, self.server_log]:
            if os.path.exists(stale):
                os.unlink(stale)
        if self.seed_fn is not None:
            self.seed_fn(self)

    def seed_notes(self):
        with open(remote_path(self.state_root, self.uid, self.gid, [NOTES_PATH]), "wb") as handle:
            handle.write(NOTES_INITIAL)

    def seed_blob(self):
        target = remote_path(self.state_root, self.uid, self.gid, ["data", "blob"])
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "wb") as handle:
            handle.write(blob_payload())

    def seed_metadata(self, directory, version):
        target = metadata_record_path(self.state_root, self.uid, self.gid, directory)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "w", encoding="utf-8") as handle:
            handle.write(f"{version}\n")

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
        if self.args.lib_dir:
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
                self.control_path, self.report_path,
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

    def stop_and_report(self, stats_validator, stats_keys=STATS_KEYS):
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
        stats_fields = stats_validator(stats_line)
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


def verify_triple(session, mount_path, components, expected):
    require(read_bytes(mount_path) == expected,
            f"mounted bytes differ for {components}: observed {read_bytes(mount_path)!r}, "
            f"expected {expected!r}")
    remote = remote_path(session.state_root, session.uid, session.gid, components)
    require(read_bytes(remote) == expected,
            f"remote bytes differ for {components}: observed {read_bytes(remote)!r}, "
            f"expected {expected!r}")
    cache = cache_path(session.state_root, session.uid, session.gid, components)
    require(read_bytes(cache) == expected,
            f"cache bytes differ for {components}: observed {read_bytes(cache)!r}, "
            f"expected {expected!r}")


def run_main_suite(args, label, workdir, report_out):
    uid = os.getuid()
    gid = os.getgid()
    def seed(session):
        session.seed_notes()
        session.seed_blob()
        session.seed_metadata(["docs"], 1)

    with MountedServer(args, label, workdir, report_out, seed_fn=seed) as session:
        mountpoint = session.mountpoint
        state_root = session.state_root
        cache_root = session.cache_root
        channel = ControlChannel(
            session.control_path, session.report_path, mountpoint, label)
        notes_mount = os.path.join(mountpoint, NOTES_PATH)
        remote_notes = remote_path(state_root, uid, gid, [NOTES_PATH])
        cache_notes = cache_path(state_root, uid, gid, [NOTES_PATH])

        virtual_actual = read_bytes(os.path.join(mountpoint, "virtual.txt"))
        require(virtual_actual == VIRTUAL_BYTES,
                f"virtual.txt bytes differ: observed {virtual_actual!r}")
        print(f"ok {label}: virtual path=virtual.txt bytes={len(virtual_actual)} exact=1")

        initial_actual = read_bytes(notes_mount)
        require(initial_actual == NOTES_INITIAL,
                f"notes.txt initial bytes differ: observed {initial_actual!r}")
        print(f"ok {label}: writable-initial path={NOTES_PATH} "
              f"bytes={len(initial_actual)} exact=1")

        def verify_notes(expected, op):
            mounted_bytes = read_bytes(notes_mount)
            require(mounted_bytes == expected,
                    f"{op}: mounted notes.txt bytes differ: observed {mounted_bytes!r}, "
                    f"expected {expected!r}")
            remote_bytes = read_bytes(remote_notes)
            require(remote_bytes == expected,
                    f"{op}: remote notes.txt bytes differ: observed {remote_bytes!r}, "
                    f"expected {expected!r}")
            cache_bytes = read_bytes(cache_notes)
            require(cache_bytes == expected,
                    f"{op}: cache notes.txt bytes differ: observed {cache_bytes!r}, "
                    f"expected {expected!r}")
            print(f"ok {label}: write-through op={op} path={NOTES_PATH} "
                  f"bytes={len(expected)} remote=exact cache=exact")

        expected = OVERWRITE_PAYLOAD + NOTES_INITIAL[len(OVERWRITE_PAYLOAD):]
        with open(notes_mount, "r+b") as handle:
            handle.seek(0)
            handle.write(OVERWRITE_PAYLOAD)
            handle.flush()
        verify_notes(expected, "overwrite")

        expected = expected + APPEND_PAYLOAD
        with open(notes_mount, "ab") as handle:
            handle.write(APPEND_PAYLOAD)
            handle.flush()
            os.fsync(handle.fileno())
        print(f"ok {label}: fsync op=append path={NOTES_PATH} result=ok")
        verify_notes(expected, "append")

        expected = FSYNC_BYTE + expected[1:]
        with open(notes_mount, "r+b") as handle:
            handle.seek(0)
            handle.write(FSYNC_BYTE)
            handle.flush()
            os.fsync(handle.fileno())
        print(f"ok {label}: fsync op=write path={NOTES_PATH} result=ok")
        verify_notes(expected, "fsync")

        expected = expected[:TRUNCATE_SIZE]
        with open(notes_mount, "r+b") as handle:
            os.ftruncate(handle.fileno(), TRUNCATE_SIZE)
            handle.flush()
            os.fsync(handle.fileno())
        verify_notes(expected, "truncate")

        # Fixture tree listing and virtual fixtures.
        root_entries = sorted(os.listdir(mountpoint))
        require(root_entries == sorted(ROOT_ENTRIES),
                f"root listing mismatch: observed {root_entries!r}, "
                f"expected {sorted(ROOT_ENTRIES)!r}")
        docs_entries = sorted(os.listdir(os.path.join(mountpoint, "docs")))
        require(docs_entries == [".metadata.json", "readme.txt"],
                f"docs listing mismatch: observed {docs_entries!r}")
        data_entries = sorted(os.listdir(os.path.join(mountpoint, "data")))
        require(data_entries == [".metadata.json", "blob"],
                f"data listing mismatch: observed {data_entries!r}")
        print(f"ok {label}: fixture root={len(root_entries)} docs={len(docs_entries)} "
              f"data={len(data_entries)}")
        docs_readme = read_bytes(os.path.join(mountpoint, "docs", "readme.txt"))
        require(docs_readme == DOCS_README_BYTES,
                f"docs/readme.txt bytes differ: observed {docs_readme!r}")
        print(f"ok {label}: fixture path=docs/readme.txt bytes={len(docs_readme)} exact=1")
        blob_stat = os.stat(os.path.join(mountpoint, "data", "blob"))
        require(blob_stat.st_size == BLOB_SIZE,
                f"data/blob size {blob_stat.st_size} != {BLOB_SIZE}")
        print(f"ok {label}: fixture path=data/blob size={blob_stat.st_size} kind=file")

        # Namespace mutations: create, mkdir, create inside, unlink, rmdir, rename, rename2.
        ns_create_name = "ns-create.txt"
        ns_create_mount = os.path.join(mountpoint, ns_create_name)
        with open(ns_create_mount, "wb") as handle:
            handle.write(NS_CREATE_PAYLOAD)
            handle.flush()
            os.fsync(handle.fileno())
        verify_triple(session, ns_create_mount, [ns_create_name], NS_CREATE_PAYLOAD)
        print(f"ok {label}: namespace op=create path={ns_create_name} "
              f"bytes={len(NS_CREATE_PAYLOAD)} remote=exact cache=exact")

        ns_dir_path = os.path.join(mountpoint, "ns-dir")
        os.mkdir(ns_dir_path)
        require(os.path.isdir(ns_dir_path), "mkdir did not create ns-dir")
        print(f"ok {label}: namespace op=mkdir path=ns-dir dir=1")

        ns_inside_name = "ns-dir/inside.txt"
        ns_inside_mount = os.path.join(mountpoint, "ns-dir", "inside.txt")
        with open(ns_inside_mount, "wb") as handle:
            handle.write(NS_INSIDE_PAYLOAD)
            handle.flush()
            os.fsync(handle.fileno())
        verify_triple(session, ns_inside_mount, ["ns-dir", "inside.txt"], NS_INSIDE_PAYLOAD)
        print(f"ok {label}: namespace op=create path={ns_inside_name} "
              f"bytes={len(NS_INSIDE_PAYLOAD)} remote=exact cache=exact")

        os.unlink(ns_inside_mount)
        require(not os.path.exists(ns_inside_mount), "unlink left ns-dir/inside.txt visible")
        require(not os.path.exists(remote_path(state_root, uid, gid, ["ns-dir", "inside.txt"])),
                "unlink left remote ns-dir/inside.txt")
        require(not os.path.exists(cache_path(state_root, uid, gid, ["ns-dir", "inside.txt"])),
                "unlink left cache ns-dir/inside.txt")
        print(f"ok {label}: namespace op=unlink path={ns_inside_name} "
              f"remote=absent cache=absent mount=absent")

        os.rmdir(ns_dir_path)
        require(not os.path.exists(ns_dir_path), "rmdir left ns-dir visible")
        print(f"ok {label}: namespace op=rmdir path=ns-dir mount=absent")

        ns_rename_src = os.path.join(mountpoint, "ns-rename-src.txt")
        ns_rename_dst = os.path.join(mountpoint, "ns-rename-dst.txt")
        with open(ns_rename_src, "wb") as handle:
            handle.write(NS_RENAME_PAYLOAD)
            handle.flush()
            os.fsync(handle.fileno())
        os.rename(ns_rename_src, ns_rename_dst)
        require(not os.path.exists(ns_rename_src), "rename left source visible")
        require(not os.path.exists(remote_path(state_root, uid, gid, ["ns-rename-src.txt"])),
                "rename left old remote record")
        require(not os.path.exists(cache_path(state_root, uid, gid, ["ns-rename-src.txt"])),
                "rename left old cache file")
        verify_triple(session, ns_rename_dst, ["ns-rename-dst.txt"], NS_RENAME_PAYLOAD)
        print(f"ok {label}: namespace op=rename path=ns-rename-dst.txt "
              f"bytes={len(NS_RENAME_PAYLOAD)} old-remote=absent new-remote=exact cache=exact")

        ns_rename2_src = os.path.join(mountpoint, "ns-rename2-src.txt")
        ns_rename2_dst = os.path.join(mountpoint, "ns-rename2-dst.txt")
        with open(ns_rename2_src, "wb") as handle:
            handle.write(NS_RENAME2_PAYLOAD)
            handle.flush()
            os.fsync(handle.fileno())
        renameat2(ns_rename2_src, ns_rename2_dst, RENAME_NOREPLACE)
        require(not os.path.exists(ns_rename2_src), "rename2 left source visible")
        require(not os.path.exists(remote_path(state_root, uid, gid, ["ns-rename2-src.txt"])),
                "rename2 left old remote record")
        require(not os.path.exists(cache_path(state_root, uid, gid, ["ns-rename2-src.txt"])),
                "rename2 left old cache file")
        verify_triple(session, ns_rename2_dst, ["ns-rename2-dst.txt"], NS_RENAME2_PAYLOAD)
        print(f"ok {label}: namespace op=rename2 path=ns-rename2-dst.txt "
              f"bytes={len(NS_RENAME2_PAYLOAD)} old-remote=absent new-remote=exact cache=exact")

        # Virtual .metadata.json: listing, read, snapshot pinning, update, refusal, faults.
        meta_mount = os.path.join(mountpoint, "docs", ".metadata.json")
        meta_cache = cache_path(state_root, uid, gid, ["docs", ".metadata.json"])
        expected_v1 = expected_metadata_bytes(uid, gid, "docs", 1)
        expected_v2 = expected_metadata_bytes(uid, gid, "docs", 2)
        docs_entries = sorted(os.listdir(os.path.join(mountpoint, "docs")))
        require(docs_entries == [".metadata.json", "readme.txt"],
                f"docs metadata readdir mismatch: observed {docs_entries!r}")
        print(f"ok {label}: metadata-readdir path=docs entries={len(docs_entries)} "
              f"has-metadata=1")
        meta_v1 = read_bytes(meta_mount)
        require(meta_v1 == expected_v1,
                f"docs/.metadata.json v1 bytes {meta_v1!r} != {expected_v1!r}")
        require(read_bytes(meta_cache) == expected_v1,
                "docs/.metadata.json v1 cache bytes mismatch")
        print(f"ok {label}: metadata path=docs/.metadata.json version=1 "
              f"bytes={len(expected_v1)} cache=exact")

        old_fd = os.open(meta_mount, os.O_RDONLY)
        old_read1 = os.read(old_fd, 4096)
        require(old_read1 == expected_v1, "old metadata handle v1 read mismatch")
        channel.apply("metadata docs 2", "metadata")
        require(not os.path.exists(meta_cache),
                "metadata update left stale metadata cache file")
        new_fd = os.open(meta_mount, os.O_RDONLY)
        new_read = os.read(new_fd, 4096)
        os.close(new_fd)
        require(new_read == expected_v2,
                f"new metadata open bytes {new_read!r} != {expected_v2!r}")
        require(read_bytes(meta_cache) == expected_v2,
                "metadata v2 cache bytes mismatch after new open")
        os.lseek(old_fd, 0, os.SEEK_SET)
        old_read2 = os.read(old_fd, 4096)
        os.close(old_fd)
        require(old_read2 == expected_v1,
                f"pinned metadata handle changed after update: {old_read2!r}")
        print(f"ok {label}: metadata-snapshot path=docs/.metadata.json old-version=1 "
              f"old-bytes={len(expected_v1)} pinned=1 new-version=2 "
              f"new-bytes={len(expected_v2)} cache=exact")

        before = channel.apply("counters", "counters")
        write_err = expect_oserror(
            lambda: os.open(meta_mount, os.O_WRONLY), errno.EROFS, "metadata write open")
        unlink_err = expect_oserror(
            lambda: os.unlink(meta_mount), errno.EROFS, "metadata unlink")
        after = channel.apply("counters", "counters")
        metadata_refusals_delta = counter_delta(before, after, "metadataRefusals")
        require(metadata_refusals_delta == 1,
                f"metadataRefusals delta {metadata_refusals_delta} != 1")
        require(read_bytes(meta_cache) == expected_v2,
                "metadata refusal changed cache bytes")
        print(f"ok {label}: metadata-refusal path=docs/.metadata.json "
              f"write-errno={write_err} unlink-errno={unlink_err} "
              f"metadataRefusals-delta={metadata_refusals_delta} cache=unchanged")

        before = channel.apply("counters", "counters")
        channel.apply("fault metadata io", "fault")
        fault_err = expect_oserror(
            lambda: os.open(meta_mount, os.O_RDONLY), errno.EIO, "metadata fault open")
        channel.apply("fault-clear metadata", "fault-clear")
        after = channel.apply("counters", "counters")
        loads_delta = counter_delta(before, after, "metadataLoads")
        persists_delta = counter_delta(before, after, "metadataPersists")
        require(loads_delta >= 1, f"metadata fault loads delta {loads_delta} < 1")
        require(persists_delta == 0,
                f"metadata fault persists delta {persists_delta} != 0")
        require(read_bytes(meta_cache) == expected_v2,
                "metadata fault changed cache bytes")
        require(read_bytes(meta_mount) == expected_v2,
                "metadata did not recover after fault clear")
        print(f"ok {label}: metadata-fault path=docs/.metadata.json errno={fault_err} "
              f"loads-delta={loads_delta} persists-delta={persists_delta} recovered=1")

        before = channel.apply("counters", "counters")
        channel.apply("policy-deny docs/.metadata.json perm", "policy-deny")
        deny_err = expect_oserror(
            lambda: os.open(meta_mount, os.O_RDONLY), errno.EPERM, "metadata policy deny")
        after = channel.apply("counters", "counters")
        loads_delta = counter_delta(before, after, "metadataLoads")
        require(loads_delta == 0, f"metadata policy deny loads delta {loads_delta} != 0")
        require(counter_delta(before, after, "permissionRefusals") >= 1,
                "metadata policy deny did not increment permissionRefusals")
        channel.apply("policy-mode docs/.metadata.json", "policy-mode")
        require(read_bytes(meta_mount) == expected_v2,
                "metadata did not recover after policy-mode restore")
        print(f"ok {label}: metadata-policy path=docs/.metadata.json deny-errno={deny_err} "
              f"loads-delta=0 recovered=1")

        # Permissions and policy changes on reopen with a pinned read handle.
        perm_mount = os.path.join(mountpoint, "perm.txt")
        perm_remote = remote_path(state_root, uid, gid, ["perm.txt"])
        perm_cache = cache_path(state_root, uid, gid, ["perm.txt"])
        base_perm = read_bytes(perm_mount)
        require(base_perm == PERM_BYTES,
                f"perm.txt base bytes {base_perm!r} != {PERM_BYTES!r}")
        print(f"ok {label}: perm path=perm.txt base-bytes={len(base_perm)} exact=1")
        pinned_fd = os.open(perm_mount, os.O_RDONLY)
        pinned_initial = os.read(pinned_fd, 4096)
        require(pinned_initial == PERM_BYTES, "pinned perm.txt initial read mismatch")
        channel.apply(f"entry-perm perm.txt {PERM_READONLY_MODE} 0 0", "entry-perm")
        before = channel.apply("counters", "counters")
        fresh_read = read_bytes(perm_mount)
        require(fresh_read == PERM_BYTES,
                f"perm.txt read-only mode read bytes {fresh_read!r} != {PERM_BYTES!r}")
        write_err = expect_oserror(
            lambda: os.open(perm_mount, os.O_WRONLY), errno.EACCES, "perm mode write open")
        after = channel.apply("counters", "counters")
        denied_delta = counter_delta(before, after, "deniedOpens")
        permission_delta = counter_delta(before, after, "permissionRefusals")
        require(denied_delta >= 1, f"perm mode denial deniedOpens delta {denied_delta} < 1")
        require(permission_delta >= 1,
                f"perm mode denial permissionRefusals delta {permission_delta} < 1")
        require(not os.path.exists(perm_remote), "denied perm write created remote record")
        require(not os.path.exists(perm_cache), "denied perm write created cache file")
        print(f"ok {label}: perm-mode path=perm.txt mode={PERM_READONLY_MODE} read=ok "
              f"write-errno={write_err} deniedOpens-delta={denied_delta} "
              f"permissionRefusals-delta={permission_delta} remote=unchanged cache=unchanged")

        before = channel.apply("counters", "counters")
        channel.apply("policy-deny perm.txt perm", "policy-deny")
        deny_err = expect_oserror(
            lambda: os.open(perm_mount, os.O_RDONLY), errno.EPERM, "perm policy deny read")
        after = channel.apply("counters", "counters")
        require(counter_delta(before, after, "permissionRefusals") >= 1,
                "perm policy denial did not increment permissionRefusals")
        os.lseek(pinned_fd, 0, os.SEEK_SET)
        pinned_after_deny = os.read(pinned_fd, 4096)
        require(pinned_after_deny == PERM_BYTES,
                "pinned perm.txt handle changed after policy denial")
        require(not os.path.exists(perm_remote), "denied perm policy read created remote record")
        require(not os.path.exists(perm_cache), "denied perm policy read created cache file")
        print(f"ok {label}: perm-policy path=perm.txt deny-errno={deny_err} pinned=1 "
              f"remote=unchanged cache=unchanged")

        channel.apply("policy-allow perm.txt", "policy-allow")
        fd = os.open(perm_mount, os.O_WRONLY)
        os.write(fd, PERM_WRITE_PAYLOAD)
        os.fsync(fd)
        os.close(fd)
        expected_perm = PERM_WRITE_PAYLOAD + PERM_BYTES[len(PERM_WRITE_PAYLOAD):]
        mounted_perm = read_bytes(perm_mount)
        require(mounted_perm == expected_perm,
                f"perm-allow mounted bytes {mounted_perm!r} != {expected_perm!r}")
        require(read_bytes(perm_remote) == expected_perm, "perm-allow remote bytes mismatch")
        require(read_bytes(perm_cache) == expected_perm, "perm-allow cache bytes mismatch")
        os.lseek(pinned_fd, 0, os.SEEK_SET)
        pinned_after_write = os.read(pinned_fd, 4096)
        os.close(pinned_fd)
        require(pinned_after_write == PERM_BYTES,
                "pinned perm.txt read handle changed after write")
        print(f"ok {label}: perm-allow path=perm.txt write=ok bytes={len(expected_perm)} "
              f"remote=exact cache=exact pinned=1")

        channel.apply("policy-mode perm.txt", "policy-mode")
        channel.apply(f"entry-perm perm.txt {PERM_BASE_MODE} 0 0", "entry-perm")
        restored_perm = read_bytes(perm_mount)
        require(restored_perm == expected_perm,
                f"perm restore bytes {restored_perm!r} != {expected_perm!r}")
        restored_mode = os.stat(perm_mount).st_mode & 0o777
        require(restored_mode == PERM_BASE_MODE,
                f"perm restore mode {oct(restored_mode)} != {oct(PERM_BASE_MODE)}")
        print(f"ok {label}: perm-restore path=perm.txt mode={PERM_BASE_MODE} read-exact=1")

        # Missing remote fetch on a backing write-intent open returns ENOENT.
        missing_mount = os.path.join(mountpoint, "missing-fetch.bin")
        missing_cache = cache_path(state_root, uid, gid, ["missing-fetch.bin"])
        channel.apply("policy-allow missing-fetch.bin", "policy-allow")
        before = channel.apply("counters", "counters")
        fetch_err = expect_oserror(
            lambda: os.open(missing_mount, os.O_WRONLY), errno.ENOENT, "missing fetch open")
        after = channel.apply("counters", "counters")
        fetches_delta = counter_delta(before, after, "fetches")
        fetch_failures_delta = counter_delta(before, after, "fetchFailures")
        require(fetches_delta == 1, f"missing fetch fetches delta {fetches_delta} != 1")
        require(fetch_failures_delta == 1,
                f"missing fetch fetchFailures delta {fetch_failures_delta} != 1")
        require(not os.path.exists(missing_cache), "missing fetch created cache file")
        print(f"ok {label}: error op=fetch-missing path=missing-fetch.bin "
              f"errno={fetch_err} fetches-delta={fetches_delta} "
              f"fetchFailures-delta={fetch_failures_delta} cache=absent")

        # Concurrent writers to distinct files with exact remote and cache bytes.
        payloads = {
            f"conc-{index}.txt": f"concurrent writer {index}\n".encode("utf-8")
            for index in range(CONCURRENT_WRITERS)
        }

        def write_one(item):
            name, payload = item
            path = os.path.join(mountpoint, name)
            with open(path, "wb") as handle:
                handle.write(payload)
                handle.flush()
                os.fsync(handle.fileno())

        with ThreadPoolExecutor(max_workers=CONCURRENT_WRITERS) as pool:
            futures = [pool.submit(write_one, item) for item in payloads.items()]
            for future in futures:
                future.result()
        for name, payload in payloads.items():
            verify_triple(session, os.path.join(mountpoint, name), [name], payload)
        require(no_temp_files(cache_root), "concurrent writes left cache temp files")
        print(f"ok {label}: concurrent writers={CONCURRENT_WRITERS} files={len(payloads)} "
              f"remote=exact cache=exact no-temp=1")

        # Explicit invalidation and scope invalidation.
        inval_name = "inval.txt"
        inval_mount = os.path.join(mountpoint, inval_name)
        with open(inval_mount, "wb") as handle:
            handle.write(INVAL_PAYLOAD)
            handle.flush()
            os.fsync(handle.fileno())
        verify_triple(session, inval_mount, [inval_name], INVAL_PAYLOAD)
        before = channel.apply("counters", "counters")
        channel.apply(f"invalidate {inval_name}", "invalidate")
        after = channel.apply("counters", "counters")
        require(counter_delta(before, after, "invalidations") >= 1,
                "invalidate did not increment invalidations")
        require(not os.path.exists(cache_path(state_root, uid, gid, [inval_name])),
                "invalidate left cache file")
        require(read_bytes(remote_path(state_root, uid, gid, [inval_name])) == INVAL_PAYLOAD,
                "invalidate changed remote record")
        require(read_bytes(inval_mount) == INVAL_PAYLOAD,
                "invalidate changed model content")
        print(f"ok {label}: invalidate path={inval_name} cache=removed remote=present "
              f"model=exact")

        with open(inval_mount, "wb") as handle:
            handle.write(INVAL2_PAYLOAD)
            handle.flush()
            os.fsync(handle.fileno())
        verify_triple(session, inval_mount, [inval_name], INVAL2_PAYLOAD)
        before = channel.apply("counters", "counters")
        channel.apply("invalidate-scope", "invalidate-scope")
        after = channel.apply("counters", "counters")
        require(counter_delta(before, after, "invalidations") >= 1,
                "invalidate-scope did not increment invalidations")
        scope_cache_dir = os.path.join(cache_root, "users", str(uid), str(gid))
        require(not os.path.exists(scope_cache_dir),
                "invalidate-scope left scope cache tree")
        require(read_bytes(remote_path(state_root, uid, gid, [inval_name])) == INVAL2_PAYLOAD,
                "invalidate-scope changed remote record")
        require(read_bytes(inval_mount) == INVAL2_PAYLOAD,
                "invalidate-scope changed model content")
        print(f"ok {label}: invalidate-scope scope={uid}/{gid} cache-tree=removed "
              f"remote=present model=exact")

        measure_userspace_writes(
            label, session.ready_fields, "projection-userspace", mountpoint)

        session.stop_and_report(validate_stats)
        print(f"ok {label}: suite complete")


def run_faults_suite(args, label, workdir, report_out):
    uid = os.getuid()
    gid = os.getgid()
    with MountedServer(args, label, workdir, report_out) as session:
        mountpoint = session.mountpoint
        state_root = session.state_root
        cache_root = session.cache_root
        channel = ControlChannel(
            session.control_path, session.report_path, mountpoint, label)

        # Remote put fault returns the injected errno and recovers after fault clear.
        faultable_mount = os.path.join(mountpoint, "faultable.txt")
        faultable_remote = remote_path(state_root, uid, gid, ["faultable.txt"])
        faultable_cache = cache_path(state_root, uid, gid, ["faultable.txt"])
        faultable_fd = os.open(faultable_mount, os.O_RDWR)
        channel.apply("fault put nospc", "fault")
        before = channel.apply("counters", "counters")
        os.lseek(faultable_fd, 0, os.SEEK_SET)
        put_err = expect_oserror(
            lambda: os.write(faultable_fd, FAULTABLE_FAIL_PAYLOAD),
            errno.ENOSPC, "put fault write")
        after = channel.apply("counters", "counters")
        require(counter_delta(before, after, "writeThroughFailures") == 1,
                "put fault did not increment writeThroughFailures by 1")
        require(counter_delta(before, after, "writeThroughs") == 0,
                "put fault incremented writeThroughs")
        require(not os.path.exists(faultable_remote), "put fault created remote record")
        require(not os.path.exists(faultable_cache), "put fault created cache file")
        expected_faultable_1 = (
            FAULTABLE_FAIL_PAYLOAD + FAULTABLE_BYTES[len(FAULTABLE_FAIL_PAYLOAD):])
        os.lseek(faultable_fd, 0, os.SEEK_SET)
        model_read = os.read(faultable_fd, 4096)
        require(model_read == expected_faultable_1,
                f"put fault model bytes {model_read!r} != {expected_faultable_1!r}")
        channel.apply("fault-clear put", "fault-clear")
        before = channel.apply("counters", "counters")
        os.lseek(faultable_fd, 0, os.SEEK_SET)
        os.write(faultable_fd, FAULTABLE_OK_PAYLOAD)
        os.fsync(faultable_fd)
        os.close(faultable_fd)
        after = channel.apply("counters", "counters")
        require(counter_delta(before, after, "writeThroughFailures") == 0,
                "put fault recovery incremented writeThroughFailures")
        require(counter_delta(before, after, "writeThroughs") >= 1,
                "put fault recovery did not increment writeThroughs")
        expected_faultable_2 = (
            FAULTABLE_OK_PAYLOAD +
            expected_faultable_1[len(FAULTABLE_OK_PAYLOAD):])
        verify_triple(session, faultable_mount, ["faultable.txt"], expected_faultable_2)
        print(f"ok {label}: fault op=put path=faultable.txt errno={put_err} "
              f"writeThroughFailures-delta=1 writeThroughs-delta=0 remote=absent cache=absent "
              f"recovered=1 remote=exact cache=exact")

        # Cache path occupied by a directory returns EIO after the remote put and recovers.
        cachefault_mount = os.path.join(mountpoint, "cachefault.txt")
        cachefault_remote = remote_path(state_root, uid, gid, ["cachefault.txt"])
        cachefault_cache = cache_path(state_root, uid, gid, ["cachefault.txt"])
        cachefault_fd = os.open(cachefault_mount, os.O_RDWR)
        os.makedirs(os.path.dirname(cachefault_cache), exist_ok=True)
        if os.path.exists(cachefault_cache):
            if os.path.isdir(cachefault_cache):
                os.rmdir(cachefault_cache)
            else:
                os.unlink(cachefault_cache)
        os.mkdir(cachefault_cache)
        before = channel.apply("counters", "counters")
        os.lseek(cachefault_fd, 0, os.SEEK_SET)
        cache_err = expect_oserror(
            lambda: os.write(cachefault_fd, CACHEFAULT_FAIL_PAYLOAD),
            errno.EIO, "cache directory fault write")
        after = channel.apply("counters", "counters")
        require(counter_delta(before, after, "writeThroughFailures") == 1,
                "cache directory fault did not increment writeThroughFailures by 1")
        require(counter_delta(before, after, "writeThroughs") == 0,
                "cache directory fault incremented writeThroughs")
        expected_cachefault_1 = (
            CACHEFAULT_FAIL_PAYLOAD + CACHEFAULT_BYTES[len(CACHEFAULT_FAIL_PAYLOAD):])
        require(read_bytes(cachefault_remote) == expected_cachefault_1,
                "cache directory fault remote bytes mismatch")
        require(os.path.isdir(cachefault_cache), "cache directory fault replaced cache path")
        require(not os.path.exists(cachefault_cache + ".~tmp"),
                "cache directory fault left temp file")
        os.lseek(cachefault_fd, 0, os.SEEK_SET)
        model_read = os.read(cachefault_fd, 4096)
        require(model_read == expected_cachefault_1,
                f"cache directory fault model bytes {model_read!r} != "
                f"{expected_cachefault_1!r}")
        os.rmdir(cachefault_cache)
        before = channel.apply("counters", "counters")
        os.lseek(cachefault_fd, 0, os.SEEK_SET)
        os.write(cachefault_fd, CACHEFAULT_OK_PAYLOAD)
        os.fsync(cachefault_fd)
        os.close(cachefault_fd)
        after = channel.apply("counters", "counters")
        require(counter_delta(before, after, "writeThroughFailures") == 0,
                "cache recovery incremented writeThroughFailures")
        require(counter_delta(before, after, "writeThroughs") >= 1,
                "cache recovery did not increment writeThroughs")
        expected_cachefault_2 = (
            CACHEFAULT_OK_PAYLOAD +
            expected_cachefault_1[len(CACHEFAULT_OK_PAYLOAD):])
        verify_triple(session, cachefault_mount, ["cachefault.txt"], expected_cachefault_2)
        require(no_temp_files(cache_root), "cache recovery left temp files")
        print(f"ok {label}: fault op=cache-dir path=cachefault.txt errno={cache_err} "
              f"writeThroughFailures-delta=1 writeThroughs-delta=0 remote=written cache=dir "
              f"temp=absent recovered=1 remote=exact cache=exact")

        # Remote delete fault.
        del_name = "fault-del.txt"
        del_mount = os.path.join(mountpoint, del_name)
        with open(del_mount, "wb") as handle:
            handle.write(FAULT_DEL_PAYLOAD)
            handle.flush()
            os.fsync(handle.fileno())
        verify_triple(session, del_mount, [del_name], FAULT_DEL_PAYLOAD)
        channel.apply("fault delete io", "fault")
        before = channel.apply("counters", "counters")
        del_err = expect_oserror(
            lambda: os.unlink(del_mount), errno.EIO, "delete fault unlink")
        after = channel.apply("counters", "counters")
        require(counter_delta(before, after, "writeThroughFailures") == 1,
                "delete fault did not increment writeThroughFailures by 1")
        require(counter_delta(before, after, "writeThroughs") == 0,
                "delete fault incremented writeThroughs")
        require(not os.path.exists(del_mount), "delete fault left model entry")
        require(read_bytes(remote_path(state_root, uid, gid, [del_name])) == FAULT_DEL_PAYLOAD,
                "delete fault changed remote record")
        require(read_bytes(cache_path(state_root, uid, gid, [del_name])) == FAULT_DEL_PAYLOAD,
                "delete fault removed cache file")
        channel.apply("fault-clear delete", "fault-clear")
        print(f"ok {label}: fault op=delete path={del_name} errno={del_err} "
              f"writeThroughFailures-delta=1 writeThroughs-delta=0 remote=present "
              f"cache=present model=removed")

        # Remote move fault.
        mv_old_name = "fault-mv-old.txt"
        mv_new_name = "fault-mv-new.txt"
        mv_old = os.path.join(mountpoint, mv_old_name)
        mv_new = os.path.join(mountpoint, mv_new_name)
        with open(mv_old, "wb") as handle:
            handle.write(FAULT_MV_PAYLOAD)
            handle.flush()
            os.fsync(handle.fileno())
        verify_triple(session, mv_old, [mv_old_name], FAULT_MV_PAYLOAD)
        channel.apply("fault move io", "fault")
        before = channel.apply("counters", "counters")
        move_err = expect_oserror(
            lambda: os.rename(mv_old, mv_new), errno.EIO, "move fault rename")
        after = channel.apply("counters", "counters")
        require(counter_delta(before, after, "writeThroughFailures") == 1,
                "move fault did not increment writeThroughFailures by 1")
        require(counter_delta(before, after, "writeThroughs") == 0,
                "move fault incremented writeThroughs")
        require(not os.path.exists(mv_old), "move fault left old model entry")
        require(read_bytes(mv_new) == FAULT_MV_PAYLOAD, "move fault model rename bytes mismatch")
        require(read_bytes(remote_path(state_root, uid, gid, [mv_old_name])) ==
                FAULT_MV_PAYLOAD, "move fault changed old remote record")
        require(not os.path.exists(remote_path(state_root, uid, gid, [mv_new_name])),
                "move fault created new remote record")
        require(read_bytes(cache_path(state_root, uid, gid, [mv_old_name])) ==
                FAULT_MV_PAYLOAD, "move fault changed old cache file")
        require(not os.path.exists(cache_path(state_root, uid, gid, [mv_new_name])),
                "move fault created new cache file")
        channel.apply("fault-clear move", "fault-clear")
        print(f"ok {label}: fault op=move path={mv_old_name} errno={move_err} "
              f"writeThroughFailures-delta=1 writeThroughs-delta=0 old-remote=present "
              f"new-remote=absent old-cache=present new-cache=absent")

        # Service remains alive and writes through after the injected errors.
        health_name = "health.txt"
        health_mount = os.path.join(mountpoint, health_name)
        with open(health_mount, "wb") as handle:
            handle.write(HEALTH_PAYLOAD)
            handle.flush()
            os.fsync(handle.fileno())
        verify_triple(session, health_mount, [health_name], HEALTH_PAYLOAD)
        print(f"ok {label}: fault-recovery write path={health_name} "
              f"bytes={len(HEALTH_PAYLOAD)} remote=exact cache=exact")

        session.stop_and_report(validate_fault_stats)
        print(f"ok {label}: suite complete")


def wait_for_counters(channel, predicate, description, timeout=5.0):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        last = channel.apply("counters", "counters")
        if predicate(last):
            return last
        time.sleep(0.02)
    raise SuiteFailure(f"counter wait timed out: {description} (last={last!r})")


def read_fd_bytes(fd):
    position = os.lseek(fd, 0, os.SEEK_CUR)
    os.lseek(fd, 0, os.SEEK_SET)
    data = os.read(fd, 65536)
    os.lseek(fd, position, os.SEEK_SET)
    return data


def verify_backing_blob(session, fd, expected):
    mounted_bytes = read_fd_bytes(fd)
    require(mounted_bytes == expected,
            f"mounted data/blob bytes differ: observed {mounted_bytes!r}, expected {expected!r}")
    remote_bytes = read_bytes(session_blob_remote(session))
    require(remote_bytes == expected,
            f"remote data/blob bytes differ: observed {remote_bytes!r}, expected {expected!r}")
    cache_bytes = read_bytes(session_blob_cache(session))
    require(cache_bytes == expected,
            f"cache data/blob bytes differ: observed {cache_bytes!r}, expected {expected!r}")


def session_blob_remote(session):
    return remote_path(session.state_root, session.uid, session.gid, ["data", "blob"])


def session_blob_cache(session):
    return cache_path(session.state_root, session.uid, session.gid, ["data", "blob"])


def run_backing_suite(args, label, workdir, report_out):
    uid = os.getuid()
    gid = os.getgid()
    initial = blob_payload()
    with MountedServer(args, label, workdir, report_out, seed_fn=lambda s: s.seed_blob()) as session:
        mountpoint = session.mountpoint
        state_root = session.state_root
        channel = ControlChannel(
            session.control_path, session.report_path, mountpoint, label)
        blob_mount = os.path.join(mountpoint, "data", "blob")
        blob_remote = session_blob_remote(session)
        blob_cache = session_blob_cache(session)
        require(read_bytes(blob_remote) == initial,
                "seeded remote data/blob bytes differ from expected fixture bytes")
        require(not os.path.exists(blob_cache),
                "cache data/blob exists before the first backing open")

        # Read-open of the backing entry: cache-miss fetch, per-user cache persistence, and kernel
        # read-passthrough registration. An unprivileged host reports EPERM and rolls back.
        before = channel.apply("counters", "counters")
        mode = "blocked"
        first_bytes = b""
        try:
            first_fd = os.open(blob_mount, os.O_RDONLY)
            try:
                first_bytes = os.read(first_fd, BLOB_SIZE + 64)
            finally:
                os.close(first_fd)
            mode = "privileged"
        except OSError as error:
            require(error.errno == errno.EPERM,
                    f"read-open data/blob: expected EPERM or success, observed errno "
                    f"{error.errno} ({error})")
        if mode == "blocked":
            expect_oserror(
                lambda: os.open(blob_mount, os.O_RDONLY), errno.EPERM,
                "second backing read-open on unprivileged host")
        else:
            require(first_bytes == initial,
                    f"kernel read-passthrough bytes differ: observed {first_bytes!r}, "
                    f"expected {initial!r}")
            with open(blob_mount, "rb") as handle:
                second_bytes = handle.read()
            require(second_bytes == initial,
                    f"second kernel read-passthrough bytes differ: observed {second_bytes!r}")
        require(read_bytes(blob_cache) == initial,
                "cache data/blob bytes differ after backing read-open")
        require(read_bytes(blob_remote) == initial,
                "remote data/blob bytes changed during backing read-open")
        after = wait_for_counters(
            channel,
            lambda fields: (
                fields["activeEntries"] == "0" and fields["activeHandles"] == "0" and
                (counter_delta(before, fields, "kernelCloses") == 2 if mode == "privileged"
                 else counter_delta(before, fields, "kernelOpens") == 0)),
            "backing read-open handle release")
        opens_delta = counter_delta(before, after, "opensBacking")
        register_delta = counter_delta(before, after, "registerFailures")
        kernel_opens_delta = counter_delta(before, after, "kernelOpens")
        kernel_closes_delta = counter_delta(before, after, "kernelCloses")
        reads_backing_delta = counter_delta(before, after, "readsBacking")
        require(after["activeEntries"] == "0",
                f"backing read-open activeEntries={after['activeEntries']} (expected 0)")
        require(after["activeHandles"] == "0",
                f"backing read-open activeHandles={after['activeHandles']} (expected 0)")
        if mode == "blocked":
            blocked_lines = [
                line for line in read_lines(session.report_path) if line.startswith("BLOCKED ")]
            require(len(blocked_lines) == 1,
                    f"expected exactly one BLOCKED line, observed {len(blocked_lines)}: "
                    f"{blocked_lines!r}")
            match = BLOCKED_BACKING_RE.fullmatch(blocked_lines[0])
            require(match is not None,
                    f"BLOCKED line does not match the exact backing-open shape: "
                    f"{blocked_lines[0]!r}")
            require(match.group(1) == "registering backing file for logical id 1 failed: errno 1",
                    f"BLOCKED detail={match.group(1)!r} does not match the backing registration "
                    "error description")
            require(match.group(2) == session.ready_fields["protocol"],
                    f"BLOCKED protocol={match.group(2)!r} != READY protocol="
                    f"{session.ready_fields['protocol']!r}")
            require(match.group(3) == session.mountpoint,
                    f"BLOCKED mountpoint={match.group(3)!r} != READY mountpoint="
                    f"{session.mountpoint!r}")
            require(opens_delta == 0,
                    f"backing read-open opensBacking-delta={opens_delta} (expected 0)")
            require(register_delta == 2,
                    f"backing read-open registerFailures-delta={register_delta} (expected 2)")
            require(kernel_opens_delta == 0,
                    f"backing read-open kernelOpens-delta={kernel_opens_delta} (expected 0)")
            require(kernel_closes_delta == 0,
                    f"backing read-open kernelCloses-delta={kernel_closes_delta} (expected 0)")
            require(reads_backing_delta == 0,
                    f"backing read-open readsBacking-delta={reads_backing_delta} (expected 0)")
            print(f"ok {label}: backing-read-open path=data/blob mode=blocked errno=1 "
                  f"blocked-lines=1 registerFailures-delta={register_delta} "
                  f"opensBacking-delta={opens_delta} kernelOpens-delta={kernel_opens_delta} "
                  f"readsBacking-delta={reads_backing_delta} cache=exact remote=exact")
        else:
            require(opens_delta == 2,
                    f"backing read-open opensBacking-delta={opens_delta} (expected 2)")
            require(kernel_opens_delta == 2,
                    f"backing read-open kernelOpens-delta={kernel_opens_delta} (expected 2)")
            require(kernel_closes_delta == 2,
                    f"backing read-open kernelCloses-delta={kernel_closes_delta} (expected 2)")
            require(register_delta == 0,
                    f"backing read-open registerFailures-delta={register_delta} (expected 0)")
            require(reads_backing_delta == 0,
                    f"backing read-open readsBacking-delta={reads_backing_delta} (expected 0)")
            report_lines = read_lines(session.report_path)
            require(not any(line.startswith("BLOCKED ") for line in report_lines),
                    "privileged backing session emitted a BLOCKED line")
            print(f"ok {label}: backing-read-open path=data/blob mode=privileged "
                  f"bytes={len(initial)} exact=1 opensBacking-delta={opens_delta} "
                  f"kernelOpens-delta={kernel_opens_delta} "
                  f"kernelCloses-delta={kernel_closes_delta} "
                  f"registerFailures-delta={register_delta} "
                  f"readsBacking-delta={reads_backing_delta} cache=exact remote=exact")

        # Invalidate the cached backing file, then open write-intent to force a fresh cache-miss
        # fetch and writable virtual shadow promotion.
        channel.apply("invalidate data/blob", "invalidate")
        require(not os.path.exists(blob_cache),
                "invalidate data/blob left the persistent cache file")
        require(read_bytes(blob_remote) == initial,
                "invalidate data/blob changed the remote record")
        print(f"ok {label}: backing-invalidate path=data/blob cache=removed remote=present")

        before = channel.apply("counters", "counters")
        fd = os.open(blob_mount, os.O_RDWR)
        after = channel.apply("counters", "counters")
        fetches_delta = counter_delta(before, after, "fetches")
        cache_hits_delta = counter_delta(before, after, "cacheHits")
        require(fetches_delta == 1,
                f"write-intent backing open fetches-delta={fetches_delta} (expected 1)")
        require(cache_hits_delta == 0,
                f"write-intent backing open cacheHits-delta={cache_hits_delta} (expected 0)")
        require(os.fstat(fd).st_size == BLOB_SIZE,
                f"write-intent backing open size={os.fstat(fd).st_size} != {BLOB_SIZE}")
        require(read_bytes(blob_cache) == initial,
                "write-intent backing open did not persist fetched cache bytes")
        require(read_bytes(blob_remote) == initial,
                "write-intent backing open changed the remote record")
        print(f"ok {label}: backing-open path=data/blob mode=write-intent bytes={BLOB_SIZE} "
              f"remote=exact cache=exact fetches-delta={fetches_delta} "
              f"cacheHits-delta={cache_hits_delta}")

        expected = BLOB_OVERWRITE + initial[len(BLOB_OVERWRITE):]
        before = channel.apply("counters", "counters")
        os.lseek(fd, 0, os.SEEK_SET)
        os.write(fd, BLOB_OVERWRITE)
        os.fsync(fd)
        after = channel.apply("counters", "counters")
        verify_backing_blob(session, fd, expected)
        wt_delta = counter_delta(before, after, "writeThroughs")
        require(wt_delta == 1,
                f"backing write overwrite writeThroughs-delta={wt_delta} (expected 1)")
        print(f"ok {label}: backing-write op=overwrite path=data/blob bytes={len(expected)} "
              f"remote=exact cache=exact writeThroughs-delta={wt_delta}")

        expected = expected + BLOB_APPEND
        before = channel.apply("counters", "counters")
        os.lseek(fd, 0, os.SEEK_END)
        os.write(fd, BLOB_APPEND)
        os.fsync(fd)
        after = channel.apply("counters", "counters")
        verify_backing_blob(session, fd, expected)
        wt_delta = counter_delta(before, after, "writeThroughs")
        require(wt_delta == 1,
                f"backing write append writeThroughs-delta={wt_delta} (expected 1)")
        print(f"ok {label}: backing-write op=append path=data/blob bytes={len(expected)} "
              f"remote=exact cache=exact writeThroughs-delta={wt_delta}")

        expected = expected[:BLOB_TRUNCATE]
        before = channel.apply("counters", "counters")
        os.ftruncate(fd, BLOB_TRUNCATE)
        os.fsync(fd)
        after = channel.apply("counters", "counters")
        verify_backing_blob(session, fd, expected)
        wt_delta = counter_delta(before, after, "writeThroughs")
        require(wt_delta == 1,
                f"backing write truncate writeThroughs-delta={wt_delta} (expected 1)")
        print(f"ok {label}: backing-write op=truncate path=data/blob bytes={len(expected)} "
              f"remote=exact cache=exact writeThroughs-delta={wt_delta}")

        os.close(fd)
        require(read_bytes(blob_mount) == expected,
                "mounted data/blob bytes differ after closing the write-intent handle")

        # Continued userspace writes and namespace mutations in the same mount after any blocker.
        after_name = BACKING_AFTER_PATH
        after_mount = os.path.join(mountpoint, after_name)
        with open(after_mount, "wb") as handle:
            handle.write(BACKING_AFTER_BYTES)
            handle.flush()
            os.fsync(handle.fileno())
        verify_triple(session, after_mount, [after_name], BACKING_AFTER_BYTES)
        print(f"ok {label}: backing-continued op=userspace-write path={after_name} "
              f"bytes={len(BACKING_AFTER_BYTES)} remote=exact cache=exact")

        ns_dir = os.path.join(mountpoint, BACKING_NS_DIR)
        os.mkdir(ns_dir)
        ns_item_mount = os.path.join(ns_dir, "item.txt")
        with open(ns_item_mount, "wb") as handle:
            handle.write(BACKING_NS_ITEM)
            handle.flush()
            os.fsync(handle.fileno())
        verify_triple(
            session, ns_item_mount, [BACKING_NS_DIR, "item.txt"], BACKING_NS_ITEM)
        os.unlink(ns_item_mount)
        require(not os.path.exists(ns_item_mount),
                "backing namespace unlink left the item visible")
        require(not os.path.exists(remote_path(
            state_root, uid, gid, [BACKING_NS_DIR, "item.txt"])),
            "backing namespace unlink left the remote item")
        require(not os.path.exists(cache_path(
            state_root, uid, gid, [BACKING_NS_DIR, "item.txt"])),
            "backing namespace unlink left the cache item")
        os.rmdir(ns_dir)
        require(not os.path.exists(ns_dir), "backing namespace rmdir left the directory visible")
        print(f"ok {label}: backing-continued op=namespace path={BACKING_NS_DIR} "
              f"item-bytes={len(BACKING_NS_ITEM)} mount=absent remote=absent cache=absent")

        session.stop_and_report(lambda line: validate_backing_stats(line, mode))
        print(f"ok {label}: suite complete")


def validate_passthrough_stats(stats_line, branch):
    fields = parse_kv(stats_line)
    for key in PASSTHROUGH_STATS_KEYS:
        value = fields.get(key, "")
        require(re.fullmatch(r"[0-9]+", value) is not None,
                f"STATS {key}={value!r} is not numeric")
    for key in ("activeEntries", "activeHandles", "releaseFailures", "closeFailures",
                "readsBacking"):
        require(fields[key] == "0",
                f"STATS {key}={fields[key]} (expected 0)")
    require(fields["backingWriteRefusals"] == "0",
            f"STATS backingWriteRefusals={fields['backingWriteRefusals']} (expected 0)")
    require(int(fields["userspaceWrites"]) >= 1,
            f"STATS userspaceWrites={fields['userspaceWrites']} (expected >= 1)")
    require(int(fields["writeRequests"]) >= 1,
            f"STATS writeRequests={fields['writeRequests']} (expected >= 1)")
    require(int(fields["opensVirtual"]) >= 1,
            f"STATS opensVirtual={fields['opensVirtual']} (expected >= 1)")
    require(int(fields["readsVirtual"]) >= 1,
            f"STATS readsVirtual={fields['readsVirtual']} (expected >= 1)")
    require(int(fields["releases"]) >= 1,
            f"STATS releases={fields['releases']} (expected >= 1)")
    if branch == "blocked":
        require(fields["opensBacking"] == "0",
                f"STATS opensBacking={fields['opensBacking']} (expected 0 on blocked host)")
        require(fields["opensBackingWritable"] == "0",
                f"STATS opensBackingWritable={fields['opensBackingWritable']} "
                "(expected 0 on blocked host)")
        require(int(fields["registerFailures"]) >= 1,
                f"STATS registerFailures={fields['registerFailures']} (expected >= 1)")
        require(fields["kernelOpens"] == "0",
                f"STATS kernelOpens={fields['kernelOpens']} (expected 0 on blocked host)")
        require(fields["kernelCloses"] == "0",
                f"STATS kernelCloses={fields['kernelCloses']} (expected 0 on blocked host)")
    elif branch == "privileged":
        require(int(fields["opensBacking"]) >= 1,
                f"STATS opensBacking={fields['opensBacking']} (expected >= 1)")
        require(int(fields["opensBackingWritable"]) >= 1,
                f"STATS opensBackingWritable={fields['opensBackingWritable']} (expected >= 1)")
        require(int(fields["kernelOpens"]) >= 1,
                f"STATS kernelOpens={fields['kernelOpens']} (expected >= 1)")
        require(fields["kernelCloses"] == fields["kernelOpens"],
                f"STATS kernelCloses={fields['kernelCloses']} != kernelOpens="
                f"{fields['kernelOpens']}")
        require(fields["registerFailures"] == "0",
                f"STATS registerFailures={fields['registerFailures']} (expected 0)")
    else:
        raise SuiteFailure(f"unknown passthrough branch {branch!r}")
    return fields


def seed_passthrough_backing(session):
    with open(session.backing_path, "wb") as handle:
        handle.write(PASSTHROUGH_BACKING_INITIAL)


def run_passthrough_suite(args, label, workdir, report_out):
    with MountedServer(args, label, workdir, report_out,
                       seed_fn=seed_passthrough_backing, mode="passthrough") as session:
        mountpoint = session.mountpoint
        backing_path = session.backing_path
        require(read_bytes(backing_path) == PASSTHROUGH_BACKING_INITIAL,
                "seeded host backing file bytes differ from expected fixture bytes")
        entries = sorted(name for name in os.listdir(mountpoint) if not name.startswith("."))
        require(entries == ["backing.txt", "sub", "virtual.txt"],
                f"passthrough root entries={entries!r} (expected backing.txt, sub, virtual.txt)")
        virtual_mount = os.path.join(mountpoint, "virtual.txt")
        require(read_bytes(virtual_mount) == PASSTHROUGH_VIRTUAL_BYTES,
                "initial virtual.txt bytes differ from expected fixture bytes")
        print(f"ok {label}: virtual-read path=virtual.txt "
              f"bytes={len(PASSTHROUGH_VIRTUAL_BYTES)} exact=1")

        # A write-intent open of the backing entry registers a writable kernel backing descriptor.
        # On an unprivileged host FUSE_DEV_IOC_BACKING_OPEN returns EPERM: the open fails with the
        # mapped errno, exactly one BLOCKED line is recorded, the host backing bytes stay
        # unchanged, and the server keeps serving the same mount.
        backing_mount = os.path.join(mountpoint, "backing.txt")
        mode = "blocked"
        try:
            fd = os.open(backing_mount, os.O_WRONLY)
        except OSError as error:
            require(error.errno == errno.EPERM,
                    f"backing write-open: expected EPERM or success, observed errno "
                    f"{error.errno} ({error})")
        else:
            mode = "privileged"
            try:
                os.lseek(fd, 0, os.SEEK_SET)
                os.write(fd, PASSTHROUGH_BACKING_PATCH)
                os.fsync(fd)
                # Metrics reuse this kernel-mapped write handle and restore the same bytes.
                expected = (PASSTHROUGH_BACKING_PATCH +
                            PASSTHROUGH_BACKING_INITIAL[len(PASSTHROUGH_BACKING_PATCH):])
                require(read_bytes(backing_path) == expected,
                        f"host backing bytes after kernel passthrough write: observed "
                        f"{read_bytes(backing_path)!r}, expected {expected!r}")
                require(read_bytes(backing_mount) == expected,
                        "mounted backing.txt bytes differ from kernel-written backing file")
                report_lines = read_lines(session.report_path)
                require(not any(line.startswith("BLOCKED ") for line in report_lines),
                        "privileged passthrough session emitted a BLOCKED line")
                print(f"ok {label}: backing-write-open path=backing.txt mode=privileged "
                      f"patch={len(PASSTHROUGH_BACKING_PATCH)} host-exact=1 mounted-exact=1")
                measure_kernel_passthrough_writes(label, session.ready_fields, fd, expected)
                require(read_bytes(backing_path) == expected,
                        "kernel passthrough metrics changed the host backing bytes")
                require(read_bytes(backing_mount) == expected,
                        "kernel passthrough metrics changed the mounted backing.txt bytes")
            finally:
                os.close(fd)
        if mode == "blocked":
            require(read_bytes(backing_path) == PASSTHROUGH_BACKING_INITIAL,
                    "host backing file bytes changed during blocked backing write-open")
            report_lines = read_lines(session.report_path)
            blocked_lines = [
                line for line in report_lines if line.startswith("BLOCKED ")]
            require(len(blocked_lines) == 1,
                    f"expected exactly one BLOCKED line, observed {len(blocked_lines)}: "
                    f"{blocked_lines!r}")
            match = BLOCKED_BACKING_RE.fullmatch(blocked_lines[0])
            require(match is not None,
                    f"BLOCKED line does not match the exact backing-open shape: "
                    f"{blocked_lines[0]!r}")
            require(match.group(1) == "registering backing file for logical id 1 failed: errno 1",
                    f"BLOCKED detail={match.group(1)!r} does not match the backing registration "
                    "error description")
            require(match.group(2) == session.ready_fields["protocol"],
                    f"BLOCKED protocol={match.group(2)!r} != READY protocol="
                    f"{session.ready_fields['protocol']!r}")
            require(match.group(3) == session.mountpoint,
                    f"BLOCKED mountpoint={match.group(3)!r} != READY mountpoint="
                    f"{session.mountpoint!r}")
            require(not any(line.startswith("ERROR ") for line in report_lines),
                    "blocked passthrough session emitted an ERROR line")
            print(f"ok {label}: backing-write-open path=backing.txt mode=blocked errno=1 "
                  f"blocked-lines=1 backing=unchanged")

        # Continued userspace virtual writes and namespace mutations in the same mount.
        with open(virtual_mount, "wb") as handle:
            handle.write(PASSTHROUGH_VIRTUAL_OVERWRITE)
            handle.flush()
            os.fsync(handle.fileno())
        require(read_bytes(virtual_mount) == PASSTHROUGH_VIRTUAL_OVERWRITE,
                "overwritten virtual.txt bytes differ from expected content")
        print(f"ok {label}: virtual-write op=overwrite path=virtual.txt "
              f"bytes={len(PASSTHROUGH_VIRTUAL_OVERWRITE)} exact=1")

        with open(virtual_mount, "ab") as handle:
            handle.write(PASSTHROUGH_VIRTUAL_APPEND)
            handle.flush()
            os.fsync(handle.fileno())
        expected_virtual = PASSTHROUGH_VIRTUAL_OVERWRITE + PASSTHROUGH_VIRTUAL_APPEND
        require(read_bytes(virtual_mount) == expected_virtual,
                "appended virtual.txt bytes differ from expected content")
        print(f"ok {label}: virtual-write op=append path=virtual.txt "
              f"bytes={len(expected_virtual)} exact=1")

        fd = os.open(virtual_mount, os.O_RDWR)
        try:
            os.ftruncate(fd, PASSTHROUGH_VIRTUAL_TRUNCATE)
            os.fsync(fd)
        finally:
            os.close(fd)
        require(read_bytes(virtual_mount) == expected_virtual[:PASSTHROUGH_VIRTUAL_TRUNCATE],
                "truncated virtual.txt bytes differ from expected content")
        print(f"ok {label}: virtual-write op=truncate path=virtual.txt "
              f"bytes={PASSTHROUGH_VIRTUAL_TRUNCATE} exact=1")

        fsync_mount = os.path.join(mountpoint, "passthrough-fsync.bin")
        with open(fsync_mount, "wb") as handle:
            handle.write(PASSTHROUGH_FSYNC_BYTES)
            handle.flush()
            os.fsync(handle.fileno())
        require(read_bytes(fsync_mount) == PASSTHROUGH_FSYNC_BYTES,
                "fsync.bin bytes differ from expected zeros")
        require(os.stat(fsync_mount).st_size == len(PASSTHROUGH_FSYNC_BYTES),
                "fsync.bin size differs from expected size")
        print(f"ok {label}: virtual-write op=fsync path=passthrough-fsync.bin "
              f"bytes={len(PASSTHROUGH_FSYNC_BYTES)} exact=1")

        ns_dir = os.path.join(mountpoint, PASSTHROUGH_NS_DIR)
        os.mkdir(ns_dir)
        ns_file = os.path.join(ns_dir, PASSTHROUGH_NS_FILE)
        with open(ns_file, "wb") as handle:
            handle.write(PASSTHROUGH_NS_BYTES)
            handle.flush()
            os.fsync(handle.fileno())
        require(read_bytes(ns_file) == PASSTHROUGH_NS_BYTES,
                "created namespace file bytes differ from expected content")
        print(f"ok {label}: virtual-namespace op=mkdir path={PASSTHROUGH_NS_DIR} "
              f"file={PASSTHROUGH_NS_FILE} bytes={len(PASSTHROUGH_NS_BYTES)} exact=1")

        ns_moved = os.path.join(ns_dir, PASSTHROUGH_NS_MOVED)
        os.rename(ns_file, ns_moved)
        require(not os.path.exists(ns_file), "namespace rename left the source visible")
        require(read_bytes(ns_moved) == PASSTHROUGH_NS_BYTES,
                "renamed namespace file bytes differ from expected content")
        print(f"ok {label}: virtual-namespace op=rename "
              f"path={PASSTHROUGH_NS_DIR}/{PASSTHROUGH_NS_MOVED} "
              f"bytes={len(PASSTHROUGH_NS_BYTES)} old-absent=1 exact=1")

        os.unlink(ns_moved)
        require(not os.path.exists(ns_moved), "namespace unlink left the file visible")
        print(f"ok {label}: virtual-namespace op=unlink "
              f"path={PASSTHROUGH_NS_DIR}/{PASSTHROUGH_NS_MOVED} absent=1")

        os.rmdir(ns_dir)
        require(not os.path.exists(ns_dir), "namespace rmdir left the directory visible")
        sub_entries = [
            name for name in os.listdir(os.path.join(mountpoint, "sub"))
            if not name.startswith(".")]
        require(sub_entries == [], "sub directory is not empty")
        print(f"ok {label}: virtual-namespace op=rmdir path={PASSTHROUGH_NS_DIR} absent=1")

        measure_userspace_writes(
            label, session.ready_fields, "passthrough-virtual", mountpoint)

        session.stop_and_report(
            lambda line: validate_passthrough_stats(line, mode), PASSTHROUGH_STATS_KEYS)
        print(f"ok {label}: suite complete")


def run_credentials_suite(args, label, workdir, report_out):
    require(os.geteuid() == 0,
            "credentials phase requires root for per-thread setfsuid/setfsgid")
    with MountedServer(args, label, workdir, report_out) as session:
        mountpoint = session.mountpoint
        state_root = session.state_root
        channel = ControlChannel(
            session.control_path, session.report_path, mountpoint, label)
        perm_mount = os.path.join(mountpoint, "perm.txt")
        base_bytes = read_bytes(perm_mount)
        require(base_bytes == PERM_BYTES,
                f"perm.txt base bytes {base_bytes!r} != {PERM_BYTES!r}")
        print(f"ok {label}: perm-base path=perm.txt bytes={len(PERM_BYTES)} exact=1")

        def scope_paths(uid, gid):
            return (remote_path(state_root, uid, gid, ["perm.txt"]),
                    cache_path(state_root, uid, gid, ["perm.txt"]))

        def snapshot(path):
            return (os.path.exists(path), read_bytes(path) if os.path.exists(path) else b"")

        owner_remote, owner_cache = scope_paths(CRED_OWNER_UID, CRED_OWNER_GID)
        group_remote, group_cache = scope_paths(CRED_GROUP_UID, CRED_GROUP_GID)
        other_remote, other_cache = scope_paths(CRED_OTHER_UID, CRED_OTHER_GID)

        # Round 1: owner (uid1000/gid100), group (uid2000/gid200), other (uid3001/gid3001)
        # with mode 0o640 owned by uid1000/gid200: owner rw, group r, other none.
        channel.apply(
            f"entry-perm perm.txt {CRED_ROUND1_MODE} {CRED_OWNER_UID} {CRED_GROUP_GID}",
            "entry-perm")
        with as_user(CRED_OWNER_UID, CRED_OWNER_GID, "credential owner"):
            require(read_bytes(perm_mount) == PERM_BYTES,
                    "credential owner initial read mismatch")
            fd = os.open(perm_mount, os.O_WRONLY)
            try:
                os.write(fd, PERM_WRITE_PAYLOAD)
                os.fsync(fd)
            finally:
                os.close(fd)
            expected_owner = PERM_WRITE_PAYLOAD + PERM_BYTES[len(PERM_WRITE_PAYLOAD):]
            require(read_bytes(perm_mount) == expected_owner,
                    "credential owner write did not update mounted perm.txt")
        require(read_bytes(owner_remote) == expected_owner,
                "credential owner remote bytes mismatch")
        require(read_bytes(owner_cache) == expected_owner,
                "credential owner cache bytes mismatch")
        print(f"ok {label}: cred-owner user=uid{CRED_OWNER_UID}/gid{CRED_OWNER_GID} "
              f"role=owner mode={CRED_ROUND1_MODE} read=ok write=ok bytes={len(expected_owner)} "
              "remote=exact cache=exact")

        before = channel.apply("counters", "counters")
        with as_user(CRED_GROUP_UID, CRED_GROUP_GID, "credential group"):
            require(read_bytes(perm_mount) == expected_owner,
                    "credential group read mismatch")
            group_write_err = expect_oserror(
                lambda: os.open(perm_mount, os.O_WRONLY), errno.EACCES,
                "credential group write open")
            require(read_bytes(perm_mount) == expected_owner,
                    "credential group denied write changed mounted perm.txt")
        after = channel.apply("counters", "counters")
        denied_delta = counter_delta(before, after, "deniedOpens")
        permission_delta = counter_delta(before, after, "permissionRefusals")
        require(denied_delta >= 1,
                f"credential group denial deniedOpens-delta={denied_delta} < 1")
        require(permission_delta >= 1,
                f"credential group denial permissionRefusals-delta={permission_delta} < 1")
        require(not os.path.exists(group_remote),
                "credential group denied write created remote record")
        require(not os.path.exists(group_cache),
                "credential group denied write created cache file")
        print(f"ok {label}: cred-group user=uid{CRED_GROUP_UID}/gid{CRED_GROUP_GID} "
              f"role=group mode={CRED_ROUND1_MODE} read=ok write-errno={group_write_err} "
              f"deniedOpens-delta={denied_delta} "
              f"permissionRefusals-delta={permission_delta} "
              "remote=unchanged cache=unchanged")

        before = channel.apply("counters", "counters")
        with as_user(CRED_OTHER_UID, CRED_OTHER_GID, "credential other"):
            other_read_err = expect_oserror(
                lambda: os.open(perm_mount, os.O_RDONLY), errno.EACCES,
                "credential other read open")
            other_write_err = expect_oserror(
                lambda: os.open(perm_mount, os.O_WRONLY), errno.EACCES,
                "credential other write open")
        after = channel.apply("counters", "counters")
        denied_delta = counter_delta(before, after, "deniedOpens")
        permission_delta = counter_delta(before, after, "permissionRefusals")
        require(denied_delta >= 2,
                f"credential other denials deniedOpens-delta={denied_delta} < 2")
        require(permission_delta >= 2,
                f"credential other denials permissionRefusals-delta={permission_delta} < 2")
        require(not os.path.exists(other_remote),
                "credential other denied open created remote record")
        require(not os.path.exists(other_cache),
                "credential other denied open created cache file")
        with as_user(CRED_OWNER_UID, CRED_OWNER_GID, "credential owner unchanged read"):
            require(read_bytes(perm_mount) == expected_owner,
                    "credential other denied open changed mounted perm.txt")
        print(f"ok {label}: cred-other user=uid{CRED_OTHER_UID}/gid{CRED_OTHER_GID} "
              f"role=other mode={CRED_ROUND1_MODE} read-errno={other_read_err} "
              f"write-errno={other_write_err} deniedOpens-delta={denied_delta} "
              f"permissionRefusals-delta={permission_delta} "
              "remote=unchanged cache=unchanged")

        # Round 2: policy deny on reopen denies every credential while a pinned read handle
        # preserves its snapshot; policy allow bypasses mode bits on reopen; policy mode restores.
        with as_user(CRED_OWNER_UID, CRED_OWNER_GID, "pinned owner handle"):
            pinned_fd = os.open(perm_mount, os.O_RDONLY)
            pinned_initial = os.read(pinned_fd, 4096)
        require(pinned_initial == expected_owner,
                "pinned owner handle initial read mismatch")
        channel.apply("policy-deny perm.txt perm", "policy-deny")
        owner_remote_before = snapshot(owner_remote)
        owner_cache_before = snapshot(owner_cache)
        before = channel.apply("counters", "counters")
        with as_user(CRED_OWNER_UID, CRED_OWNER_GID, "credential owner deny"):
            deny_err = expect_oserror(
                lambda: os.open(perm_mount, os.O_RDONLY), errno.EPERM,
                "credential owner policy deny read")
            os.lseek(pinned_fd, 0, os.SEEK_SET)
            pinned_after = os.read(pinned_fd, 4096)
        with as_user(CRED_GROUP_UID, CRED_GROUP_GID, "credential group deny"):
            expect_oserror(
                lambda: os.open(perm_mount, os.O_RDONLY), errno.EPERM,
                "credential group policy deny read")
        with as_user(CRED_OTHER_UID, CRED_OTHER_GID, "credential other deny"):
            expect_oserror(
                lambda: os.open(perm_mount, os.O_RDONLY), errno.EPERM,
                "credential other policy deny read")
        after = channel.apply("counters", "counters")
        require(pinned_after == expected_owner,
                "pinned owner handle did not preserve its snapshot across policy denial")
        require(counter_delta(before, after, "permissionRefusals") >= 3,
                "policy deny did not increment permissionRefusals for all credentials")
        require(snapshot(owner_remote) == owner_remote_before,
                "policy deny changed owner remote record")
        require(snapshot(owner_cache) == owner_cache_before,
                "policy deny changed owner cache file")
        require(not os.path.exists(group_remote) and not os.path.exists(group_cache),
                "policy deny created group remote/cache records")
        require(not os.path.exists(other_remote) and not os.path.exists(other_cache),
                "policy deny created other remote/cache records")
        os.close(pinned_fd)
        print(f"ok {label}: cred-policy-deny policy=deny fresh-errno={deny_err} pinned=1 "
              "remote=unchanged cache=unchanged")

        channel.apply("policy-allow perm.txt", "policy-allow")
        with as_user(CRED_OTHER_UID, CRED_OTHER_GID, "credential other allow"):
            allow_bytes = read_bytes(perm_mount)
        require(allow_bytes == expected_owner,
                "policy allow did not let the other credential read the pinned bytes")
        print(f"ok {label}: cred-policy-allow user=uid{CRED_OTHER_UID}/gid{CRED_OTHER_GID} "
              f"read=ok bytes={len(allow_bytes)} exact=1")

        channel.apply("policy-mode perm.txt", "policy-mode")
        with as_user(CRED_OTHER_UID, CRED_OTHER_GID, "credential other restored"):
            restore_err = expect_oserror(
                lambda: os.open(perm_mount, os.O_RDONLY), errno.EACCES,
                "credential other restored mode read")
        print(f"ok {label}: cred-policy-restore role=other read-errno={restore_err} "
              "policy=mode")

        # Round 3: reassign owner/group on reopen with mode 0o460 (owner r, group rw, other none)
        # owned by uid2000/gid3001. The three credentials swap roles: owner becomes other,
        # group becomes owner, other becomes group. The owner credential triggers the control
        # lookup so the replaced entry preserves the scope's current remote bytes.
        with as_user(CRED_OWNER_UID, CRED_OWNER_GID, "credential remap control"):
            channel.apply(
                f"entry-perm perm.txt {CRED_ROUND2_MODE} {CRED_GROUP_UID} {CRED_OTHER_GID}",
                "entry-perm")
        owner_remote_before = snapshot(owner_remote)
        owner_cache_before = snapshot(owner_cache)
        with as_user(CRED_OWNER_UID, CRED_OWNER_GID, "credential remap other"):
            remap_other_read = expect_oserror(
                lambda: os.open(perm_mount, os.O_RDONLY), errno.EACCES,
                "credential remap other read open")
            remap_other_write = expect_oserror(
                lambda: os.open(perm_mount, os.O_WRONLY), errno.EACCES,
                "credential remap other write open")
        require(snapshot(owner_remote) == owner_remote_before,
                "remap other denied open changed owner remote record")
        require(snapshot(owner_cache) == owner_cache_before,
                "remap other denied open changed owner cache file")
        print(f"ok {label}: cred-remap-other user=uid{CRED_OWNER_UID}/gid{CRED_OWNER_GID} "
              f"role=other mode={CRED_ROUND2_MODE} read-errno={remap_other_read} "
              f"write-errno={remap_other_write} remote=unchanged cache=unchanged")

        with as_user(CRED_GROUP_UID, CRED_GROUP_GID, "credential remap owner"):
            require(read_bytes(perm_mount) == expected_owner,
                    "credential remap owner read mismatch")
            remap_owner_write = expect_oserror(
                lambda: os.open(perm_mount, os.O_WRONLY), errno.EACCES,
                "credential remap owner write open")
        require(not os.path.exists(group_remote) and not os.path.exists(group_cache),
                "credential remap owner denied write created remote/cache records")
        print(f"ok {label}: cred-remap-owner user=uid{CRED_GROUP_UID}/gid{CRED_GROUP_GID} "
              f"role=owner mode={CRED_ROUND2_MODE} read=ok write-errno={remap_owner_write} "
              "remote=unchanged cache=unchanged")

        with as_user(CRED_OTHER_UID, CRED_OTHER_GID, "credential remap group"):
            require(read_bytes(perm_mount) == expected_owner,
                    "credential remap group read mismatch")
            fd = os.open(perm_mount, os.O_WRONLY)
            try:
                os.write(fd, CRED_GROUP_WRITE)
                os.fsync(fd)
            finally:
                os.close(fd)
            expected_remap = CRED_GROUP_WRITE + expected_owner[len(CRED_GROUP_WRITE):]
            require(read_bytes(perm_mount) == expected_remap,
                    "credential remap group write did not update mounted perm.txt")
        require(read_bytes(other_remote) == expected_remap,
                "credential remap group remote bytes mismatch")
        require(read_bytes(other_cache) == expected_remap,
                "credential remap group cache bytes mismatch")
        require(snapshot(owner_remote) == owner_remote_before,
                "credential remap group write changed owner remote record")
        require(snapshot(owner_cache) == owner_cache_before,
                "credential remap group write changed owner cache file")
        print(f"ok {label}: cred-remap-group user=uid{CRED_OTHER_UID}/gid{CRED_OTHER_GID} "
              f"role=group mode={CRED_ROUND2_MODE} read=ok write=ok "
              f"bytes={len(expected_remap)} remote=exact cache=exact")

        with as_user(CRED_OTHER_UID, CRED_OTHER_GID, "credential restore control"):
            channel.apply(f"entry-perm perm.txt {PERM_BASE_MODE} 0 0", "entry-perm")
        restored = read_bytes(perm_mount)
        require(restored == expected_remap,
                f"credential restore bytes {restored!r} != {expected_remap!r}")
        restored_mode = os.stat(perm_mount).st_mode & 0o777
        require(restored_mode == PERM_BASE_MODE,
                f"credential restore mode {oct(restored_mode)} != {oct(PERM_BASE_MODE)}")
        print(f"ok {label}: cred-restore mode={PERM_BASE_MODE} read-exact=1")

        session.stop_and_report(validate_credentials_stats)
        print(f"ok {label}: suite complete")


def run_suites(args):
    label = args.label
    base_workdir = os.path.abspath(args.workdir)
    if args.phase in ("credentials",):
        run_credentials_suite(args, label, base_workdir, args.report_out)
        return 0
    if args.phase in ("main", "all"):
        run_main_suite(args, label, base_workdir, args.report_out)
    if args.phase in ("faults", "all"):
        faults_workdir = base_workdir if args.phase == "faults" else os.path.join(
            base_workdir, "faults")
        faults_label = f"{label}-faults"
        faults_report_out = (args.report_out + ".faults") if args.report_out else ""
        run_faults_suite(args, faults_label, faults_workdir, faults_report_out)
    if args.phase in ("backing", "all"):
        backing_workdir = base_workdir if args.phase == "backing" else os.path.join(
            base_workdir, "backing")
        backing_label = f"{label}-backing"
        backing_report_out = (args.report_out + ".backing") if args.report_out else ""
        run_backing_suite(args, backing_label, backing_workdir, backing_report_out)
    if args.phase in ("passthrough", "all"):
        passthrough_workdir = base_workdir if args.phase == "passthrough" else os.path.join(
            base_workdir, "passthrough")
        passthrough_label = label if args.phase == "passthrough" else f"{label}-passthrough"
        passthrough_report_out = (
            args.report_out if args.phase == "passthrough"
            else ((args.report_out + ".passthrough") if args.report_out else ""))
        run_passthrough_suite(
            args, passthrough_label, passthrough_workdir, passthrough_report_out)
    return 0


def main():
    parser = argparse.ArgumentParser(
        description="Mounted writable-projection client verification driver")
    parser.add_argument("--mode", default="projection", choices=["projection", "passthrough"],
                        help="mounted suite mode (projection or passthrough)")
    parser.add_argument("--phase", default=None,
                        choices=["main", "faults", "backing", "passthrough", "credentials", "all"],
                        help="suite phase: main, faults, backing, passthrough, credentials, or all")
    parser.add_argument("--server", required=True, help="built writable-mounted server")
    parser.add_argument("--lib-dir", default="", help="directory holding server shared libraries")
    parser.add_argument("--loader", default="", help="dynamic loader used to launch the server")
    parser.add_argument("--workdir", required=True, help="temporary local directory for the run")
    parser.add_argument("--report-out", default="", help="path to copy the server report to")
    parser.add_argument("--label", default="writable-mounted-host",
                        help="ok-line evidence label")
    args = parser.parse_args()
    if args.phase is None:
        args.phase = "passthrough" if args.mode == "passthrough" else "all"

    try:
        return run_suites(args)
    except SuiteFailure as failure:
        print(f"FAIL {args.label}: {failure}", file=sys.stderr)
        workdir = os.path.abspath(args.workdir)
        show_diagnostics(os.path.join(workdir, "report"),
                         os.path.join(workdir, "server.log"))
        if args.phase == "all":
            faults = os.path.join(workdir, "faults")
            if os.path.exists(os.path.join(faults, "report")):
                show_diagnostics(os.path.join(faults, "report"),
                                 os.path.join(faults, "server.log"))
            backing = os.path.join(workdir, "backing")
            if os.path.exists(os.path.join(backing, "report")):
                show_diagnostics(os.path.join(backing, "report"),
                                 os.path.join(backing, "server.log"))
            passthrough = os.path.join(workdir, "passthrough")
            if os.path.exists(os.path.join(passthrough, "report")):
                show_diagnostics(os.path.join(passthrough, "report"),
                                 os.path.join(passthrough, "server.log"))
        return 1
    except Exception as failure:  # unexpected harness failure is loud, not skipped
        print(f"FAIL {args.label}: unexpected error: {failure}", file=sys.stderr)
        workdir = os.path.abspath(args.workdir)
        show_diagnostics(os.path.join(workdir, "report"),
                         os.path.join(workdir, "server.log"))
        if args.phase == "all":
            faults = os.path.join(workdir, "faults")
            if os.path.exists(os.path.join(faults, "report")):
                show_diagnostics(os.path.join(faults, "report"),
                                 os.path.join(faults, "server.log"))
            backing = os.path.join(workdir, "backing")
            if os.path.exists(os.path.join(backing, "report")):
                show_diagnostics(os.path.join(backing, "report"),
                                 os.path.join(backing, "server.log"))
            passthrough = os.path.join(workdir, "passthrough")
            if os.path.exists(os.path.join(passthrough, "report")):
                show_diagnostics(os.path.join(passthrough, "report"),
                                 os.path.join(passthrough, "server.log"))
        return 1


if __name__ == "__main__":
    sys.exit(main())
