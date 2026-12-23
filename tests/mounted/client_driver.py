#!/usr/bin/env python3
"""Client-side mounted verification suite for the cached-projection server.

The driver starts the mounted server over a temporary work directory, waits for the
machine-readable READY report, checks the basic mounted fixture (listing, exact virtual/shadow/
remap bytes, deterministic backing bytes, per-scope metadata JSON), verifies the STATS evidence
including kernel passthrough (readsBacking=0), stops the server with SIGTERM, verifies the DONE
clean-unmount report and mountpoint absence from /proc/self/mountinfo, and copies the server
report to --report-out. Every failure prints a loud FAIL line and exits nonzero; a bounded wait
that expires is a failure, never a skip.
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
    fsuid = None
    fsgid = None
    with open("/proc/self/status", "r", encoding="utf-8") as handle:
        for line in handle:
            parts = line.split()
            if len(parts) < 5:
                continue
            if parts[0] == "Uid:":
                fsuid = int(parts[4])
            elif parts[0] == "Gid:":
                fsgid = int(parts[4])
    require(fsuid is not None and fsgid is not None,
            "could not read fsuid/fsgid from /proc/self/status")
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
        "metadataLoads", "metadataPersists", "activeEntries", "activeHandles",
        "registerFailures", "releaseFailures", "closeFailures",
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
        require(int(stats_fields["fetches"]) == 2,
                f"final STATS fetches={stats_fields['fetches']} (expected 2: root backing.bin "
                f"plus user a small.bin; denied opens must not fetch)")
        require(int(stats_fields["fetchFailures"]) == 0,
                f"final STATS fetchFailures={stats_fields['fetchFailures']} (expected 0)")
        require(int(stats_fields["opensBacking"]) == 2,
                f"final STATS opensBacking={stats_fields['opensBacking']} (expected 2)")
        require(int(stats_fields["kernelOpens"]) == 2,
                f"final STATS kernelOpens={stats_fields['kernelOpens']} (expected 2)")
        require(int(stats_fields["kernelCloses"]) == 2,
                f"final STATS kernelCloses={stats_fields['kernelCloses']} (expected 2)")
        require(int(stats_fields["scopes"]) == 2,
                f"final STATS scopes={stats_fields['scopes']} (expected 2)")
        require(int(stats_fields["scopesNegotiated"]) == 2,
                f"final STATS scopesNegotiated={stats_fields['scopesNegotiated']} (expected 2)")
        require(int(stats_fields["readsBacking"]) == 0,
                f"final STATS readsBacking={stats_fields['readsBacking']} (expected 0)")
        require(int(stats_fields["metadataPersists"]) >= 4,
                f"final STATS metadataPersists={stats_fields['metadataPersists']} (expected >= 4)")
        require(int(stats_fields["deniedOpens"]) >= 9,
                f"final STATS deniedOpens={stats_fields['deniedOpens']} (expected >= 9)")
        print(
            f"ok {label}: final-relations fetches={stats_fields['fetches']} "
            f"opensBacking={stats_fields['opensBacking']} "
            f"kernelOpens={stats_fields['kernelOpens']} "
            f"kernelCloses={stats_fields['kernelCloses']} "
            f"readsBacking={stats_fields['readsBacking']} "
            f"scopes={stats_fields['scopes']} "
            f"scopesNegotiated={stats_fields['scopesNegotiated']} "
            f"opensVirtual={stats_fields['opensVirtual']} "
            f"readsVirtual={stats_fields['readsVirtual']} "
            f"metadataPersists={stats_fields['metadataPersists']} "
            f"deniedOpens={stats_fields['deniedOpens']}"
        )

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
