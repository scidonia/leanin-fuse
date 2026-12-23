#!/usr/bin/env python3
"""Client-side mounted verification suite for the cached-projection server.

The driver starts the mounted server over a temporary work directory, waits for the
machine-readable READY report, checks the basic mounted fixture (listing, exact virtual/shadow/
remap bytes, deterministic backing bytes, per-scope metadata JSON), verifies the STATS evidence
including kernel passthrough (readsBacking=0), stops the server with SIGTERM, verifies the DONE
clean-unmount report and mountpoint absence from /proc/self/mountinfo, and copies the server
report to --report-out. Every failure prints a loud FAIL line and exits nonzero; a bounded wait
that expires is a failure, never a skip.

Linux FUSE passthrough restricts per-inode backing handles: while one scope holds a backing open
on an inode, a second scope opening that inode with a different backing id receives EIO (errno 5)
even though the daemon registers the backing id; same-scope opens reuse the backing id and
succeed, and after the first handle closes the other scope succeeds. Cross-scope isolation is
therefore checked sequentially and the held-handle EIO rule deterministically instead of
requiring concurrent different-backing handles on one inode. The LeanInFuseDevice.Shim.Abi
surface does not document or expose this protocol rule; this is a library/protocol gap.
"""

import argparse
import contextlib
import ctypes
import errno
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time


BACKING_PATH = ["backing.bin"]
BACKING_SIZE = 262144
SMALL_SIZE = 64
VIRTUAL_BYTES = b"mounted projection virtual file\n"
SHADOW_BYTES = b"shadowed virtual content\n"
DOCS_README_BYTES = b"mounted projection docs readme\n"
PERM_BYTES = b"permission controlled virtual content\n"
USER_A = ("a", 1000, 100)
USER_B = ("b", 2000, 200)
USER_C = ("c", 3001, 3001)
USER_D = ("d", 4001, 4001)
USER_E = ("e", 5001, 5001)
USER_F = ("f", 6001, 6001)
ROOT_ENTRIES = [
    ".metadata.json",
    "alias",
    "backing.bin",
    "broken-metadata",
    "docs",
    "fail-fetch.bin",
    "perm.txt",
    "shadowed.txt",
    "small.bin",
    "virtual.txt",
]
DOCS_ENTRIES = [".metadata.json", "readme.txt"]
READY_TIMEOUT = 30.0
STOP_TIMEOUT = 30.0
COUNTER_KEYS = [
    "opensBacking", "opensVirtual", "readsBacking", "readsVirtual", "metadataRequests",
    "releases", "deniedOpens", "registerFailures", "releaseFailures", "controlApplied",
    "scopes", "scopesNegotiated", "kernelOpens", "reuses", "kernelCloses", "closeFailures",
    "adapterRegisterFailures", "adapterReleases", "activeEntries", "activeHandles",
    "fetches", "cacheHits", "fetchFailures", "metadataLoads", "metadataPersists",
    "readOnlyRefusals",
]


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


def expected_backing_bytes(uid, gid, path_components, size):
    label = "/".join(path_components)
    seed = (uid * 131 + gid * 17 + 7) % 251
    for char in label:
        seed = (seed * 33 + ord(char)) % 251
    return bytes(((seed + index * 17 + 1) % 251) for index in range(size))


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


_LIBC = None


def get_libc():
    global _LIBC
    if _LIBC is None:
        libc = ctypes.CDLL(None, use_errno=True)
        libc.setfsuid.argtypes = [ctypes.c_uint]
        libc.setfsuid.restype = ctypes.c_int
        libc.setfsgid.argtypes = [ctypes.c_uint]
        libc.setfsgid.restype = ctypes.c_int
        _LIBC = libc
    return _LIBC


def current_fsids():
    # /proc/thread-self/status is the per-thread credential view; /proc/self/status resolves to
    # the process leader and would hide per-thread fsuid/fsgid changes.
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
    libc = get_libc()
    ctypes.set_errno(0)
    previous_gid = libc.setfsgid(gid)
    previous_uid = libc.setfsuid(uid)
    observed = current_fsids()
    require(observed == (uid, gid),
            f"{context}: setfsuid/setfsgid to ({uid},{gid}) failed; observed {observed}, "
            f"returns=({previous_uid},{previous_gid}), errno={ctypes.get_errno()}")


@contextlib.contextmanager
def as_user(uid, gid, context="user"):
    old_uid, old_gid = current_fsids()
    if (old_uid, old_gid) != (uid, gid):
        set_fsids(uid, gid, context)
    try:
        yield
    finally:
        if (old_uid, old_gid) != current_fsids():
            set_fsids(old_uid, old_gid, f"restore after {context}")


def read_as_user(uid, gid, path, context="read"):
    with as_user(uid, gid, context):
        with open(path, "rb") as handle:
            return handle.read()


def try_read_as(uid, gid, path, context="read"):
    with as_user(uid, gid, context):
        try:
            with open(path, "rb") as handle:
                return handle.read(), None
        except OSError as exc:
            return None, exc.errno


def cache_path_for(cache_root, uid, gid, path_components):
    return os.path.join(cache_root, "users", str(uid), str(gid), *path_components)


def cache_files(cache_root):
    base = os.path.join(cache_root, "users")
    result = []
    if not os.path.isdir(base):
        return result
    for directory, _subdirs, filenames in os.walk(base):
        for name in filenames:
            full = os.path.join(directory, name)
            result.append(os.path.relpath(full, cache_root))
    return sorted(result)


class ControlChannel:
    def __init__(self, mountpoint, control_path, report_path, proc, label,
                 root_uid, root_gid):
        self.mountpoint = mountpoint
        self.control_path = control_path
        self.report_path = report_path
        self.proc = proc
        self.label = label
        self.root_uid = root_uid
        self.root_gid = root_gid
        self.seq = 0

    def _wait_control(self, seq):
        prefix = f"CONTROL seq={seq} "
        deadline = time.monotonic() + 30.0
        while time.monotonic() < deadline:
            matches = [line for line in read_lines(self.report_path) if line.startswith(prefix)]
            if matches:
                require(len(matches) == 1,
                        f"expected one {prefix} report line, observed {matches!r}")
                return matches[0]
            if self.proc.poll() is not None:
                matches = [
                    line for line in read_lines(self.report_path) if line.startswith(prefix)
                ]
                require(matches, f"server exited {self.proc.returncode} before {prefix}")
                return matches[0]
            time.sleep(0.02)
        raise SuiteFailure(f"timeout waiting for {prefix}")

    def apply(self, command, expected_detail):
        self.seq += 1
        seq = self.seq
        with as_user(self.root_uid, self.root_gid, "control write"):
            with open(self.control_path, "w", encoding="utf-8") as handle:
                handle.write(command + "\n")
            control_name = os.path.join(self.mountpoint, f".control-apply-{seq}")
            stat_errno = None
            try:
                os.stat(control_name)
            except OSError as exc:
                stat_errno = exc.errno
        require(stat_errno == errno.ENOENT,
                f"control lookup seq={seq}: expected ENOENT, observed errno={stat_errno!r}")
        line = self._wait_control(seq)
        expected = f"CONTROL seq={seq} status=ok detail={expected_detail}"
        require(line == expected,
                f"control seq={seq}: expected {expected!r}, observed {line!r}")
        print(f"ok {self.label}: control seq={seq} status=ok detail={expected_detail}")
        if expected_detail == "counters":
            prefix = f"COUNTERS seq={seq} "
            rows = [line for line in read_lines(self.report_path) if line.startswith(prefix)]
            require(len(rows) == 1,
                    f"expected one {prefix} report line, observed {rows!r}")
            fields = parse_kv(rows[0])
            for key in COUNTER_KEYS:
                value = fields.get(key, "")
                require(re.fullmatch(r"[0-9]+", value) is not None,
                        f"COUNTERS seq={seq} {key}={value!r} is not numeric")
            return fields
        return None

    def counters(self):
        return self.apply("counters", "counters")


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


def validate_stats(stats_line):
    fields = parse_kv(stats_line)
    require(fields.get("readsBacking") == "0",
            f"STATS readsBacking={fields.get('readsBacking')!r} (expected 0 for passthrough)")
    for key in [
        "opensBacking", "opensVirtual", "readsVirtual", "metadataRequests", "releases",
        "kernelOpens", "kernelCloses", "scopes", "scopesNegotiated", "fetches",
        "fetchFailures", "cacheHits", "deniedOpens", "metadataLoads", "metadataPersists",
        "activeEntries", "activeHandles", "registerFailures", "releaseFailures",
        "closeFailures", "reuses",
    ]:
        value = fields.get(key, "")
        require(re.fullmatch(r"[0-9]+", value) is not None,
                f"STATS {key}={value!r} is not numeric")
    require(int(fields["opensBacking"]) >= 1,
            f"STATS opensBacking={fields['opensBacking']} (expected >= 1)")
    require(int(fields["opensVirtual"]) >= 1,
            f"STATS opensVirtual={fields['opensVirtual']} (expected >= 1)")
    require(int(fields["readsVirtual"]) >= 1,
            f"STATS readsVirtual={fields['readsVirtual']} (expected >= 1)")
    require(int(fields["kernelOpens"]) >= 1,
            f"STATS kernelOpens={fields['kernelOpens']} (expected >= 1)")
    require(int(fields["kernelCloses"]) == int(fields["kernelOpens"]),
            f"STATS kernelCloses={fields['kernelCloses']} != kernelOpens={fields['kernelOpens']}")
    require(int(fields["activeEntries"]) == 0,
            f"STATS activeEntries={fields['activeEntries']} (expected 0)")
    require(int(fields["activeHandles"]) == 0,
            f"STATS activeHandles={fields['activeHandles']} (expected 0)")
    require(int(fields["registerFailures"]) == 0,
            f"STATS registerFailures={fields['registerFailures']} (expected 0)")
    require(int(fields["releaseFailures"]) == 0,
            f"STATS releaseFailures={fields['releaseFailures']} (expected 0)")
    require(int(fields["closeFailures"]) == 0,
            f"STATS closeFailures={fields['closeFailures']} (expected 0)")
    require(int(fields["scopes"]) >= 1,
            f"STATS scopes={fields['scopes']} (expected >= 1)")
    require(int(fields["scopesNegotiated"]) >= 1,
            f"STATS scopesNegotiated={fields['scopesNegotiated']} (expected >= 1)")
    require(int(fields["fetches"]) >= 1,
            f"STATS fetches={fields['fetches']} (expected >= 1)")
    require(int(fields["metadataLoads"]) >= 1,
            f"STATS metadataLoads={fields['metadataLoads']} (expected >= 1)")
    require(int(fields["metadataPersists"]) >= 1,
            f"STATS metadataPersists={fields['metadataPersists']} (expected >= 1)")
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


def run_suite(args):
    label = args.label
    uid = os.getuid()
    gid = os.getgid()
    workdir = os.path.abspath(args.workdir)
    os.makedirs(workdir, exist_ok=True)
    mountpoint = os.path.join(workdir, "mnt")
    cache_root = os.path.join(workdir, "cache")
    control_path = os.path.join(workdir, "control")
    report_path = os.path.join(workdir, "report")
    server_log = os.path.join(workdir, "server.log")
    for path in [mountpoint, cache_root]:
        os.makedirs(path, exist_ok=True)
    with open(control_path, "w", encoding="utf-8"):
        pass
    if os.path.exists(report_path):
        os.unlink(report_path)
    if os.path.exists(server_log):
        os.unlink(server_log)

    require(os.path.isfile(args.server) and os.access(args.server, os.X_OK),
            f"server executable is missing or not executable: {args.server}")
    if args.lib_dir:
        require(os.path.isdir(args.lib_dir),
                f"lib directory is missing: {args.lib_dir}")
    if args.loader:
        require(os.path.isfile(args.loader),
                f"dynamic loader is missing: {args.loader}")
        require(bool(args.lib_dir),
                "--lib-dir is required when --loader is supplied")

    env = os.environ.copy()
    if args.lib_dir:
        existing = env.get("LD_LIBRARY_PATH", "")
        env["LD_LIBRARY_PATH"] = args.lib_dir + (":" + existing if existing else "")

    if args.loader:
        command = [
            args.loader,
            "--library-path",
            args.lib_dir,
            args.server,
            mountpoint,
            cache_root,
            control_path,
            report_path,
        ]
    else:
        command = [args.server, mountpoint, cache_root, control_path, report_path]

    proc = None
    log_handle = open(server_log, "wb")
    try:
        proc = subprocess.Popen(
            command,
            stdout=log_handle,
            stderr=subprocess.STDOUT,
            env=env,
        )
        ready_line = wait_for_ready(proc, report_path, server_log)
        ready_fields = validate_ready(ready_line, mountpoint, proc.pid)
        print(
            f"ok {label}: READY mountTool={ready_fields['mountTool']} "
            f"mountToolVersion={ready_fields['mountToolVersion']} "
            f"protocol={ready_fields['protocol']} flags={ready_fields['flags']} "
            f"flags2={ready_fields['flags2']} maxStackDepth={ready_fields['maxStackDepth']} "
            f"passthrough={ready_fields['passthrough']} pump={ready_fields['pump']} "
            f"mountpoint={mountpoint}"
        )

        entries = sorted(os.listdir(mountpoint))
        require(entries == ROOT_ENTRIES,
                f"root listing mismatch: observed {entries!r}, expected {ROOT_ENTRIES!r}")
        docs_entries = sorted(os.listdir(os.path.join(mountpoint, "docs")))
        require(docs_entries == DOCS_ENTRIES,
                f"docs listing mismatch: observed {docs_entries!r}, expected {DOCS_ENTRIES!r}")
        alias_entries = sorted(os.listdir(os.path.join(mountpoint, "alias")))
        require(alias_entries == DOCS_ENTRIES,
                f"alias listing mismatch: observed {alias_entries!r}, expected {DOCS_ENTRIES!r}")
        print(f"ok {label}: listing root={len(entries)} docs={len(docs_entries)} alias={len(alias_entries)}")

        backing_expected = expected_backing_bytes(uid, gid, BACKING_PATH, BACKING_SIZE)
        backing_actual = read_bytes(os.path.join(mountpoint, "backing.bin"))
        require(len(backing_actual) == BACKING_SIZE,
                f"backing.bin size {len(backing_actual)} != {BACKING_SIZE}")
        require(backing_actual == backing_expected,
                "backing.bin bytes differ from the deterministic fixture bytes")
        print(f"ok {label}: backing path=backing.bin bytes={len(backing_actual)} exact=1")

        virtual_actual = read_bytes(os.path.join(mountpoint, "virtual.txt"))
        require(virtual_actual == VIRTUAL_BYTES,
                f"virtual.txt bytes differ: observed {virtual_actual!r}")
        print(f"ok {label}: virtual path=virtual.txt bytes={len(virtual_actual)} exact=1")

        shadow_actual = read_bytes(os.path.join(mountpoint, "shadowed.txt"))
        require(shadow_actual == SHADOW_BYTES,
                f"shadowed.txt bytes differ: observed {shadow_actual!r}")
        print(f"ok {label}: shadow path=shadowed.txt bytes={len(shadow_actual)} exact=1")

        readme_actual = read_bytes(os.path.join(mountpoint, "docs", "readme.txt"))
        require(readme_actual == DOCS_README_BYTES,
                f"docs/readme.txt bytes differ: observed {readme_actual!r}")
        print(f"ok {label}: readme path=docs/readme.txt bytes={len(readme_actual)} exact=1")

        remap_actual = read_bytes(os.path.join(mountpoint, "alias", "readme.txt"))
        require(remap_actual == DOCS_README_BYTES,
                f"alias/readme.txt bytes differ: observed {remap_actual!r}")
        print(f"ok {label}: remap path=alias/readme.txt bytes={len(remap_actual)} exact=1")

        metadata_text = read_text(os.path.join(mountpoint, "docs", ".metadata.json"))
        metadata_obj = json.loads(metadata_text)
        expected_metadata = {
            "version": 1,
            "entries": [
                ["directory", "docs"],
                ["generated-for", f"uid={uid},gid={gid}"],
                ["metadata-version", "1"],
            ],
        }
        require(metadata_obj == expected_metadata,
                f"docs/.metadata.json content {metadata_obj!r} != {expected_metadata!r}")
        print(
            f"ok {label}: metadata path=docs/.metadata.json version=1 "
            f"generated-for=uid={uid},gid={gid} exact=1"
        )
        alias_metadata_obj = json.loads(read_text(os.path.join(mountpoint, "alias", ".metadata.json")))
        require(alias_metadata_obj == expected_metadata,
                f"alias/.metadata.json content {alias_metadata_obj!r} != {expected_metadata!r}")
        print(f"ok {label}: metadata-remap path=alias/.metadata.json version=1 exact=1")

        # --- S3 multi-user credentials, permissions, metadata snapshots, userspace paths ---
        root_uid, root_gid = uid, gid
        channel = ControlChannel(mountpoint, control_path, report_path, proc, label,
                                 root_uid, root_gid)

        def counter_delta(before, after, key):
            return int(after[key]) - int(before[key])

        for name, user_uid, user_gid in (USER_A, USER_B, USER_C):
            with as_user(user_uid, user_gid, f"user {name}"):
                fsuid, fsgid = current_fsids()
                require((fsuid, fsgid) == (user_uid, user_gid),
                        f"user {name}: expected fsuid/fsgid ({user_uid},{user_gid}), "
                        f"observed ({fsuid},{fsgid})")
                print(
                    f"ok {label}: credentials user={name} uid={user_uid} gid={user_gid} "
                    f"fsuid={fsuid} fsgid={fsgid}"
                )

        perm_path = os.path.join(mountpoint, "perm.txt")

        def check_perm(stage, user, expect_allowed):
            name, user_uid, user_gid = user
            data, err = try_read_as(user_uid, user_gid, perm_path, f"perm {stage} {name}")
            if expect_allowed:
                require(err is None and data == PERM_BYTES,
                        f"perm {stage} user {name}: expected exact perm bytes, "
                        f"observed errno={err!r} bytes={data!r}")
                print(
                    f"ok {label}: user-perm user={name} uid={user_uid} gid={user_gid} "
                    f"stage={stage} result=allowed bytes={len(data)} exact=1"
                )
            else:
                require(err == errno.EACCES,
                        f"perm {stage} user {name}: expected EACCES ({errno.EACCES}), "
                        f"observed errno={err!r} bytes={data!r}")
                print(
                    f"ok {label}: user-perm user={name} uid={user_uid} gid={user_gid} "
                    f"stage={stage} result=denied errno={err}"
                )

        check_perm("base", USER_A, True)
        check_perm("base", USER_B, False)
        check_perm("base", USER_C, False)
        channel.apply("shadow-perm perm.txt 256 2000 200", "shadow-perm")
        check_perm("owner-b", USER_A, False)
        check_perm("owner-b", USER_B, True)
        check_perm("owner-b", USER_C, False)
        channel.apply("shadow-perm perm.txt a", "shadow-perm")
        check_perm("restored", USER_A, True)
        check_perm("restored", USER_B, False)
        check_perm("restored", USER_C, False)

        docs_readme_path = os.path.join(mountpoint, "docs", "readme.txt")
        channel.apply("policy-deny docs/readme.txt perm", "policy-deny")
        policy_before = channel.counters()
        for name, user_uid, user_gid in (USER_A, USER_B):
            data, err = try_read_as(user_uid, user_gid, docs_readme_path,
                                    f"policy deny docs/readme {name}")
            require(err == errno.EPERM,
                    f"policy deny docs/readme user {name}: expected EPERM ({errno.EPERM}), "
                    f"observed errno={err!r} bytes={data!r}")
            print(
                f"ok {label}: policy path=docs/readme.txt stage=deny user={name} "
                f"result=denied errno={err}"
            )
        policy_after = channel.counters()
        for key in ("fetches", "fetchFailures", "metadataLoads", "metadataPersists",
                    "opensVirtual", "opensBacking", "readsBacking", "readsVirtual"):
            require(counter_delta(policy_before, policy_after, key) == 0,
                    f"policy deny docs/readme changed {key}: "
                    f"before={policy_before[key]} after={policy_after[key]}")
        require(counter_delta(policy_before, policy_after, "deniedOpens") == 2,
                "policy deny docs/readme expected deniedOpens delta 2, observed "
                f"{counter_delta(policy_before, policy_after, 'deniedOpens')}")
        print(
            f"ok {label}: policy-deny path=docs/readme.txt fetch-delta=0 "
            f"metadata-load-delta=0 metadata-persist-delta=0 opensVirtual-delta=0 "
            f"deniedOpens-delta=2"
        )
        channel.apply("policy-mode docs/readme.txt", "policy-mode")
        for name, user_uid, user_gid in (USER_A, USER_B):
            data, err = try_read_as(user_uid, user_gid, docs_readme_path,
                                    f"policy mode docs/readme {name}")
            require(err is None and data == DOCS_README_BYTES,
                    f"policy mode docs/readme user {name}: expected exact readme bytes, "
                    f"observed errno={err!r} bytes={data!r}")
            print(
                f"ok {label}: policy path=docs/readme.txt stage=mode user={name} "
                f"result=allowed bytes={len(data)} exact=1"
            )

        small_path = os.path.join(mountpoint, "small.bin")
        channel.apply("policy-deny small.bin perm", "policy-deny")
        small_before = channel.counters()
        data, err = try_read_as(USER_A[1], USER_A[2], small_path, "policy deny small A")
        require(err == errno.EPERM,
                f"policy deny small.bin user a: expected EPERM, observed errno={err!r}")
        print(
            f"ok {label}: policy-backing path=small.bin stage=deny user=a "
            f"result=denied errno={err}"
        )
        small_after_deny = channel.counters()
        for key in ("fetches", "fetchFailures", "opensBacking", "kernelOpens",
                    "metadataLoads", "metadataPersists", "readsBacking"):
            require(counter_delta(small_before, small_after_deny, key) == 0,
                    f"policy deny small.bin changed {key}: "
                    f"before={small_before[key]} after={small_after_deny[key]}")
        require(counter_delta(small_before, small_after_deny, "deniedOpens") == 1,
                "policy deny small.bin expected deniedOpens delta 1")
        print(
            f"ok {label}: policy-backing-deny path=small.bin fetch-delta=0 "
            f"opensBacking-delta=0 kernelOpens-delta=0 metadata-load-delta=0 "
            f"deniedOpens-delta=1"
        )
        channel.apply("policy-mode small.bin", "policy-mode")
        small_allow_before = channel.counters()
        small_expected = expected_backing_bytes(1000, 100, ["small.bin"], SMALL_SIZE)
        data, err = try_read_as(USER_A[1], USER_A[2], small_path, "policy mode small A")
        require(err is None and data == small_expected,
                f"policy mode small.bin user a: expected exact backing bytes, "
                f"observed errno={err!r} bytes={data!r}")
        print(
            f"ok {label}: policy-backing path=small.bin stage=mode user=a "
            f"result=allowed bytes={len(data)} exact=1"
        )
        small_allow_after = channel.counters()
        require(counter_delta(small_allow_before, small_allow_after, "fetches") == 1,
                "policy mode small.bin expected fetches delta 1")
        require(counter_delta(small_allow_before, small_allow_after, "opensBacking") == 1,
                "policy mode small.bin expected opensBacking delta 1")
        require(counter_delta(small_allow_before, small_allow_after, "kernelOpens") == 1,
                "policy mode small.bin expected kernelOpens delta 1")
        require(counter_delta(small_allow_before, small_allow_after, "metadataLoads") == 0,
                "policy mode small.bin expected metadataLoads delta 0")
        require(counter_delta(small_allow_before, small_allow_after, "fetchFailures") == 0,
                "policy mode small.bin expected fetchFailures delta 0")
        small_cache_path = os.path.join(cache_root, "users", "1000", "100", "small.bin")
        require(os.path.isfile(small_cache_path)
                and read_bytes(small_cache_path) == small_expected,
                f"small.bin cache file {small_cache_path} missing or wrong bytes")
        print(
            f"ok {label}: policy-backing-allow path=small.bin fetch-delta=1 "
            f"opensBacking-delta=1 kernelOpens-delta=1 metadata-load-delta=0"
        )
        print(
            f"ok {label}: user-cache user=a uid=1000 gid=100 path=small.bin "
            f"bytes={len(small_expected)} exact=1"
        )

        docs_meta_path = os.path.join(mountpoint, "docs", ".metadata.json")
        alias_meta_path = os.path.join(mountpoint, "alias", ".metadata.json")
        expected_a_v1 = expected_metadata_bytes(1000, 100, "docs", 1)
        expected_b_v1 = expected_metadata_bytes(2000, 200, "docs", 1)
        expected_a_v10 = expected_metadata_bytes(1000, 100, "docs", 10)
        require(expected_a_v1 != expected_b_v1,
                "expected per-user metadata bytes must differ between users a and b")

        with as_user(1000, 100, "open A docs metadata v1"):
            fd_a = os.open(docs_meta_path, os.O_RDONLY)
            old_v1 = os.read(fd_a, 4096)
        require(old_v1 == expected_a_v1,
                f"A docs/.metadata.json v1 bytes {old_v1!r} != expected {expected_a_v1!r}")
        print(
            f"ok {label}: user-metadata user=a uid=1000 gid=100 path=docs/.metadata.json "
            f"version=1 generated-for=uid=1000,gid=100 bytes={len(old_v1)} exact=1"
        )
        alias_a_v1 = read_as_user(1000, 100, alias_meta_path, "A alias metadata v1")
        require(alias_a_v1 == expected_a_v1,
                f"A alias/.metadata.json v1 bytes {alias_a_v1!r} != {expected_a_v1!r}")
        print(
            f"ok {label}: user-metadata-remap user=a uid=1000 gid=100 "
            f"path=alias/.metadata.json version=1 bytes={len(alias_a_v1)} exact=1"
        )
        docs_b_v1, err = try_read_as(2000, 200, docs_meta_path, "B docs metadata v1")
        require(err is None and docs_b_v1 == expected_b_v1,
                f"B docs/.metadata.json v1: errno={err!r} bytes={docs_b_v1!r} "
                f"expected={expected_b_v1!r}")
        print(
            f"ok {label}: user-metadata user=b uid=2000 gid=200 path=docs/.metadata.json "
            f"version=1 generated-for=uid=2000,gid=200 bytes={len(docs_b_v1)} exact=1"
        )
        alias_b_v1, err = try_read_as(2000, 200, alias_meta_path, "B alias metadata v1")
        require(err is None and alias_b_v1 == expected_b_v1,
                f"B alias/.metadata.json v1: errno={err!r} bytes={alias_b_v1!r} "
                f"expected={expected_b_v1!r}")
        print(
            f"ok {label}: user-metadata-remap user=b uid=2000 gid=200 "
            f"path=alias/.metadata.json version=1 bytes={len(alias_b_v1)} exact=1"
        )
        with as_user(1000, 100, "read A metadata fd after B"):
            os.lseek(fd_a, 0, os.SEEK_SET)
            old_after_b_initial = os.read(fd_a, 4096)
        require(old_after_b_initial == expected_a_v1,
                f"A metadata fd after B read: bytes={old_after_b_initial!r} "
                f"expected={expected_a_v1!r}")
        print(
            f"ok {label}: metadata-isolation-fd user=a uid=1000 gid=100 after-user=b "
            f"pinned=1 bytes={len(old_after_b_initial)} exact=1"
        )
        cache_a_meta = os.path.join(cache_root, "users", "1000", "100", "docs",
                                    ".metadata.json")
        cache_b_meta = os.path.join(cache_root, "users", "2000", "200", "docs",
                                    ".metadata.json")
        require(os.path.isfile(cache_a_meta)
                and read_bytes(cache_a_meta) == expected_a_v1,
                f"A metadata cache {cache_a_meta} missing or wrong v1 bytes")
        require(os.path.isfile(cache_b_meta)
                and read_bytes(cache_b_meta) == expected_b_v1,
                f"B metadata cache {cache_b_meta} missing or wrong v1 bytes")
        print(
            f"ok {label}: user-cache user=a uid=1000 gid=100 path=docs/.metadata.json "
            f"version=1 bytes={len(expected_a_v1)} exact=1"
        )
        print(
            f"ok {label}: user-cache user=b uid=2000 gid=200 path=docs/.metadata.json "
            f"version=1 bytes={len(expected_b_v1)} exact=1"
        )

        channel.apply("metadata 1000 100 docs 10", "metadata")
        with as_user(1000, 100, "read A metadata fd after update"):
            os.lseek(fd_a, 0, os.SEEK_SET)
            old_after_control = os.read(fd_a, 4096)
        require(old_after_control == expected_a_v1,
                f"A metadata fd after update: bytes={old_after_control!r} "
                f"expected pinned {expected_a_v1!r}")
        new_a_v10, err = try_read_as(1000, 100, docs_meta_path, "A docs metadata v10")
        require(err is None and new_a_v10 == expected_a_v10,
                f"A docs/.metadata.json v10: errno={err!r} bytes={new_a_v10!r} "
                f"expected={expected_a_v10!r}")
        print(
            f"ok {label}: user-metadata user=a uid=1000 gid=100 path=docs/.metadata.json "
            f"version=10 generated-for=uid=1000,gid=100 bytes={len(new_a_v10)} exact=1"
        )
        with as_user(1000, 100, "read A metadata fd after new open"):
            os.lseek(fd_a, 0, os.SEEK_SET)
            old_after_new = os.read(fd_a, 4096)
        require(old_after_new == expected_a_v1,
                f"A metadata fd after new open: bytes={old_after_new!r} "
                f"expected pinned {expected_a_v1!r}")
        alias_a_v10 = read_as_user(1000, 100, alias_meta_path, "A alias metadata v10")
        require(alias_a_v10 == expected_a_v10,
                f"A alias/.metadata.json v10 bytes {alias_a_v10!r} != {expected_a_v10!r}")
        print(
            f"ok {label}: user-metadata-remap user=a uid=1000 gid=100 "
            f"path=alias/.metadata.json version=10 bytes={len(alias_a_v10)} exact=1"
        )
        docs_b_after, err = try_read_as(2000, 200, docs_meta_path, "B docs metadata after A update")
        require(err is None and docs_b_after == expected_b_v1,
                f"B docs/.metadata.json after A update: errno={err!r} bytes={docs_b_after!r} "
                f"expected={expected_b_v1!r}")
        with as_user(1000, 100, "read A metadata fd after B read"):
            os.lseek(fd_a, 0, os.SEEK_SET)
            old_after_b = os.read(fd_a, 4096)
        require(old_after_b == expected_a_v1,
                f"A metadata fd after B read following update: bytes={old_after_b!r} "
                f"expected pinned {expected_a_v1!r}")
        with as_user(1000, 100, "close A metadata fd"):
            os.close(fd_a)
        require(read_bytes(cache_a_meta) == expected_a_v10,
                f"A metadata cache did not update to version 10 bytes")
        require(read_bytes(cache_b_meta) == expected_b_v1,
                f"B metadata cache changed from version 1 bytes")
        print(
            f"ok {label}: user-cache user=a uid=1000 gid=100 path=docs/.metadata.json "
            f"version=10 bytes={len(expected_a_v10)} exact=1"
        )
        print(
            f"ok {label}: user-cache user=b uid=2000 gid=200 path=docs/.metadata.json "
            f"version=1 bytes={len(expected_b_v1)} exact=1"
        )
        print(
            f"ok {label}: metadata-snapshot user=a old-version=1 old-bytes={len(expected_a_v1)} "
            f"after-control=1 after-new-open=1 after-user-b=1 new-version=10 "
            f"new-bytes={len(expected_a_v10)} b-version=1 b-bytes={len(expected_b_v1)} pinned=1"
        )

        shadow_path = os.path.join(mountpoint, "shadowed.txt")
        alias_readme_path = os.path.join(mountpoint, "alias", "readme.txt")
        userspace_before = channel.counters()
        for name, user_uid, user_gid in (USER_A, USER_B, USER_C):
            data, err = try_read_as(user_uid, user_gid, shadow_path, f"shadow {name}")
            require(err is None and data == SHADOW_BYTES,
                    f"shadowed.txt user {name}: expected exact shadow bytes, "
                    f"observed errno={err!r} bytes={data!r}")
            print(
                f"ok {label}: user-shadow user={name} uid={user_uid} gid={user_gid} "
                f"path=shadowed.txt bytes={len(data)} exact=1"
            )
            data, err = try_read_as(user_uid, user_gid, alias_readme_path, f"remap {name}")
            require(err is None and data == DOCS_README_BYTES,
                    f"alias/readme.txt user {name}: expected exact readme bytes, "
                    f"observed errno={err!r} bytes={data!r}")
            print(
                f"ok {label}: user-remap user={name} uid={user_uid} gid={user_gid} "
                f"path=alias/readme.txt bytes={len(data)} exact=1"
            )
        print(
            f"ok {label}: userspace-content shadow-identical=1 remap-identical=1 users=3"
        )
        userspace_after = channel.counters()
        for key in ("fetches", "fetchFailures", "metadataLoads", "metadataPersists",
                    "opensBacking", "readsBacking", "kernelOpens", "kernelCloses"):
            require(counter_delta(userspace_before, userspace_after, key) == 0,
                    f"shadow/remap userspace reads changed {key}: "
                    f"before={userspace_before[key]} after={userspace_after[key]}")
        opens_virtual_delta = counter_delta(userspace_before, userspace_after, "opensVirtual")
        reads_virtual_delta = counter_delta(userspace_before, userspace_after, "readsVirtual")
        require(opens_virtual_delta == 6,
                f"shadow/remap expected opensVirtual delta 6, observed {opens_virtual_delta}")
        require(reads_virtual_delta >= 6,
                f"shadow/remap expected readsVirtual delta >= 6, observed {reads_virtual_delta}")
        print(
            f"ok {label}: userspace-counters opensVirtual-delta={opens_virtual_delta} "
            f"readsVirtual-delta={reads_virtual_delta} opensBacking-delta=0 "
            f"readsBacking-delta=0 kernelOpens-delta=0 fetches-delta=0 "
            f"metadata-load-delta=0"
        )

        expected_cache_files = [
            "users/0/0/backing.bin",
            "users/0/0/docs/.metadata.json",
            "users/1000/100/docs/.metadata.json",
            "users/1000/100/small.bin",
            "users/2000/200/docs/.metadata.json",
        ]
        actual_cache_files = cache_files(cache_root)
        require(actual_cache_files == expected_cache_files,
                f"cache file set {actual_cache_files!r} != {expected_cache_files!r}")
        require(not any("shadowed.txt" in path or "alias" in path
                        for path in actual_cache_files),
                f"shadowed/remap paths must not create cache files: {actual_cache_files!r}")
        require(not os.path.isdir(os.path.join(cache_root, "users", "3001")),
                "user c scope directory must not exist in the cache")
        root_meta_expected = expected_metadata_bytes(root_uid, root_gid, "docs", 1)
        root_backing_expected = expected_backing_bytes(
            root_uid, root_gid, BACKING_PATH, BACKING_SIZE)
        require(read_bytes(os.path.join(cache_root, "users", "0", "0", "docs",
                                        ".metadata.json")) == root_meta_expected,
                "root docs metadata cache bytes mismatch")
        require(read_bytes(os.path.join(cache_root, "users", "0", "0",
                                        "backing.bin")) == root_backing_expected,
                "root backing.bin cache bytes mismatch")
        require(read_bytes(cache_a_meta) == expected_a_v10,
                "A docs metadata cache bytes mismatch after update")
        require(read_bytes(cache_b_meta) == expected_b_v1,
                "B docs metadata cache bytes mismatch")
        require(read_bytes(small_cache_path) == small_expected,
                "A small.bin cache bytes mismatch")
        print(
            f"ok {label}: cache-isolation files={len(actual_cache_files)} "
            f"shadow-files=0 alias-files=0 c-scope-absent=1 exact=1"
        )
        print(
            f"ok {label}: cache-content root-metadata-v1=1 a-metadata-v10=1 "
            f"b-metadata-v1=1 a-small-exact=1 root-backing-exact=1"
        )

        # S3 checkpoint evidence keeps the previously pinned final-relations values intact.
        s3_snapshot = channel.counters()
        require(int(s3_snapshot["fetches"]) == 2,
                f"S3 checkpoint fetches={s3_snapshot['fetches']} (expected 2)")
        require(int(s3_snapshot["opensBacking"]) == 2,
                f"S3 checkpoint opensBacking={s3_snapshot['opensBacking']} (expected 2)")
        require(int(s3_snapshot["kernelOpens"]) == 2,
                f"S3 checkpoint kernelOpens={s3_snapshot['kernelOpens']} (expected 2)")
        require(int(s3_snapshot["kernelCloses"]) == 2,
                f"S3 checkpoint kernelCloses={s3_snapshot['kernelCloses']} (expected 2)")
        require(int(s3_snapshot["readsBacking"]) == 0,
                f"S3 checkpoint readsBacking={s3_snapshot['readsBacking']} (expected 0)")
        require(int(s3_snapshot["scopes"]) == 2,
                f"S3 checkpoint scopes={s3_snapshot['scopes']} (expected 2)")
        require(int(s3_snapshot["scopesNegotiated"]) == 2,
                f"S3 checkpoint scopesNegotiated={s3_snapshot['scopesNegotiated']} (expected 2)")
        require(int(s3_snapshot["metadataPersists"]) >= 4,
                f"S3 checkpoint metadataPersists={s3_snapshot['metadataPersists']} (expected >= 4)")
        require(int(s3_snapshot["deniedOpens"]) >= 9,
                f"S3 checkpoint deniedOpens={s3_snapshot['deniedOpens']} (expected >= 9)")
        print(
            f"ok {label}: final-relations fetches={s3_snapshot['fetches']} "
            f"opensBacking={s3_snapshot['opensBacking']} "
            f"kernelOpens={s3_snapshot['kernelOpens']} "
            f"kernelCloses={s3_snapshot['kernelCloses']} "
            f"readsBacking={s3_snapshot['readsBacking']} "
            f"scopes={s3_snapshot['scopes']} "
            f"scopesNegotiated={s3_snapshot['scopesNegotiated']} "
            f"opensVirtual={s3_snapshot['opensVirtual']} "
            f"readsVirtual={s3_snapshot['readsVirtual']} "
            f"metadataPersists={s3_snapshot['metadataPersists']} "
            f"deniedOpens={s3_snapshot['deniedOpens']}"
        )

        # --- S4 cache miss/hit, concurrency, error paths, and per-user isolation ---
        backing_path = os.path.join(mountpoint, "backing.bin")
        d_uid, d_gid = USER_D[1], USER_D[2]
        e_uid, e_gid = USER_E[1], USER_E[2]
        f_uid, f_gid = USER_F[1], USER_F[2]
        d_expected = expected_backing_bytes(d_uid, d_gid, BACKING_PATH, BACKING_SIZE)
        e_expected = expected_backing_bytes(e_uid, e_gid, BACKING_PATH, BACKING_SIZE)
        f_expected = expected_backing_bytes(f_uid, f_gid, BACKING_PATH, BACKING_SIZE)
        a_backing_expected = expected_backing_bytes(1000, 100, BACKING_PATH, BACKING_SIZE)
        b_backing_expected = expected_backing_bytes(2000, 200, BACKING_PATH, BACKING_SIZE)

        def run_concurrent_reads(scenario, specs, path):
            count = len(specs)
            barrier = threading.Barrier(count)
            results = [None] * count
            errors = []

            def worker(index, name, user_uid, user_gid, expected):
                stage = "credentials"
                try:
                    with as_user(user_uid, user_gid, f"{scenario} {name}"):
                        fsuid, fsgid = current_fsids()
                        require((fsuid, fsgid) == (user_uid, user_gid),
                                f"{scenario} {name}: per-thread fsuid/fsgid "
                                f"({fsuid},{fsgid}) != ({user_uid},{user_gid})")
                        stage = "barrier"
                        barrier.wait(timeout=60.0)
                        stage = "open"
                        fd = os.open(path, os.O_RDONLY)
                        try:
                            stage = "read"
                            chunks = []
                            while True:
                                chunk = os.read(fd, 65536)
                                if not chunk:
                                    break
                                chunks.append(chunk)
                            data = b"".join(chunks)
                        finally:
                            os.close(fd)
                        stage = "verify"
                        require(data == expected,
                                f"{scenario} {name}: bytes mismatch len={len(data)} "
                                f"expected={len(expected)}")
                        results[index] = len(data)
                except BaseException as exc:
                    results[index] = None
                    errors.append((name, stage, f"{type(exc).__name__}: {exc}"))
                    try:
                        barrier.abort()
                    except Exception:
                        pass

            threads = []
            for index, (name, user_uid, user_gid, expected) in enumerate(specs):
                thread = threading.Thread(
                    target=worker,
                    args=(index, name, user_uid, user_gid, expected),
                    name=f"{scenario}-{index}",
                    daemon=True,
                )
                threads.append(thread)
                thread.start()
            deadline = time.monotonic() + 90.0
            for thread in threads:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise SuiteFailure(f"{scenario}: thread join watchdog expired")
                thread.join(remaining)
                if thread.is_alive():
                    raise SuiteFailure(
                        f"{scenario}: thread {thread.name} did not finish within watchdog")
            require(not errors, f"{scenario}: worker errors: {errors!r}")
            require(all(result is not None for result in results),
                    f"{scenario}: incomplete thread results {results!r}")
            require(current_fsids() == (root_uid, root_gid),
                    f"{scenario}: main thread credentials changed to {current_fsids()} "
                    f"after joins")
            return results

        # (1a) fresh scope D: miss then hit on backing.bin
        d_cache = cache_path_for(cache_root, d_uid, d_gid, BACKING_PATH)
        require(not os.path.exists(d_cache),
                f"D cache path unexpectedly exists before miss: {d_cache}")
        before = channel.counters()
        d_data, err = try_read_as(d_uid, d_gid, backing_path, "S4 D miss")
        require(err is None and d_data == d_expected,
                f"S4 D backing miss: errno={err!r} len={len(d_data or b'')} "
                f"expected={len(d_expected)}")
        require(os.path.isfile(d_cache) and os.path.getsize(d_cache) == BACKING_SIZE
                and read_bytes(d_cache) == d_expected,
                f"D cache file {d_cache} missing or wrong bytes after miss")
        after = channel.counters()
        require(counter_delta(before, after, "fetches") == 1,
                f"S4 D miss fetches delta {counter_delta(before, after, 'fetches')} != 1")
        require(counter_delta(before, after, "cacheHits") == 0,
                f"S4 D miss cacheHits delta {counter_delta(before, after, 'cacheHits')} != 0")
        require(counter_delta(before, after, "fetchFailures") == 0,
                f"S4 D miss fetchFailures delta != 0")
        require(counter_delta(before, after, "opensBacking") == 1,
                f"S4 D miss opensBacking delta != 1")
        require(counter_delta(before, after, "kernelOpens") == 1,
                f"S4 D miss kernelOpens delta {counter_delta(before, after, 'kernelOpens')} != 1")
        require(counter_delta(before, after, "readsBacking") == 0,
                f"S4 D miss readsBacking delta != 0")
        require(counter_delta(before, after, "deniedOpens") == 0,
                f"S4 D miss deniedOpens delta != 0")
        print(
            f"ok {label}: s4-cache-miss user=d uid={d_uid} gid={d_gid} path=backing.bin "
            f"bytes={len(d_data)} fetches-delta=1 cacheHits-delta=0 opensBacking-delta=1 "
            f"kernelOpens-delta=1 exact=1 cache-exact=1"
        )

        d_stat_before = os.stat(d_cache)
        before = channel.counters()
        d_hit_data, err = try_read_as(d_uid, d_gid, backing_path, "S4 D hit")
        require(err is None and d_hit_data == d_expected,
                f"S4 D backing hit: errno={err!r} len={len(d_hit_data or b'')} "
                f"expected={len(d_expected)}")
        after = channel.counters()
        d_stat_after = os.stat(d_cache)
        require(read_bytes(d_cache) == d_expected
                and d_stat_after.st_size == d_stat_before.st_size
                and d_stat_after.st_mtime_ns == d_stat_before.st_mtime_ns,
                f"D cache file {d_cache} changed during hit")
        hit_cache_hits = counter_delta(before, after, "cacheHits")
        require(counter_delta(before, after, "fetches") == 0,
                f"S4 D hit fetches delta {counter_delta(before, after, 'fetches')} != 0")
        require(hit_cache_hits >= 1,
                f"S4 D hit cacheHits delta {hit_cache_hits} < 1")
        require(counter_delta(before, after, "opensBacking") == 1,
                f"S4 D hit opensBacking delta {counter_delta(before, after, 'opensBacking')} != 1")
        require(counter_delta(before, after, "fetchFailures") == 0,
                f"S4 D hit fetchFailures delta != 0")
        require(counter_delta(before, after, "readsBacking") == 0,
                f"S4 D hit readsBacking delta != 0")
        print(
            f"ok {label}: s4-cache-hit user=d uid={d_uid} gid={d_gid} path=backing.bin "
            f"bytes={len(d_hit_data)} fetches-delta=0 cacheHits-delta={hit_cache_hits} "
            f"opensBacking-delta=1 cache-file-unchanged=1 exact=1"
        )

        # (1b) distinct cold scope E fetches independently and keeps own bytes.
        e_cache = cache_path_for(cache_root, e_uid, e_gid, BACKING_PATH)
        require(not os.path.exists(e_cache),
                f"E cache path unexpectedly exists before cold fetch: {e_cache}")
        before = channel.counters()
        e_data, err = try_read_as(e_uid, e_gid, backing_path, "S4 E cold")
        require(err is None and e_data == e_expected,
                f"S4 E backing cold: errno={err!r} len={len(e_data or b'')} "
                f"expected={len(e_expected)}")
        after = channel.counters()
        require(os.path.isfile(e_cache) and read_bytes(e_cache) == e_expected,
                f"E cache file {e_cache} missing or wrong bytes")
        require(counter_delta(before, after, "fetches") == 1,
                f"S4 E fetches delta {counter_delta(before, after, 'fetches')} != 1")
        require(counter_delta(before, after, "cacheHits") == 0,
                f"S4 E cacheHits delta {counter_delta(before, after, 'cacheHits')} != 0")
        require(counter_delta(before, after, "opensBacking") == 1,
                f"S4 E opensBacking delta != 1")
        require(counter_delta(before, after, "kernelOpens") == 1,
                f"S4 E kernelOpens delta {counter_delta(before, after, 'kernelOpens')} != 1")
        require(d_expected != e_expected and read_bytes(d_cache) == d_expected,
                "D/E scope backing bytes are not distinct or D cache changed")
        print(
            f"ok {label}: s4-scope-isolation user=e uid={e_uid} gid={e_gid} path=backing.bin "
            f"bytes={len(e_data)} fetches-delta=1 cacheHits-delta=0 opensBacking-delta=1 "
            f"kernelOpens-delta=1 distinct-from=d exact=1 cache-exact=1"
        )

        # (2a) N=8 threads, same cold scope F, same backing path.
        f_cache = cache_path_for(cache_root, f_uid, f_gid, BACKING_PATH)
        require(not os.path.exists(f_cache),
                f"F cache path unexpectedly exists before concurrent cold fetch: {f_cache}")
        before = channel.counters()
        same_specs = [
            (f"thread{index}", f_uid, f_gid, f_expected) for index in range(8)
        ]
        same_results = run_concurrent_reads("S4 same-scope concurrency", same_specs,
                                            backing_path)
        after = channel.counters()
        require(all(result == BACKING_SIZE for result in same_results),
                f"S4 same-scope concurrency incomplete sizes: {same_results!r}")
        require(os.path.isfile(f_cache) and read_bytes(f_cache) == f_expected,
                f"F cache file {f_cache} missing or wrong bytes")
        require(counter_delta(before, after, "fetches") == 1,
                f"S4 same-scope fetches delta {counter_delta(before, after, 'fetches')} != 1")
        same_hits = counter_delta(before, after, "cacheHits")
        require(same_hits >= 7,
                f"S4 same-scope cacheHits delta {same_hits} < 7")
        require(counter_delta(before, after, "opensBacking") == 8,
                f"S4 same-scope opensBacking delta "
                f"{counter_delta(before, after, 'opensBacking')} != 8")
        require(counter_delta(before, after, "readsBacking") == 0,
                f"S4 same-scope readsBacking delta != 0")
        require(counter_delta(before, after, "fetchFailures") == 0,
                f"S4 same-scope fetchFailures delta != 0")
        require(counter_delta(before, after, "deniedOpens") == 0,
                f"S4 same-scope deniedOpens delta != 0")
        require(int(after["kernelCloses"]) == int(after["kernelOpens"]),
                f"S4 same-scope kernelCloses={after['kernelCloses']} != "
                f"kernelOpens={after['kernelOpens']} after joins")
        require(int(after["activeEntries"]) == 0 and int(after["activeHandles"]) == 0,
                f"S4 same-scope active entries/handles nonzero after joins: "
                f"{after['activeEntries']}/{after['activeHandles']}")
        same_kernel_delta = counter_delta(before, after, "kernelOpens")
        same_reuses = counter_delta(before, after, "reuses")
        require(same_reuses >= 1,
                f"S4 same-scope reuses delta {same_reuses} < 1")
        print(
            f"ok {label}: s4-concurrency-same user=f uid={f_uid} gid={f_gid} path=backing.bin "
            f"threads=8 creds-per-thread=verified restored=1 exact=1 fetches-delta=1 "
            f"cacheHits-delta={same_hits} opensBacking-delta=8 readsBacking-delta=0 "
            f"kernelOpens-delta={same_kernel_delta} reuses-delta={same_reuses} "
            f"kernelCloses-equals-opens=1 activeEntries=0 activeHandles=0 cache-exact=1"
        )

        # Linux FUSE passthrough per-inode different-backing-handle rule:
        # while one scope holds a backing handle on an inode, a second scope opening
        # that inode with a different backing id receives EIO (errno 5) from the
        # kernel even though the daemon registered the backing id and returned a
        # successful open reply. Same-scope opens reuse the backing id and succeed;
        # after the first handle closes the other scope succeeds. Cross-scope
        # isolation is therefore checked serially and the held-handle EIO rule
        # deterministically instead of requiring concurrent different-backing
        # handles on one inode. Library gap: LeanInFuseDevice.Shim.Abi and its docs
        # do not state or expose this per-inode restriction.
        def read_explicit_as(user_uid, user_gid, path, description):
            with as_user(user_uid, user_gid, description):
                fd = os.open(path, os.O_RDONLY)
                try:
                    chunks = []
                    while True:
                        chunk = os.read(fd, 65536)
                        if not chunk:
                            break
                        chunks.append(chunk)
                    return b"".join(chunks)
                finally:
                    os.close(fd)

        def read_fd_from_start(fd):
            os.lseek(fd, 0, os.SEEK_SET)
            chunks = []
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                chunks.append(chunk)
            return b"".join(chunks)

        # (2b) serialized cross-scope isolation: A open/read/close, then B open/read/close.
        a_backing_cache = cache_path_for(cache_root, 1000, 100, BACKING_PATH)
        b_backing_cache = cache_path_for(cache_root, 2000, 200, BACKING_PATH)
        require(not os.path.exists(a_backing_cache),
                f"A backing cache unexpectedly exists before serialized isolation: "
                f"{a_backing_cache}")
        require(not os.path.exists(b_backing_cache),
                f"B backing cache unexpectedly exists before serialized isolation: "
                f"{b_backing_cache}")
        before = channel.counters()
        serial_a = read_explicit_as(1000, 100, backing_path, "S4 serialized A backing")
        require(serial_a == a_backing_expected,
                f"S4 serialized A backing bytes mismatch: len={len(serial_a)}")
        serial_b = read_explicit_as(2000, 200, backing_path, "S4 serialized B backing")
        require(serial_b == b_backing_expected,
                f"S4 serialized B backing bytes mismatch: len={len(serial_b)}")
        after = channel.counters()
        require(os.path.isfile(a_backing_cache)
                and read_bytes(a_backing_cache) == a_backing_expected,
                f"A backing cache {a_backing_cache} missing or wrong bytes")
        require(os.path.isfile(b_backing_cache)
                and read_bytes(b_backing_cache) == b_backing_expected,
                f"B backing cache {b_backing_cache} missing or wrong bytes")
        require(len({root_backing_expected, a_backing_expected, b_backing_expected,
                     d_expected, e_expected, f_expected}) == 6,
                "per-scope backing contents are not distinct")
        for key in ("fetches", "opensBacking", "kernelOpens", "kernelCloses", "releases"):
            delta = counter_delta(before, after, key)
            require(delta == 2,
                    f"S4 serialized isolation {key} delta {delta} != 2")
        for key in ("reuses", "fetchFailures", "readsBacking", "deniedOpens",
                    "registerFailures", "releaseFailures", "closeFailures",
                    "adapterRegisterFailures"):
            delta = counter_delta(before, after, key)
            require(delta == 0,
                    f"S4 serialized isolation {key} delta {delta} != 0")
        require(int(after["kernelCloses"]) == int(after["kernelOpens"]),
                f"S4 serialized isolation kernelCloses={after['kernelCloses']} != "
                f"kernelOpens={after['kernelOpens']}")
        require(int(after["activeEntries"]) == 0 and int(after["activeHandles"]) == 0,
                f"S4 serialized isolation active entries/handles nonzero: "
                f"{after['activeEntries']}/{after['activeHandles']}")
        print(
            f"ok {label}: s4-scope-isolation-serialized users=a,b path=backing.bin "
            f"a-cache=users/1000/100/backing.bin b-cache=users/2000/200/backing.bin "
            f"exact=1 distinct-content=1 cache-exact=1 fetches-delta=2 "
            f"opensBacking-delta=2 kernelOpens-delta=2 kernelCloses-delta=2 "
            f"releases-delta=2 reuses-delta=0 kernel-balanced=1 "
            f"activeEntries=0 activeHandles=0"
        )

        # (2c) same-scope overlapping opens reuse the backing id and succeed.
        before = channel.counters()
        with as_user(1000, 100, "S4 same-scope reuse holder"):
            fd_one = os.open(backing_path, os.O_RDONLY)
            try:
                fd_two = os.open(backing_path, os.O_RDONLY)
                try:
                    reuse_data_one = read_fd_from_start(fd_one)
                    reuse_data_two = read_fd_from_start(fd_two)
                    require(reuse_data_one == a_backing_expected
                            and reuse_data_two == a_backing_expected,
                            "S4 same-scope overlapping opens did not return exact A bytes")
                finally:
                    os.close(fd_two)
            finally:
                os.close(fd_one)
        after = channel.counters()
        same_reuse_expected = {
            "opensBacking": 2,
            "kernelOpens": 1,
            "kernelCloses": 1,
            "reuses": 1,
            "releases": 2,
            "cacheHits": 2,
        }
        for key, expected_delta in same_reuse_expected.items():
            delta = counter_delta(before, after, key)
            require(delta == expected_delta,
                    f"S4 same-scope reuse {key} delta {delta} != {expected_delta}")
        for key in ("fetches", "fetchFailures", "readsBacking", "deniedOpens",
                    "registerFailures", "releaseFailures", "closeFailures",
                    "adapterRegisterFailures"):
            delta = counter_delta(before, after, key)
            require(delta == 0,
                    f"S4 same-scope reuse {key} delta {delta} != 0")
        require(int(after["kernelCloses"]) == int(after["kernelOpens"]),
                f"S4 same-scope reuse kernelCloses={after['kernelCloses']} != "
                f"kernelOpens={after['kernelOpens']}")
        require(int(after["activeEntries"]) == 0 and int(after["activeHandles"]) == 0,
                f"S4 same-scope reuse active entries/handles nonzero: "
                f"{after['activeEntries']}/{after['activeHandles']}")
        print(
            f"ok {label}: s4-same-scope-reuse user=a uid=1000 gid=100 path=backing.bin "
            f"opens=2 bytes=262144 exact=2 opensBacking-delta=2 kernelOpens-delta=1 "
            f"kernelCloses-delta=1 reuses-delta=1 releases-delta=2 cacheHits-delta=2 "
            f"kernel-balanced=1 activeEntries=0 activeHandles=0 exact=1"
        )

        # (2d) deterministic held-handle kernel rule in both directions.
        def exercise_hold_direction(holder, challenger):
            holder_name, holder_uid, holder_gid, holder_expected = holder
            challenger_name, challenger_uid, challenger_gid, challenger_expected = challenger
            before = channel.counters()
            with as_user(holder_uid, holder_gid, f"S4 hold {holder_name}"):
                held_fd = os.open(backing_path, os.O_RDONLY)
                try:
                    with as_user(challenger_uid, challenger_gid,
                                 f"S4 challenger {challenger_name}"):
                        rejected_errno = None
                        try:
                            bad_fd = os.open(backing_path, os.O_RDONLY)
                        except OSError as exc:
                            rejected_errno = exc.errno
                        else:
                            os.close(bad_fd)
                            raise SuiteFailure(
                                f"S4 hold {holder_name}/{challenger_name}: "
                                "different-scope open succeeded while holder fd was open")
                    require(rejected_errno == errno.EIO,
                            f"S4 hold {holder_name}/{challenger_name}: expected EIO (5), "
                            f"observed errno={rejected_errno!r}")
                    held_data = read_fd_from_start(held_fd)
                    require(held_data == holder_expected,
                            f"S4 hold {holder_name}: held fd bytes mismatch: "
                            f"len={len(held_data)}")
                finally:
                    os.close(held_fd)
            retry_data = read_explicit_as(challenger_uid, challenger_gid, backing_path,
                                          f"S4 retry {challenger_name} after hold")
            require(retry_data == challenger_expected,
                    f"S4 retry {challenger_name} after hold bytes mismatch: "
                    f"len={len(retry_data)}")
            after = channel.counters()
            for key in ("opensBacking", "kernelOpens", "kernelCloses", "releases",
                        "cacheHits"):
                delta = counter_delta(before, after, key)
                require(delta == 3,
                        f"S4 hold {holder_name}/{challenger_name} {key} delta {delta} != 3")
            for key in ("fetches", "reuses", "fetchFailures", "deniedOpens",
                        "registerFailures", "releaseFailures", "closeFailures",
                        "adapterRegisterFailures"):
                delta = counter_delta(before, after, key)
                require(delta == 0,
                        f"S4 hold {holder_name}/{challenger_name} {key} delta {delta} != 0")
            require(counter_delta(before, after, "readsBacking") == 0,
                    f"S4 hold {holder_name}/{challenger_name} readsBacking delta != 0")
            require(int(after["kernelCloses"]) == int(after["kernelOpens"]),
                    f"S4 hold {holder_name}/{challenger_name} kernelCloses="
                    f"{after['kernelCloses']} != kernelOpens={after['kernelOpens']}")
            require(int(after["activeEntries"]) == 0 and int(after["activeHandles"]) == 0,
                    f"S4 hold {holder_name}/{challenger_name} active entries/handles nonzero: "
                    f"{after['activeEntries']}/{after['activeHandles']}")
            return before, after, rejected_errno

        hold_a_before, hold_a_after, reject_ab = exercise_hold_direction(
            ("a", 1000, 100, a_backing_expected),
            ("b", 2000, 200, b_backing_expected),
        )
        hold_b_before, hold_b_after, reject_ba = exercise_hold_direction(
            ("b", 2000, 200, b_backing_expected),
            ("a", 1000, 100, a_backing_expected),
        )
        hold_combined_before = hold_a_before
        hold_combined_after = hold_b_after
        hold_deltas = {
            key: counter_delta(hold_combined_before, hold_combined_after, key)
            for key in ("opensBacking", "kernelOpens", "kernelCloses", "releases",
                        "cacheHits", "reuses", "fetches", "fetchFailures",
                        "deniedOpens", "registerFailures", "releaseFailures",
                        "closeFailures", "readsBacking")
        }
        for key in ("opensBacking", "kernelOpens", "kernelCloses", "releases",
                    "cacheHits"):
            require(hold_deltas[key] == 6,
                    f"S4 hold combined {key} delta {hold_deltas[key]} != 6")
        for key in ("reuses", "fetches", "fetchFailures", "deniedOpens",
                    "registerFailures", "releaseFailures", "closeFailures",
                    "readsBacking"):
            require(hold_deltas[key] == 0,
                    f"S4 hold combined {key} delta {hold_deltas[key]} != 0")
        require(int(hold_combined_after["activeEntries"]) == 0
                and int(hold_combined_after["activeHandles"]) == 0,
                f"S4 hold combined active entries/handles nonzero: "
                f"{hold_combined_after['activeEntries']}/{hold_combined_after['activeHandles']}")
        require(int(hold_combined_after["kernelCloses"]) == int(hold_combined_after["kernelOpens"]),
                f"S4 hold combined kernelCloses={hold_combined_after['kernelCloses']} != "
                f"kernelOpens={hold_combined_after['kernelOpens']}")
        print(
            f"ok {label}: s4-kernel-different-backing-eio directions=2 errno=5 "
            f"a-holds-b=errno5 b-holds-a=errno5 held-fd-exact=2 retry-exact=2 "
            f"cross-scope-bytes=0 opensBacking-delta={hold_deltas['opensBacking']} "
            f"kernelOpens-delta={hold_deltas['kernelOpens']} "
            f"kernelCloses-delta={hold_deltas['kernelCloses']} "
            f"releases-delta={hold_deltas['releases']} "
            f"cacheHits-delta={hold_deltas['cacheHits']} "
            f"reuses-delta={hold_deltas['reuses']} fetches-delta={hold_deltas['fetches']} "
            f"deniedOpens-delta={hold_deltas['deniedOpens']} "
            f"registerFailures-delta={hold_deltas['registerFailures']} "
            f"releaseFailures-delta={hold_deltas['releaseFailures']} "
            f"fetchFailures-delta={hold_deltas['fetchFailures']} "
            f"kernel-balanced=1 activeEntries=0 activeHandles=0 exact=1"
        )

        # (2e) concurrent virtual and metadata opens across users succeed with exact bytes.
        virtual_path = os.path.join(mountpoint, "virtual.txt")
        before = channel.counters()
        virtual_specs = [
            ("a", 1000, 100, VIRTUAL_BYTES),
            ("b", 2000, 200, VIRTUAL_BYTES),
            ("c", 3001, 3001, VIRTUAL_BYTES),
        ]
        virtual_results = run_concurrent_reads("S4 concurrent virtual", virtual_specs,
                                               virtual_path)
        after = channel.counters()
        require(all(result == len(VIRTUAL_BYTES) for result in virtual_results),
                f"S4 concurrent virtual incomplete sizes: {virtual_results!r}")
        require(counter_delta(before, after, "opensVirtual") == 3,
                f"S4 concurrent virtual opensVirtual delta "
                f"{counter_delta(before, after, 'opensVirtual')} != 3")
        virtual_reads_delta = counter_delta(before, after, "readsVirtual")
        require(virtual_reads_delta >= 3,
                f"S4 concurrent virtual readsVirtual delta {virtual_reads_delta} < 3")
        for key in ("opensBacking", "fetches", "fetchFailures", "kernelOpens",
                    "metadataLoads", "metadataPersists", "deniedOpens", "readsBacking"):
            delta = counter_delta(before, after, key)
            require(delta == 0,
                    f"S4 concurrent virtual {key} delta {delta} != 0")
        require(int(after["kernelCloses"]) == int(after["kernelOpens"]),
                "S4 concurrent virtual kernel close/open mismatch")
        require(int(after["activeEntries"]) == 0 and int(after["activeHandles"]) == 0,
                "S4 concurrent virtual active entries/handles nonzero")
        print(
            f"ok {label}: s4-concurrency-virtual users=a,b,c path=virtual.txt threads=3 "
            f"exact=1 opensVirtual-delta=3 readsVirtual-delta={virtual_reads_delta} "
            f"opensBacking-delta=0 fetches-delta=0 fetchFailures-delta=0 "
            f"kernelOpens-delta=0 deniedOpens-delta=0 activeEntries=0 activeHandles=0 exact-bytes=3"
        )

        before = channel.counters()
        metadata_specs = [
            ("a", 1000, 100, expected_a_v10),
            ("b", 2000, 200, expected_b_v1),
        ]
        metadata_results = run_concurrent_reads("S4 concurrent metadata", metadata_specs,
                                                docs_meta_path)
        after = channel.counters()
        require(metadata_results == [len(expected_a_v10), len(expected_b_v1)],
                f"S4 concurrent metadata incomplete sizes: {metadata_results!r}")
        require(counter_delta(before, after, "opensVirtual") == 2,
                f"S4 concurrent metadata opensVirtual delta "
                f"{counter_delta(before, after, 'opensVirtual')} != 2")
        metadata_reads_delta = counter_delta(before, after, "readsVirtual")
        require(metadata_reads_delta >= 2,
                f"S4 concurrent metadata readsVirtual delta {metadata_reads_delta} < 2")
        require(counter_delta(before, after, "metadataLoads") >= 2,
                f"S4 concurrent metadata metadataLoads delta "
                f"{counter_delta(before, after, 'metadataLoads')} < 2")
        for key in ("opensBacking", "fetches", "fetchFailures", "kernelOpens",
                    "metadataPersists", "deniedOpens", "readsBacking"):
            delta = counter_delta(before, after, key)
            require(delta == 0,
                    f"S4 concurrent metadata {key} delta {delta} != 0")
        require(int(after["kernelCloses"]) == int(after["kernelOpens"]),
                "S4 concurrent metadata kernel close/open mismatch")
        require(int(after["activeEntries"]) == 0 and int(after["activeHandles"]) == 0,
                "S4 concurrent metadata active entries/handles nonzero")
        print(
            f"ok {label}: s4-concurrency-metadata users=a,b path=docs/.metadata.json "
            f"threads=2 exact=1 opensVirtual-delta=2 "
            f"readsVirtual-delta={metadata_reads_delta} opensBacking-delta=0 "
            f"fetches-delta=0 fetchFailures-delta=0 readsBacking-delta=0 "
            f"metadataPersists-delta=0 deniedOpens-delta=0 "
            f"activeEntries=0 activeHandles=0 exact-bytes=2"
        )

        # (3a) fail-fetch.bin for multiple users and a repeated attempt.
        fail_fetch_path = os.path.join(mountpoint, "fail-fetch.bin")
        ff_a = cache_path_for(cache_root, 1000, 100, ["fail-fetch.bin"])
        ff_b = cache_path_for(cache_root, 2000, 200, ["fail-fetch.bin"])
        require(not os.path.exists(ff_a) and not os.path.exists(ff_b),
                "fail-fetch cache file unexpectedly exists before attempts")
        before = channel.counters()
        fail_attempts = [("a", 1000, 100), ("b", 2000, 200), ("a", 1000, 100)]
        for name, user_uid, user_gid in fail_attempts:
            data, err = try_read_as(user_uid, user_gid, fail_fetch_path,
                                    f"fail-fetch {name}")
            require(data is None and err == errno.EIO,
                    f"fail-fetch.bin {name}: expected EIO (5), observed errno={err!r} "
                    f"bytes={data!r}")
        after = channel.counters()
        require(not os.path.exists(ff_a) and not os.path.exists(ff_b)
                and not any(os.path.basename(path) == "fail-fetch.bin"
                            for path in cache_files(cache_root)),
                "fail-fetch.bin created a cache file")
        require(counter_delta(before, after, "fetches") == 3,
                f"fail-fetch fetches delta {counter_delta(before, after, 'fetches')} != 3")
        require(counter_delta(before, after, "fetchFailures") == 3,
                f"fail-fetch fetchFailures delta "
                f"{counter_delta(before, after, 'fetchFailures')} != 3")
        require(counter_delta(before, after, "opensBacking") == 0,
                f"fail-fetch opensBacking delta != 0")
        require(counter_delta(before, after, "kernelOpens") == 0,
                f"fail-fetch kernelOpens delta != 0")
        require(counter_delta(before, after, "metadataLoads") == 0,
                f"fail-fetch metadataLoads delta != 0")
        require(counter_delta(before, after, "metadataPersists") == 0,
                f"fail-fetch metadataPersists delta != 0")
        require(counter_delta(before, after, "readsBacking") == 0,
                f"fail-fetch readsBacking delta != 0")
        require(counter_delta(before, after, "deniedOpens") == 3,
                f"fail-fetch deniedOpens delta "
                f"{counter_delta(before, after, 'deniedOpens')} != 3")
        require(int(after["activeEntries"]) == 0 and int(after["activeHandles"]) == 0,
                f"fail-fetch active entries/handles nonzero: "
                f"{after['activeEntries']}/{after['activeHandles']}")
        print(
            f"ok {label}: s4-fail-fetch users=a,b attempts=3 errno=5 fetches-delta=3 "
            f"fetchFailures-delta=3 opensBacking-delta=0 kernelOpens-delta=0 "
            f"metadata-load-delta=0 deniedOpens-delta=3 activeEntries=0 activeHandles=0 "
            f"cache-files=0 no-fallback-bytes=1 exact=1"
        )

        # (3b) broken-metadata/.metadata.json fails EIO without persisting data.
        broken_meta_path = os.path.join(mountpoint, "broken-metadata", ".metadata.json")
        before = channel.counters()
        for name, user_uid, user_gid in (USER_C, USER_B):
            data, err = try_read_as(user_uid, user_gid, broken_meta_path,
                                    f"broken-metadata {name}")
            require(data is None and err == errno.EIO,
                    f"broken-metadata {name}: expected EIO (5), observed errno={err!r} "
                    f"bytes={data!r}")
        after = channel.counters()
        bm_loads_delta = counter_delta(before, after, "metadataLoads")
        require(bm_loads_delta >= 2,
                f"broken-metadata metadataLoads delta {bm_loads_delta} < 2")
        require(counter_delta(before, after, "metadataPersists") == 0,
                f"broken-metadata metadataPersists delta != 0")
        require(counter_delta(before, after, "fetches") == 0,
                f"broken-metadata fetches delta != 0")
        require(counter_delta(before, after, "opensBacking") == 0,
                f"broken-metadata opensBacking delta != 0")
        require(counter_delta(before, after, "kernelOpens") == 0,
                f"broken-metadata kernelOpens delta != 0")
        require(counter_delta(before, after, "opensVirtual") == 0,
                f"broken-metadata opensVirtual delta != 0")
        require(counter_delta(before, after, "readsVirtual") == 0,
                f"broken-metadata readsVirtual delta != 0")
        require(counter_delta(before, after, "readsBacking") == 0,
                f"broken-metadata readsBacking delta != 0")
        require(counter_delta(before, after, "deniedOpens") == 0,
                f"broken-metadata deniedOpens delta != 0")
        require(not any("broken-metadata" in path for path in cache_files(cache_root))
                and not os.path.exists(os.path.join(cache_root, "users", "3001")),
                "broken-metadata created cache paths or user c scope")
        print(
            f"ok {label}: s4-broken-metadata users=c,b attempts=2 errno=5 "
            f"metadata-load-delta={bm_loads_delta} metadata-persist-delta=0 "
            f"fetches-delta=0 opensVirtual-delta=0 deniedOpens-delta=0 cache-files=0 "
            f"leak=0 exact=1"
        )

        # (3c) kernel read-only mount rejects write-intent opens with EROFS before FUSE.
        virtual_path = os.path.join(mountpoint, "virtual.txt")
        write_paths = [
            ("virtual.txt", virtual_path),
            ("shadowed.txt", shadow_path),
            ("backing.bin", backing_path),
        ]
        virtual_before = read_as_user(root_uid, root_gid, virtual_path,
                                      "S4 virtual before write attempts")
        require(virtual_before == VIRTUAL_BYTES,
                f"S4 virtual before write attempts bytes {virtual_before!r}")
        shadow_before = read_as_user(root_uid, root_gid, shadow_path,
                                     "S4 shadow before write attempts")
        require(shadow_before == SHADOW_BYTES,
                f"S4 shadow before write attempts bytes {shadow_before!r}")
        root_backing_cache = cache_path_for(cache_root, root_uid, root_gid, BACKING_PATH)
        backing_before = read_bytes(root_backing_cache)
        require(backing_before == root_backing_expected,
                "root backing cache bytes changed before write attempts")
        write_flags = [
            ("WRONLY", os.O_WRONLY),
            ("RDWR", os.O_RDWR),
            ("TRUNC", os.O_RDONLY | os.O_TRUNC),
            ("APPEND", os.O_RDONLY | os.O_APPEND),
            ("WRONLY_TRUNC", os.O_WRONLY | os.O_TRUNC),
            ("WRONLY_APPEND", os.O_WRONLY | os.O_APPEND),
        ]
        before = channel.counters()
        write_attempts = 0
        with as_user(root_uid, root_gid, "S4 write-intent attempts"):
            for path_name, path_value in write_paths:
                for flag_name, flags in write_flags:
                    write_attempts += 1
                    try:
                        fd = os.open(path_value, flags)
                    except OSError as exc:
                        require(exc.errno == errno.EROFS,
                                f"S4 write-intent {path_name} {flag_name}: expected EROFS (30), "
                                f"observed errno={exc.errno}")
                    else:
                        os.close(fd)
                        raise SuiteFailure(
                            f"S4 write-intent {path_name} {flag_name}: open unexpectedly succeeded")
        after = channel.counters()
        for key in ("opensVirtual", "opensBacking", "fetches", "kernelOpens",
                    "readsVirtual", "readsBacking", "metadataLoads", "metadataPersists"):
            require(counter_delta(before, after, key) == 0,
                    f"S4 write-intent attempts changed {key}: "
                    f"before={before[key]} after={after[key]}")
        write_denied_delta = counter_delta(before, after, "deniedOpens")
        write_readonly_delta = counter_delta(before, after, "readOnlyRefusals")
        require(int(after["activeEntries"]) == 0 and int(after["activeHandles"]) == 0,
                f"S4 write-intent active entries/handles nonzero: "
                f"{after['activeEntries']}/{after['activeHandles']}")
        virtual_after = read_as_user(root_uid, root_gid, virtual_path,
                                     "S4 virtual after write attempts")
        shadow_after = read_as_user(root_uid, root_gid, shadow_path,
                                    "S4 shadow after write attempts")
        backing_after = read_bytes(root_backing_cache)
        require(virtual_after == virtual_before == VIRTUAL_BYTES,
                "virtual.txt bytes changed after write-intent attempts")
        require(shadow_after == shadow_before == SHADOW_BYTES,
                "shadowed.txt bytes changed after write-intent attempts")
        require(backing_after == backing_before == root_backing_expected,
                "backing.bin cache bytes changed after write-intent attempts")
        print(
            f"ok {label}: s4-readonly attempts={write_attempts} errno=30 "
            f"paths=virtual.txt,shadowed.txt,backing.bin "
            f"flags=WRONLY,RDWR,TRUNC,APPEND,WRONLY_TRUNC,WRONLY_APPEND "
            f"unchanged=1 opensBacking-delta=0 fetches-delta=0 kernelOpens-delta=0 "
            f"readsBacking-delta=0 deniedOpens-delta={write_denied_delta} "
            f"daemon-write-intent-delta={write_readonly_delta} exact=1"
        )

        # (3d) missing path returns ENOENT, existing path remains readable.
        missing_path = os.path.join(mountpoint, "definitely-missing")
        before = channel.counters()
        missing_data, missing_err = try_read_as(root_uid, root_gid, missing_path,
                                               "S4 missing path")
        require(missing_data is None and missing_err == errno.ENOENT,
                f"S4 missing path: expected ENOENT (2), observed errno={missing_err!r} "
                f"bytes={missing_data!r}")
        after = channel.counters()
        require(counter_delta(before, after, "metadataLoads") == 0,
                f"S4 missing path metadataLoads delta != 0")
        require(counter_delta(before, after, "fetches") == 0,
                f"S4 missing path fetches delta != 0")
        require(counter_delta(before, after, "deniedOpens") == 0,
                f"S4 missing path deniedOpens delta != 0")
        require(counter_delta(before, after, "opensVirtual") == 0,
                f"S4 missing path opensVirtual delta != 0")
        require(counter_delta(before, after, "opensBacking") == 0,
                f"S4 missing path opensBacking delta != 0")
        require(counter_delta(before, after, "readsVirtual") == 0,
                f"S4 missing path readsVirtual delta != 0")
        require(counter_delta(before, after, "readsBacking") == 0,
                f"S4 missing path readsBacking delta != 0")
        require(counter_delta(before, after, "metadataPersists") == 0,
                f"S4 missing path metadataPersists delta != 0")
        existing_data = read_as_user(root_uid, root_gid, docs_readme_path,
                                     "S4 existing readme still readable")
        require(existing_data == DOCS_README_BYTES,
                f"S4 existing docs/readme.txt after missing path bytes {existing_data!r}")
        print(
            f"ok {label}: s4-missing path=/definitely-missing errno=2 "
            f"metadata-load-delta=0 fetch-delta=0 deniedOpens-delta=0 "
            f"existing=docs/readme.txt existing-exact=1 exact=1"
        )

        # (4) final per-user cache tree isolation and content binding.
        expected_final_cache_files = [
            "users/0/0/backing.bin",
            "users/0/0/docs/.metadata.json",
            "users/1000/100/backing.bin",
            "users/1000/100/docs/.metadata.json",
            "users/1000/100/small.bin",
            "users/2000/200/backing.bin",
            "users/2000/200/docs/.metadata.json",
            "users/4001/4001/backing.bin",
            "users/5001/5001/backing.bin",
            "users/6001/6001/backing.bin",
        ]
        final_cache_files = cache_files(cache_root)
        require(final_cache_files == expected_final_cache_files,
                f"S4 final cache file set {final_cache_files!r} != "
                f"{expected_final_cache_files!r}")
        require(not any("shadowed.txt" in path or "alias" in path
                        or "fail-fetch.bin" in path or "broken-metadata" in path
                        for path in final_cache_files),
                f"S4 final cache contains disallowed userspace/failure path: "
                f"{final_cache_files!r}")
        require(not os.path.exists(os.path.join(cache_root, "users", "3001")),
                "S4 final cache contains user c scope")
        backing_cache_expectations = {
            "users/0/0/backing.bin": root_backing_expected,
            "users/1000/100/backing.bin": a_backing_expected,
            "users/2000/200/backing.bin": b_backing_expected,
            "users/4001/4001/backing.bin": d_expected,
            "users/5001/5001/backing.bin": e_expected,
            "users/6001/6001/backing.bin": f_expected,
        }
        seen_backing = set()
        for relative_path, expected_bytes in backing_cache_expectations.items():
            content = read_bytes(os.path.join(cache_root, relative_path))
            require(content == expected_bytes,
                    f"S4 cache {relative_path} content mismatch")
            require(content not in seen_backing,
                    f"S4 cache {relative_path} duplicates another scope's bytes")
            seen_backing.add(content)
        require(read_bytes(cache_a_meta) == expected_a_v10,
                "S4 A docs metadata cache changed")
        require(read_bytes(cache_b_meta) == expected_b_v1,
                "S4 B docs metadata cache changed")
        require(read_bytes(small_cache_path) == small_expected,
                "S4 A small.bin cache changed")
        require(read_bytes(os.path.join(cache_root, "users", "0", "0", "docs",
                                        ".metadata.json")) == root_meta_expected,
                "S4 root docs metadata cache changed")
        print(
            f"ok {label}: s4-cache-tree files={len(final_cache_files)} scopes=6 "
            f"shadow-files=0 alias-files=0 fail-fetch-files=0 broken-metadata-files=0 "
            f"c-scope-absent=1 distinct-scope-content=1 exact=1"
        )

        # --- S4 checkpoint before measurement ---
        s4_snapshot = channel.counters()
        require(int(s4_snapshot["fetches"]) == 10,
                f"S4 checkpoint fetches={s4_snapshot['fetches']} (expected 10)")
        require(int(s4_snapshot["fetchFailures"]) == 3,
                f"S4 checkpoint fetchFailures={s4_snapshot['fetchFailures']} (expected 3)")
        require(int(s4_snapshot["opensBacking"]) == 23,
                f"S4 checkpoint opensBacking={s4_snapshot['opensBacking']} (expected 23)")
        require(int(s4_snapshot["releases"]) ==
                int(s4_snapshot["opensBacking"]) + int(s4_snapshot["opensVirtual"]),
                f"S4 checkpoint releases={s4_snapshot['releases']} != "
                f"opensBacking+opensVirtual="
                f"{int(s4_snapshot['opensBacking']) + int(s4_snapshot['opensVirtual'])}")
        require(int(s4_snapshot["kernelOpens"]) >= 7,
                f"S4 checkpoint kernelOpens={s4_snapshot['kernelOpens']} (expected >= 7)")
        require(int(s4_snapshot["kernelCloses"]) == int(s4_snapshot["kernelOpens"]),
                f"S4 checkpoint kernelCloses={s4_snapshot['kernelCloses']} != "
                f"kernelOpens={s4_snapshot['kernelOpens']}")
        require(int(s4_snapshot["readsBacking"]) == 0,
                f"S4 checkpoint readsBacking={s4_snapshot['readsBacking']} (expected 0)")
        require(int(s4_snapshot["scopes"]) == 6,
                f"S4 checkpoint scopes={s4_snapshot['scopes']} (expected 6)")
        require(int(s4_snapshot["scopesNegotiated"]) == 6,
                f"S4 checkpoint scopesNegotiated={s4_snapshot['scopesNegotiated']} (expected 6)")
        require(int(s4_snapshot["metadataPersists"]) == 4,
                f"S4 checkpoint metadataPersists={s4_snapshot['metadataPersists']} (expected 4)")
        require(int(s4_snapshot["deniedOpens"]) >= 12,
                f"S4 checkpoint deniedOpens={s4_snapshot['deniedOpens']} (expected >= 12)")
        require(int(s4_snapshot["cacheHits"]) >= 16,
                f"S4 checkpoint cacheHits={s4_snapshot['cacheHits']} (expected >= 16)")
        require(int(s4_snapshot["registerFailures"]) == 0
                and int(s4_snapshot["releaseFailures"]) == 0
                and int(s4_snapshot["closeFailures"]) == 0,
                f"S4 checkpoint failure counters nonzero: "
                f"register={s4_snapshot['registerFailures']} "
                f"release={s4_snapshot['releaseFailures']} "
                f"close={s4_snapshot['closeFailures']}")
        require(int(s4_snapshot["activeEntries"]) == 0
                and int(s4_snapshot["activeHandles"]) == 0,
                f"S4 checkpoint active entries/handles nonzero: "
                f"{s4_snapshot['activeEntries']}/{s4_snapshot['activeHandles']}")
        print(
            f"ok {label}: s4-final-relations fetches={s4_snapshot['fetches']} "
            f"fetchFailures={s4_snapshot['fetchFailures']} "
            f"opensBacking={s4_snapshot['opensBacking']} "
            f"releases={s4_snapshot['releases']} "
            f"kernelOpens={s4_snapshot['kernelOpens']} "
            f"kernelCloses={s4_snapshot['kernelCloses']} "
            f"reuses={s4_snapshot['reuses']} "
            f"readsBacking={s4_snapshot['readsBacking']} "
            f"scopes={s4_snapshot['scopes']} "
            f"scopesNegotiated={s4_snapshot['scopesNegotiated']} "
            f"opensVirtual={s4_snapshot['opensVirtual']} "
            f"readsVirtual={s4_snapshot['readsVirtual']} "
            f"metadataLoads={s4_snapshot['metadataLoads']} "
            f"metadataPersists={s4_snapshot['metadataPersists']} "
            f"deniedOpens={s4_snapshot['deniedOpens']} "
            f"cacheHits={s4_snapshot['cacheHits']} "
            f"registerFailures={s4_snapshot['registerFailures']} "
            f"releaseFailures={s4_snapshot['releaseFailures']} "
            f"closeFailures={s4_snapshot['closeFailures']} "
            f"activeEntries={s4_snapshot['activeEntries']} "
            f"activeHandles={s4_snapshot['activeHandles']}"
        )

        # --- S5 dedicated measurement phase: no control lookups during measurement ---
        STAT_LATENCY_SAMPLES = 100
        VIRTUAL_OPEN_LATENCY_SAMPLES = 100
        METADATA_LATENCY_SAMPLES = 100
        BACKING_OPEN_LATENCY_SAMPLES = 100
        BACKING_READ_ITERATIONS = 64
        VIRTUAL_READ_ITERATIONS = 2000
        CONTROL_THROUGHPUT_OPS = 200

        def latency_stats(samples_ns):
            require(len(samples_ns) > 0, "S5 latency samples empty")
            ordered = sorted(samples_ns)

            def percentile_ns(percent):
                index = ((percent * len(ordered) + 99) // 100) - 1
                if index < 0:
                    index = 0
                if index >= len(ordered):
                    index = len(ordered) - 1
                return ordered[index]

            p50 = percentile_ns(50)
            p95 = percentile_ns(95)
            require(p95 >= p50 >= 0,
                    f"S5 latency quantiles invalid: p50={p50} p95={p95}")
            mean = sum(samples_ns) / len(samples_ns)
            max_ns = max(samples_ns)
            require(mean >= 0 and max_ns >= 0,
                    f"S5 latency summary invalid: mean={mean} max={max_ns}")
            return p50, p95, mean, max_ns

        def us_text(ns):
            return f"{ns / 1000.0:.3f}"

        def rate_text(value):
            text = f"{value:.3f}"
            require(abs(float(text) - value) <= 0.0005 + 1e-9,
                    f"S5 rate formatting mismatch: {value!r} -> {text!r}")
            return text

        def read_exact_fd(fd, expected, description):
            os.lseek(fd, 0, os.SEEK_SET)
            chunks = []
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                chunks.append(chunk)
            data = b"".join(chunks)
            require(data == expected,
                    f"S5 {description}: expected {len(expected)} bytes, "
                    f"observed {len(data)} bytes")
            return data

        def emit_latency(target, method, path, samples, extra_fields=""):
            p50, p95, mean, max_ns = latency_stats(samples)
            extra = f"{extra_fields} " if extra_fields else ""
            print(
                f"ok {label}: METRIC kind=latency phase=measurement target={target} "
                f"method={method} path={path} samples={len(samples)} "
                f"p50_us={us_text(p50)} p95_us={us_text(p95)} "
                f"mean_us={us_text(mean)} max_us={us_text(max_ns)} "
                f"{extra}control-delta=0"
            )

        require(current_fsids() == (root_uid, root_gid),
                f"S5 measurement must start as root, observed {current_fsids()}")
        measurement_control_start = channel.seq
        fd_count_before = len(os.listdir("/proc/self/fd"))
        print(
            f"ok {label}: measurement phase=started "
            f"control-seq={measurement_control_start} method=perf_counter_ns"
        )

        # (1) virtual getattr/lookup latency via stat.
        stat_samples = []
        for _ in range(STAT_LATENCY_SAMPLES):
            t0 = time.perf_counter_ns()
            stat_result = os.stat(virtual_path)
            t1 = time.perf_counter_ns()
            require(stat_result.st_size == len(VIRTUAL_BYTES),
                    f"S5 virtual stat size {stat_result.st_size} != {len(VIRTUAL_BYTES)}")
            stat_samples.append(t1 - t0)

        # (2) virtual open+read+close latency with exact bytes.
        virtual_open_samples = []
        for _ in range(VIRTUAL_OPEN_LATENCY_SAMPLES):
            t0 = time.perf_counter_ns()
            fd = os.open(virtual_path, os.O_RDONLY)
            try:
                data = os.read(fd, len(VIRTUAL_BYTES))
            finally:
                os.close(fd)
            t1 = time.perf_counter_ns()
            require(data == VIRTUAL_BYTES,
                    f"S5 virtual open-read-close bytes mismatch: {data!r}")
            virtual_open_samples.append(t1 - t0)

        # (3) metadata open+read+close latency for user A scope, current version 10.
        metadata_samples = []
        with as_user(1000, 100, "S5 metadata latency"):
            for _ in range(METADATA_LATENCY_SAMPLES):
                t0 = time.perf_counter_ns()
                fd = os.open(docs_meta_path, os.O_RDONLY)
                try:
                    data = os.read(fd, len(expected_a_v10))
                finally:
                    os.close(fd)
                t1 = time.perf_counter_ns()
                require(data == expected_a_v10,
                        f"S5 metadata open-read-close bytes mismatch: len={len(data)}")
                metadata_samples.append(t1 - t0)

        # (4) backing passthrough open+close latency (sequential handle lifecycle).
        backing_open_samples = []
        for _ in range(BACKING_OPEN_LATENCY_SAMPLES):
            t0 = time.perf_counter_ns()
            fd = os.open(backing_path, os.O_RDONLY)
            try:
                pass
            finally:
                os.close(fd)
            t1 = time.perf_counter_ns()
            backing_open_samples.append(t1 - t0)

        # (5) backing passthrough read throughput: one cached open, R full reads.
        backing_bytes_expected = BACKING_SIZE * BACKING_READ_ITERATIONS
        backing_read_bytes = 0
        backing_t0 = time.perf_counter_ns()
        fd = os.open(backing_path, os.O_RDONLY)
        try:
            for _ in range(BACKING_READ_ITERATIONS):
                data = read_exact_fd(fd, root_backing_expected, "backing throughput")
                backing_read_bytes += len(data)
        finally:
            os.close(fd)
        backing_elapsed_ns = time.perf_counter_ns() - backing_t0
        require(backing_read_bytes == backing_bytes_expected,
                f"S5 backing throughput bytes {backing_read_bytes} != {backing_bytes_expected}")
        require(backing_elapsed_ns > 0,
                f"S5 backing throughput elapsed_ns={backing_elapsed_ns} not positive")
        backing_mib_per_sec = (
            (backing_bytes_expected / (1024.0 * 1024.0))
            / (backing_elapsed_ns / 1_000_000_000.0)
        )

        # (6) virtual direct_io read throughput: one open, I exact 32-byte reads.
        virtual_bytes_expected = len(VIRTUAL_BYTES) * VIRTUAL_READ_ITERATIONS
        virtual_read_bytes = 0
        virtual_t0 = time.perf_counter_ns()
        fd = os.open(virtual_path, os.O_RDONLY)
        try:
            for _ in range(VIRTUAL_READ_ITERATIONS):
                os.lseek(fd, 0, os.SEEK_SET)
                chunk = os.read(fd, len(VIRTUAL_BYTES))
                require(chunk == VIRTUAL_BYTES,
                        f"S5 virtual throughput read mismatch: {chunk!r}")
                virtual_read_bytes += len(chunk)
        finally:
            os.close(fd)
        virtual_elapsed_ns = time.perf_counter_ns() - virtual_t0
        require(virtual_read_bytes == virtual_bytes_expected,
                f"S5 virtual throughput bytes {virtual_read_bytes} != {virtual_bytes_expected}")
        require(virtual_elapsed_ns > 0,
                f"S5 virtual throughput elapsed_ns={virtual_elapsed_ns} not positive")
        virtual_mib_per_sec = (
            (virtual_bytes_expected / (1024.0 * 1024.0))
            / (virtual_elapsed_ns / 1_000_000_000.0)
        )

        # (7) control-plane open+close throughput (virtual and backing).
        virtual_ops_t0 = time.perf_counter_ns()
        for _ in range(CONTROL_THROUGHPUT_OPS):
            fd = os.open(virtual_path, os.O_RDONLY)
            try:
                pass
            finally:
                os.close(fd)
        virtual_ops_elapsed_ns = time.perf_counter_ns() - virtual_ops_t0
        require(virtual_ops_elapsed_ns > 0,
                f"S5 virtual control-throughput elapsed_ns={virtual_ops_elapsed_ns} not positive")
        virtual_ops_per_sec = (
            CONTROL_THROUGHPUT_OPS / (virtual_ops_elapsed_ns / 1_000_000_000.0)
        )

        backing_ops_t0 = time.perf_counter_ns()
        for _ in range(CONTROL_THROUGHPUT_OPS):
            fd = os.open(backing_path, os.O_RDONLY)
            try:
                pass
            finally:
                os.close(fd)
        backing_ops_elapsed_ns = time.perf_counter_ns() - backing_ops_t0
        require(backing_ops_elapsed_ns > 0,
                f"S5 backing control-throughput elapsed_ns={backing_ops_elapsed_ns} not positive")
        backing_ops_per_sec = (
            CONTROL_THROUGHPUT_OPS / (backing_ops_elapsed_ns / 1_000_000_000.0)
        )

        fd_count_after = len(os.listdir("/proc/self/fd"))
        require(fd_count_after == fd_count_before,
                f"S5 measurement leaked file descriptors: "
                f"before={fd_count_before} after={fd_count_after}")
        measurement_control_end = channel.seq
        require(measurement_control_end == measurement_control_start,
                f"S5 measurement phase changed control seq: "
                f"{measurement_control_start} -> {measurement_control_end}")

        emit_latency("virtual-operation", "stat", "virtual.txt", stat_samples)
        emit_latency("virtual-userspace", "open-read-close", "virtual.txt",
                     virtual_open_samples,
                     f"bytes={len(VIRTUAL_BYTES)} exact=1")
        emit_latency("metadata", "open-read-close", "docs/.metadata.json",
                     metadata_samples,
                     f"bytes={len(expected_a_v10)} exact=1")
        emit_latency("backing-passthrough", "open-close", "backing.bin",
                     backing_open_samples)
        print(
            f"ok {label}: METRIC kind=throughput phase=measurement "
            f"target=backing-passthrough path=backing.bin "
            f"bytes={backing_read_bytes} iterations={BACKING_READ_ITERATIONS} "
            f"elapsed_ns={backing_elapsed_ns} "
            f"mib_per_sec={rate_text(backing_mib_per_sec)} method=os.read "
            f"control-delta=0 exact=1"
        )
        print(
            f"ok {label}: METRIC kind=throughput phase=measurement "
            f"target=virtual-userspace path=virtual.txt "
            f"bytes={virtual_read_bytes} iterations={VIRTUAL_READ_ITERATIONS} "
            f"elapsed_ns={virtual_elapsed_ns} "
            f"mib_per_sec={rate_text(virtual_mib_per_sec)} method=os.read "
            f"control-delta=0 exact=1"
        )
        print(
            f"ok {label}: METRIC kind=control-throughput phase=measurement "
            f"target=virtual path=virtual.txt ops={CONTROL_THROUGHPUT_OPS} "
            f"elapsed_ns={virtual_ops_elapsed_ns} "
            f"ops_per_sec={rate_text(virtual_ops_per_sec)} method=open-close "
            f"control-delta=0"
        )
        print(
            f"ok {label}: METRIC kind=control-throughput phase=measurement "
            f"target=backing path=backing.bin ops={CONTROL_THROUGHPUT_OPS} "
            f"elapsed_ns={backing_ops_elapsed_ns} "
            f"ops_per_sec={rate_text(backing_ops_per_sec)} method=open-close "
            f"control-delta=0"
        )
        print(
            f"ok {label}: measurement phase=finished "
            f"control-seq={measurement_control_end}"
        )

        measurement_after = channel.counters()
        measurement_deltas = {
            key: counter_delta(s4_snapshot, measurement_after, key)
            for key in (
                "fetches", "fetchFailures", "opensBacking", "opensVirtual",
                "releases", "readsBacking", "readsVirtual", "cacheHits",
                "metadataPersists", "registerFailures", "releaseFailures",
                "closeFailures", "deniedOpens", "kernelOpens", "kernelCloses",
            )
        }
        for key in ("fetches", "fetchFailures", "registerFailures", "releaseFailures",
                    "closeFailures", "deniedOpens", "readsBacking", "metadataPersists"):
            require(measurement_deltas[key] == 0,
                    f"S5 measurement introduced {key} delta {measurement_deltas[key]} != 0")
        expected_backing_opens = (
            BACKING_OPEN_LATENCY_SAMPLES + 1 + CONTROL_THROUGHPUT_OPS
        )
        expected_virtual_opens = (
            VIRTUAL_OPEN_LATENCY_SAMPLES + METADATA_LATENCY_SAMPLES
            + 1 + CONTROL_THROUGHPUT_OPS
        )
        require(measurement_deltas["opensBacking"] == expected_backing_opens,
                f"S5 measurement opensBacking delta {measurement_deltas['opensBacking']} "
                f"!= {expected_backing_opens}")
        require(measurement_deltas["opensVirtual"] == expected_virtual_opens,
                f"S5 measurement opensVirtual delta {measurement_deltas['opensVirtual']} "
                f"!= {expected_virtual_opens}")
        require(measurement_deltas["releases"] ==
                measurement_deltas["opensBacking"] + measurement_deltas["opensVirtual"],
                f"S5 measurement releases delta {measurement_deltas['releases']} != "
                f"opensBacking+opensVirtual="
                f"{measurement_deltas['opensBacking'] + measurement_deltas['opensVirtual']}")
        require(measurement_deltas["readsVirtual"] >= VIRTUAL_READ_ITERATIONS,
                f"S5 measurement readsVirtual delta {measurement_deltas['readsVirtual']} "
                f"< {VIRTUAL_READ_ITERATIONS}")
        require(measurement_deltas["cacheHits"] == measurement_deltas["opensBacking"],
                f"S5 measurement cacheHits delta {measurement_deltas['cacheHits']} != "
                f"opensBacking delta {measurement_deltas['opensBacking']}")
        require(int(measurement_after["kernelCloses"]) ==
                int(measurement_after["kernelOpens"]),
                f"S5 measurement kernelCloses={measurement_after['kernelCloses']} != "
                f"kernelOpens={measurement_after['kernelOpens']}")
        require(int(measurement_after["activeEntries"]) == 0
                and int(measurement_after["activeHandles"]) == 0,
                f"S5 measurement active entries/handles nonzero: "
                f"{measurement_after['activeEntries']}/{measurement_after['activeHandles']}")
        require(measurement_deltas["opensBacking"] + measurement_deltas["opensVirtual"] > 0,
                "S5 measurement performed no opens")
        require(backing_bytes_expected > 0 and virtual_bytes_expected > 0,
                "S5 measurement throughput bytes must be positive")
        print(
            f"ok {label}: measurement-summary phase=measurement "
            f"control-seq-start={measurement_control_start} "
            f"control-seq-end={measurement_control_end} control-delta=0 "
            f"fetches-delta={measurement_deltas['fetches']} "
            f"fetchFailures-delta={measurement_deltas['fetchFailures']} "
            f"opensBacking-delta={measurement_deltas['opensBacking']} "
            f"opensVirtual-delta={measurement_deltas['opensVirtual']} "
            f"releases-delta={measurement_deltas['releases']} "
            f"readsBacking-delta={measurement_deltas['readsBacking']} "
            f"readsVirtual-delta={measurement_deltas['readsVirtual']} "
            f"cacheHits-delta={measurement_deltas['cacheHits']} "
            f"metadataPersists-delta={measurement_deltas['metadataPersists']} "
            f"registerFailures-delta={measurement_deltas['registerFailures']} "
            f"releaseFailures-delta={measurement_deltas['releaseFailures']} "
            f"closeFailures-delta={measurement_deltas['closeFailures']} "
            f"deniedOpens-delta={measurement_deltas['deniedOpens']} "
            f"kernelOpens-delta={measurement_deltas['kernelOpens']} "
            f"kernelCloses-delta={measurement_deltas['kernelCloses']} "
            f"kernel-balanced=1 activeEntries={measurement_after['activeEntries']} "
            f"activeHandles={measurement_after['activeHandles']} fd-leak=0 "
            f"mountTool={ready_fields['mountTool']} "
            f"mountToolVersion={ready_fields['mountToolVersion']} "
            f"protocol={ready_fields['protocol']} flags={ready_fields['flags']} "
            f"flags2={ready_fields['flags2']} "
            f"maxStackDepth={ready_fields['maxStackDepth']} "
            f"passthrough={ready_fields['passthrough']} "
            f"pump={ready_fields['pump']} readsBacking=0 "
            f"backing-bytes={BACKING_SIZE} virtual-bytes={len(VIRTUAL_BYTES)} exact=1"
        )

        proc.send_signal(signal.SIGTERM)
        deadline = time.monotonic() + STOP_TIMEOUT
        while proc.poll() is None and time.monotonic() < deadline:
            time.sleep(0.05)
        if proc.poll() is None:
            raise SuiteFailure(f"server did not exit after SIGTERM within {STOP_TIMEOUT:.0f}s")
        rc = proc.returncode
        require(rc == 0, f"server exited with {rc} after SIGTERM (expected 0)")

        report_lines = read_lines(report_path)
        stats_line = find_line(report_lines, "STATS ")
        require(stats_line is not None, "server did not report a STATS line")
        stats_fields = validate_stats(stats_line)
        print(
            f"ok {label}: STATS readsBacking={stats_fields['readsBacking']} "
            f"opensBacking={stats_fields['opensBacking']} "
            f"opensVirtual={stats_fields['opensVirtual']} "
            f"readsVirtual={stats_fields['readsVirtual']} "
            f"kernelOpens={stats_fields['kernelOpens']} "
            f"kernelCloses={stats_fields['kernelCloses']} "
            f"activeEntries={stats_fields['activeEntries']} "
            f"activeHandles={stats_fields['activeHandles']} "
            f"scopes={stats_fields['scopes']} "
            f"scopesNegotiated={stats_fields['scopesNegotiated']} "
            f"fetches={stats_fields['fetches']} "
            f"metadataLoads={stats_fields['metadataLoads']} "
            f"metadataPersists={stats_fields['metadataPersists']}"
        )
        for key in (
            "fetches", "fetchFailures", "opensBacking", "opensVirtual", "releases",
            "readsBacking", "readsVirtual", "cacheHits", "metadataPersists",
            "deniedOpens", "kernelOpens", "kernelCloses", "reuses",
            "registerFailures", "releaseFailures", "closeFailures",
            "activeEntries", "activeHandles",
        ):
            require(int(stats_fields[key]) == int(measurement_after[key]),
                    f"final STATS {key}={stats_fields[key]} != measurement snapshot "
                    f"{measurement_after[key]}")
        require(int(stats_fields["fetches"]) == 10,
                f"final STATS fetches={stats_fields['fetches']} (expected 10)")
        require(int(stats_fields["fetchFailures"]) == 3,
                f"final STATS fetchFailures={stats_fields['fetchFailures']} (expected 3)")
        require(int(stats_fields["opensBacking"]) ==
                int(s4_snapshot["opensBacking"]) + measurement_deltas["opensBacking"],
                f"final STATS opensBacking={stats_fields['opensBacking']} != "
                f"S4+measurement={int(s4_snapshot['opensBacking']) + measurement_deltas['opensBacking']}")
        require(int(stats_fields["opensVirtual"]) ==
                int(s4_snapshot["opensVirtual"]) + measurement_deltas["opensVirtual"],
                f"final STATS opensVirtual={stats_fields['opensVirtual']} != "
                f"S4+measurement="
                f"{int(s4_snapshot['opensVirtual']) + measurement_deltas['opensVirtual']}")
        require(int(stats_fields["releases"]) ==
                int(stats_fields["opensBacking"]) + int(stats_fields["opensVirtual"]),
                f"final STATS releases={stats_fields['releases']} != "
                f"opensBacking+opensVirtual="
                f"{int(stats_fields['opensBacking']) + int(stats_fields['opensVirtual'])}")
        require(int(stats_fields["kernelCloses"]) == int(stats_fields["kernelOpens"]),
                f"final STATS kernelCloses={stats_fields['kernelCloses']} != "
                f"kernelOpens={stats_fields['kernelOpens']}")
        require(int(stats_fields["readsBacking"]) == 0,
                f"final STATS readsBacking={stats_fields['readsBacking']} (expected 0)")
        require(int(stats_fields["scopes"]) == 6,
                f"final STATS scopes={stats_fields['scopes']} (expected 6)")
        require(int(stats_fields["scopesNegotiated"]) == 6,
                f"final STATS scopesNegotiated={stats_fields['scopesNegotiated']} (expected 6)")
        require(int(stats_fields["metadataPersists"]) == 4,
                f"final STATS metadataPersists={stats_fields['metadataPersists']} (expected 4)")
        require(int(stats_fields["deniedOpens"]) >= 12,
                f"final STATS deniedOpens={stats_fields['deniedOpens']} (expected >= 12)")
        require(int(stats_fields["cacheHits"]) >= 16,
                f"final STATS cacheHits={stats_fields['cacheHits']} (expected >= 16)")
        require(int(stats_fields["registerFailures"]) == 0
                and int(stats_fields["releaseFailures"]) == 0
                and int(stats_fields["closeFailures"]) == 0,
                f"final STATS failure counters nonzero: "
                f"register={stats_fields['registerFailures']} "
                f"release={stats_fields['releaseFailures']} "
                f"close={stats_fields['closeFailures']}")
        require(int(stats_fields["activeEntries"]) == 0
                and int(stats_fields["activeHandles"]) == 0,
                f"final STATS active entries/handles nonzero: "
                f"{stats_fields['activeEntries']}/{stats_fields['activeHandles']}")

        done_line = find_line(report_lines, "DONE ")
        require(done_line is not None, "server did not report a DONE line")
        done_fields = validate_done(done_line, ready_fields, mountpoint)
        print(
            f"ok {label}: DONE status={done_fields['status']} "
            f"cleanUnmount={done_fields['cleanUnmount']} mountTool={done_fields['mountTool']} "
            f"mountToolVersion={done_fields['mountToolVersion']} "
            f"protocol={done_fields['protocol']} mountpoint={mountpoint}"
        )

        require(not mountpoint_listed(mountpoint),
                f"mountpoint {mountpoint} is still listed in /proc/self/mountinfo")
        print(f"ok {label}: clean-unmount mountpoint={mountpoint} gone=1")
        print(f"ok {label}: suite complete")
        return 0
    finally:
        if proc is not None and proc.poll() is None:
            proc.send_signal(signal.SIGTERM)
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        log_handle.close()
        if os.path.isdir(mountpoint) and mountpoint_listed(mountpoint):
            fusermount = shutil.which("fusermount3")
            if fusermount:
                subprocess.run([fusermount, "-u", "-z", "--", mountpoint],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        copy_report(report_path, args.report_out)


def main():
    parser = argparse.ArgumentParser(
        description="Mounted cached-projection client verification suite")
    parser.add_argument("--server", required=True, help="built mounted projection server")
    parser.add_argument("--lib-dir", default="", help="directory holding server shared libraries")
    parser.add_argument("--loader", default="", help="dynamic loader used to launch the server")
    parser.add_argument("--workdir", required=True, help="temporary local directory for the run")
    parser.add_argument("--report-out", default="", help="path to copy the server report to")
    parser.add_argument("--label", default="mounted-vm", help="ok-line evidence label")
    args = parser.parse_args()

    try:
        return run_suite(args)
    except SuiteFailure as failure:
        print(f"FAIL {args.label}: {failure}", file=sys.stderr)
        workdir = os.path.abspath(args.workdir)
        show_diagnostics(os.path.join(workdir, "report"),
                         os.path.join(workdir, "server.log"))
        return 1
    except Exception as failure:  # unexpected harness failure is loud, not skipped
        print(f"FAIL {args.label}: unexpected error: {failure}", file=sys.stderr)
        workdir = os.path.abspath(args.workdir)
        show_diagnostics(os.path.join(workdir, "report"),
                         os.path.join(workdir, "server.log"))
        return 1


if __name__ == "__main__":
    sys.exit(main())
