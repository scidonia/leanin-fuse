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
VIRTUAL_BYTES = b"mounted projection virtual file\n"
SHADOW_BYTES = b"shadowed virtual content\n"
DOCS_README_BYTES = b"mounted projection docs readme\n"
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
