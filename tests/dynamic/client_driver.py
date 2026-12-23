#!/usr/bin/env python3
"""Client-side mounted dynamic projection verification driver.

Starts the mounted dynamic server over a temporary work directory, waits for machine-readable
READY, verifies old/new tree contents, open-handle pinning, node-id rebinding, metadata
versioning, cache invalidation/generation-checked fills, concurrent listing/read snapshot
consistency during a live refresh without remount, notification negotiation/emission, and clean
unmount. Every failure is loud and nonzero; a blocker before READY prints the exact BLOCKED line
and exits nonzero.
"""

import argparse
import errno
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
import traceback


KEEP_BYTES = b"keep-v1\n"
CHANGE_V1 = b"change-v1\n"
CHANGE_V2 = b"change-v2-extended\n"
REMOVE_V1 = b"remove-v1\n"
ADDED_V1 = b"added-v1\n"

OLD_ROOT = [".metadata.json", "dir"]
NEW_ROOT = [".metadata.json", "added.txt", "dir"]
OLD_DIR = [".metadata.json", "change.txt", "keep.txt", "remove.txt"]
NEW_DIR = [".metadata.json", "change.txt", "keep.txt"]


def metadata_bytes(version, entries):
    pairs = sorted(entries, key=lambda pair: pair[0])
    rendered = (
        '{"version":' + str(version) + ',"entries":['
        + ",".join(f'["{key}","{value}"]' for key, value in pairs)
        + "]}"
    )
    return rendered.encode("utf-8")


META_ROOT_V1 = metadata_bytes(1, [("directory", "/"), ("state", "base")])
META_DIR_V1 = metadata_bytes(1, [("directory", "dir"), ("state", "base")])
META_DIR_V2 = metadata_bytes(2, [("directory", "dir"), ("state", "changed")])


class SuiteFailure(Exception):
    pass


class ServerBlocked(Exception):
    def __init__(self, line):
        super().__init__(line)
        self.line = line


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


def read_fd_from_start(fd):
    os.lseek(fd, 0, os.SEEK_SET)
    chunks = []
    while True:
        chunk = os.read(fd, 65536)
        if not chunk:
            break
        chunks.append(chunk)
    return b"".join(chunks)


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
    deadline = time.monotonic() + 30.0
    while time.monotonic() < deadline:
        lines = read_lines(report_path)
        for line in lines:
            if line.startswith("BLOCKED "):
                raise ServerBlocked(line)
            if line.startswith("READY "):
                return line
        rc = proc.poll()
        if rc is not None:
            for line in read_lines(report_path):
                if line.startswith("BLOCKED "):
                    raise ServerBlocked(line)
            raise SuiteFailure(f"server exited with {rc} before reporting READY")
        time.sleep(0.05)
    raise SuiteFailure("server did not report READY within 30s")


class ControlChannel:
    def __init__(self, mountpoint, control_path, report_path, proc, label):
        self.mountpoint = mountpoint
        self.control_path = control_path
        self.report_path = report_path
        self.proc = proc
        self.label = label
        self.seq = 0

    def _lines_for(self, seq):
        prefix = f"CONTROL seq={seq} "
        return [line for line in read_lines(self.report_path) if line.startswith(prefix)]

    def _wait_control(self, seq):
        deadline = time.monotonic() + 30.0
        while time.monotonic() < deadline:
            matches = self._lines_for(seq)
            if matches:
                require(len(matches) == 1,
                        f"expected one CONTROL seq={seq} line, observed {matches!r}")
                return matches[0]
            if self.proc.poll() is not None:
                matches = self._lines_for(seq)
                require(matches, f"server exited before CONTROL seq={seq}")
                return matches[0]
            time.sleep(0.02)
        raise SuiteFailure(f"timeout waiting for CONTROL seq={seq}")

    def apply(self, command, expected_detail, result_prefix=None):
        self.seq += 1
        seq = self.seq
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
        result = None
        if result_prefix is not None:
            rows = [
                line for line in read_lines(self.report_path)
                if line.startswith(result_prefix + f" seq={seq} ")
            ]
            require(len(rows) == 1,
                    f"expected one {result_prefix} seq={seq} line, observed {rows!r}")
            result = rows[0]
        print(f"ok {self.label}: control seq={seq} status=ok detail={expected_detail}")
        return result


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
    max_stack = fields.get("maxStackDepth", "")
    require(re.fullmatch(r"[0-9]+", max_stack) is not None,
            f"READY maxStackDepth={max_stack!r} is not numeric")
    notifications = fields.get("notifications", "")
    require(notifications in ("negotiated", "unsupported"),
            f"READY notifications={notifications!r} (expected negotiated or unsupported)")
    minor = int(protocol.split(".", 1)[1])
    if minor >= 12:
        require(notifications == "negotiated",
                f"READY notifications={notifications!r} with protocol minor {minor} >= 12")
    require(fields.get("pump") == "leanin-iosource",
            f"READY pump={fields.get('pump')!r} (expected leanin-iosource)")
    require(fields.get("mountpoint") == mountpoint,
            f"READY mountpoint={fields.get('mountpoint')!r} != {mountpoint!r}")
    pid = fields.get("pid", "")
    require(re.fullmatch(r"[0-9]+", pid) is not None, f"READY pid={pid!r} is not numeric")
    require(int(pid) == proc_pid, f"READY pid={pid} != server pid {proc_pid}")
    return fields


def validate_done(done_line, ready_fields, mountpoint):
    fields = parse_kv(done_line)
    require(fields.get("status") == "ok", f"DONE status={fields.get('status')!r} != ok")
    require(fields.get("cleanUnmount") == "ok",
            f"DONE cleanUnmount={fields.get('cleanUnmount')!r} != ok")
    require(fields.get("mountTool") == ready_fields["mountTool"],
            "DONE mountTool does not match READY")
    require(fields.get("mountToolVersion") == ready_fields["mountToolVersion"],
            "DONE mountToolVersion does not match READY")
    require(fields.get("protocol") == ready_fields["protocol"],
            "DONE protocol does not match READY")
    require(fields.get("mountpoint") == mountpoint,
            "DONE mountpoint does not match mountpoint")
    return fields


def run_suite(args):
    label = args.label
    workdir = os.path.abspath(args.workdir)
    mnt = os.path.join(workdir, "mnt")
    control = os.path.join(workdir, "control")
    report = os.path.join(workdir, "report")
    server_log = os.path.join(workdir, "server.log")
    if os.path.isdir(workdir):
        shutil.rmtree(workdir)
    os.makedirs(mnt)
    with open(control, "w", encoding="utf-8"):
        pass

    env = os.environ.copy()
    if args.lib_dir:
        existing = env.get("LD_LIBRARY_PATH", "")
        env["LD_LIBRARY_PATH"] = args.lib_dir + (":" + existing if existing else "")
    log_handle = open(server_log, "w", encoding="utf-8")
    proc = subprocess.Popen([args.server, mnt, control, report],
                            stdout=log_handle, stderr=subprocess.STDOUT, env=env)
    try:
        ready_line = wait_for_ready(proc, report, server_log)
        ready_fields = validate_ready(ready_line, mnt, proc.pid)
        print(
            f"ok {label}: READY mountTool={ready_fields['mountTool']} "
            f"mountToolVersion={ready_fields['mountToolVersion']} "
            f"protocol={ready_fields['protocol']} flags={ready_fields['flags']} "
            f"flags2={ready_fields['flags2']} maxStackDepth={ready_fields['maxStackDepth']} "
            f"notifications={ready_fields['notifications']} pump={ready_fields['pump']} "
            f"mountpoint={mnt}"
        )
        channel = ControlChannel(mnt, control, report, proc, label)

        # Pre-refresh tree and pinned open handles.
        old_listing = sorted(os.listdir(mnt))
        require(old_listing == OLD_ROOT, f"pre-refresh listing {old_listing!r} != {OLD_ROOT!r}")
        old_dir_listing = sorted(os.listdir(os.path.join(mnt, "dir")))
        require(old_dir_listing == OLD_DIR,
                f"pre-refresh dir listing {old_dir_listing!r} != {OLD_DIR!r}")
        require(read_bytes(os.path.join(mnt, "dir", "keep.txt")) == KEEP_BYTES,
                "pre-refresh dir/keep.txt bytes mismatch")
        require(read_bytes(os.path.join(mnt, "dir", "change.txt")) == CHANGE_V1,
                "pre-refresh dir/change.txt bytes mismatch")
        require(read_bytes(os.path.join(mnt, "dir", "remove.txt")) == REMOVE_V1,
                "pre-refresh dir/remove.txt bytes mismatch")
        require(read_bytes(os.path.join(mnt, ".metadata.json")) == META_ROOT_V1,
                "pre-refresh root .metadata.json mismatch")
        require(read_bytes(os.path.join(mnt, "dir", ".metadata.json")) == META_DIR_V1,
                "pre-refresh dir/.metadata.json mismatch")
        old_keep_ino = os.stat(os.path.join(mnt, "dir", "keep.txt")).st_ino

        change_fd = os.open(os.path.join(mnt, "dir", "change.txt"), os.O_RDONLY)
        remove_fd = os.open(os.path.join(mnt, "dir", "remove.txt"), os.O_RDONLY)
        meta_fd = os.open(os.path.join(mnt, "dir", ".metadata.json"), os.O_RDONLY)
        old_change_ino = os.fstat(change_fd).st_ino
        old_remove_ino = os.fstat(remove_fd).st_ino
        old_meta_ino = os.fstat(meta_fd).st_ino
        try:
            require(read_fd_from_start(change_fd) == CHANGE_V1,
                    "pinned change fd initial bytes mismatch")
            require(read_fd_from_start(remove_fd) == REMOVE_V1,
                    "pinned remove fd initial bytes mismatch")
            require(read_fd_from_start(meta_fd) == META_DIR_V1,
                    "pinned metadata fd initial bytes mismatch")

            def pread_fd(fd, size=65536):
                return os.pread(fd, size, 0)

            # Pre-refresh cache fills at generation 0.
            line = channel.apply("cache-fill 0 dir/keep.txt 1", "cache-fill", "CACHE")
            fields = parse_kv(line)
            require(fields.get("action") == "fill" and fields.get("accepted") == "true"
                    and fields.get("generation") == "0" and fields.get("entry") == "1/0",
                    f"pre-refresh keep cache fill unexpected: {line!r}")
            line = channel.apply("cache-fill 0 dir/change.txt 1", "cache-fill", "CACHE")
            fields = parse_kv(line)
            require(fields.get("accepted") == "true" and fields.get("generation") == "0"
                    and fields.get("entry") == "1/0",
                    f"pre-refresh change cache fill unexpected: {line!r}")

            # Concurrent root listers and pre-opened fd readers while a refresh is installed
            # without remount. Entry invalidations target the dir parent inode, so root listing
            # stays deadlock-free while still observing complete old or new root entry sets.
            stop_event = threading.Event()
            seen_listings = []
            seen_change_bytes = []
            seen_remove_values = []
            seen_root_meta = []
            worker_errors = []
            lock = threading.Lock()

            def worker():
                while not stop_event.is_set():
                    try:
                        listing = sorted(os.listdir(mnt))
                        with lock:
                            seen_listings.append(listing)
                        with lock:
                            seen_change_bytes.append(pread_fd(change_fd))
                            seen_remove_values.append(pread_fd(remove_fd))
                        try:
                            data = read_bytes(os.path.join(mnt, ".metadata.json"))
                            with lock:
                                seen_root_meta.append(data)
                        except FileNotFoundError:
                            with lock:
                                seen_root_meta.append(b"<enoent>")
                    except Exception as exc:  # noqa: BLE001 - record for loud failure
                        with lock:
                            worker_errors.append(f"{exc!r}\n{traceback.format_exc()}")
                        return

            threads = [threading.Thread(target=worker, daemon=True) for _ in range(8)]
            for thread in threads:
                thread.start()
            time.sleep(0.05)
            refresh_line = channel.apply("refresh-basic", "refresh-basic", "REFRESH")
            stop_event.set()
            for thread in threads:
                thread.join(timeout=10)
                require(not thread.is_alive(), "concurrent reader/list worker did not stop")
            require(not worker_errors, f"concurrent worker errors: {worker_errors!r}")
            refresh_fields = parse_kv(refresh_line)
            require(refresh_fields.get("generation") == "1",
                    f"REFRESH generation={refresh_fields.get('generation')!r} != 1")
            invalidations = int(refresh_fields.get("invalidations", "0"))
            emitted = int(refresh_fields.get("emitted", "0"))
            suppressed = int(refresh_fields.get("suppressed", "0"))
            require(invalidations == 7,
                    f"REFRESH invalidations={invalidations} (expected 3 entry + 4 inode = 7)")
            if ready_fields["notifications"] == "negotiated":
                require(emitted == invalidations and suppressed == 0,
                        f"REFRESH emitted={emitted} suppressed={suppressed} "
                        f"invalidations={invalidations}")
            else:
                require(emitted == 0 and suppressed == invalidations,
                        f"REFRESH unsupported notifications emitted={emitted} "
                        f"suppressed={suppressed} invalidations={invalidations}")
            require(len(seen_listings) > 0, "concurrent listing worker observed no listings")
            for listing in seen_listings:
                require(listing in (OLD_ROOT, NEW_ROOT),
                        f"torn listing observed during refresh: {listing!r}")
            for data in seen_change_bytes:
                require(data == CHANGE_V1, f"pinned change fd bytes changed: {data!r}")
            for data in seen_remove_values:
                require(data == REMOVE_V1, f"pinned remove fd bytes changed: {data!r}")
            for data in seen_root_meta:
                require(data == META_ROOT_V1, f"root metadata changed unexpectedly: {data!r}")
            print(
                f"ok {label}: refresh generation=1 invalidations={invalidations} "
                f"emitted={emitted} suppressed={suppressed} "
                f"notifications={refresh_fields.get('notifications')} "
                f"concurrent-listings={len(seen_listings)} old/new-whole=1"
            )

            # Open handles stay pinned to old content across the refresh.
            require(read_fd_from_start(change_fd) == CHANGE_V1,
                    "pre-opened change fd did not keep pinned v1 bytes after refresh")
            require(read_fd_from_start(remove_fd) == REMOVE_V1,
                    "pre-opened remove fd did not keep pinned bytes after removal")
            require(os.fstat(change_fd).st_ino == old_change_ino,
                    "pre-opened change fd inode changed")
            require(os.fstat(remove_fd).st_ino == old_remove_ino,
                    "pre-opened remove fd inode changed")
            require(read_fd_from_start(meta_fd) == META_DIR_V1,
                    "pre-opened metadata fd did not keep pinned v1 content")

            # New opens see the new tree: add/remove/change and rebinding.
            new_listing = sorted(os.listdir(mnt))
            require(new_listing == NEW_ROOT, f"post-refresh listing {new_listing!r} != {NEW_ROOT!r}")
            new_dir_listing = sorted(os.listdir(os.path.join(mnt, "dir")))
            require(new_dir_listing == NEW_DIR,
                    f"post-refresh dir listing {new_dir_listing!r} != {NEW_DIR!r}")
            require(read_bytes(os.path.join(mnt, "added.txt")) == ADDED_V1,
                    "added.txt content mismatch after refresh")
            require(read_bytes(os.path.join(mnt, "dir", "keep.txt")) == KEEP_BYTES,
                    "dir/keep.txt content changed after refresh")
            new_keep_ino = os.stat(os.path.join(mnt, "dir", "keep.txt")).st_ino
            require(new_keep_ino == old_keep_ino,
                    f"unchanged keep.txt did not retain its node id: {new_keep_ino} != {old_keep_ino}")
            added_ino = os.stat(os.path.join(mnt, "added.txt")).st_ino
            require(read_bytes(os.path.join(mnt, "dir", "change.txt")) == CHANGE_V2,
                    "dir/change.txt new open did not see v2 content")
            try:
                os.stat(os.path.join(mnt, "dir", "remove.txt"))
                raise SuiteFailure("removed path dir/remove.txt still resolves after refresh")
            except FileNotFoundError:
                pass
            new_change_ino = os.stat(os.path.join(mnt, "dir", "change.txt")).st_ino
            require(new_change_ino != old_change_ino,
                    f"changed path did not rebind to a new inode: {new_change_ino} == {old_change_ino}")

            # Metadata versioning: new opens see v2, old fd keeps v1, other scope keeps v1.
            require(read_bytes(os.path.join(mnt, "dir", ".metadata.json")) == META_DIR_V2,
                    "new dir/.metadata.json open did not see version 2 content")
            require(read_bytes(os.path.join(mnt, ".metadata.json")) == META_ROOT_V1,
                    "unchanged root .metadata.json content changed")
            new_meta_ino = os.stat(os.path.join(mnt, "dir", ".metadata.json")).st_ino
            require(new_meta_ino != old_meta_ino,
                    f"metadata path did not rebind to a new inode: {new_meta_ino} == {old_meta_ino}")
            print(
                f"ok {label}: pinned-handles old-change-ino={old_change_ino} "
                f"new-change-ino={new_change_ino} old-meta-ino={old_meta_ino} "
                f"new-meta-ino={new_meta_ino} added=1 removed=1 metadata-v2=1"
            )

            # Cache invalidation and generation-checked fills through the live state cell.
            line = channel.apply("cache-observe dir/keep.txt", "cache-observe", "CACHE")
            fields = parse_kv(line)
            require(fields.get("generation") == "1" and fields.get("entry") == "1/0",
                    f"keep cache observe unexpected: {line!r}")
            line = channel.apply("cache-observe dir/change.txt", "cache-observe", "CACHE")
            fields = parse_kv(line)
            require(fields.get("generation") == "1" and fields.get("entry") == "none",
                    f"changed path cache was not invalidated: {line!r}")
            line = channel.apply("cache-fill 0 dir/change.txt 2", "cache-fill", "CACHE")
            fields = parse_kv(line)
            require(fields.get("accepted") == "false" and fields.get("generation") == "1"
                    and fields.get("entry") == "none",
                    f"stale generation-0 fill was not rejected: {line!r}")
            line = channel.apply("cache-fill 1 dir/change.txt 2", "cache-fill", "CACHE")
            fields = parse_kv(line)
            require(fields.get("accepted") == "true" and fields.get("generation") == "1"
                    and fields.get("entry") == "2/1",
                    f"current generation-1 fill was not accepted: {line!r}")
            line = channel.apply("observe", "observe", "STATE")
            fields = parse_kv(line)
            require(fields.get("generation") == "1",
                    f"STATE generation={fields.get('generation')!r} != 1")
            require(fields.get("metadataPrimary") == "2",
                    f"STATE metadataPrimary={fields.get('metadataPrimary')!r} != 2")
            require(fields.get("metadataSecondary") == "1",
                    f"STATE metadataSecondary={fields.get('metadataSecondary')!r} != 1")
            require(fields.get("removedNode") == "none",
                    f"STATE removedNode={fields.get('removedNode')!r} != none")
            require(fields.get("keepNode") == str(new_keep_ino),
                    f"STATE keepNode={fields.get('keepNode')!r} != retained keep inode {new_keep_ino}")
            require(fields.get("changeNode") == str(new_change_ino),
                    f"STATE changeNode={fields.get('changeNode')!r} != new change inode {new_change_ino}")
            require(fields.get("addedNode") == str(added_ino),
                    f"STATE addedNode={fields.get('addedNode')!r} != added inode {added_ino}")
            require(int(fields.get("retiredCount", "0")) >= 1,
                    f"STATE retiredCount={fields.get('retiredCount')!r} < 1")
            print(
                f"ok {label}: cache-invalidation keep=1/0 change-invalidated=1 "
                f"stale-rejected=1 current-fill=2/1 metadata-primary=2 metadata-secondary=1"
            )
        finally:
            for fd in (change_fd, remove_fd, meta_fd):
                try:
                    os.close(fd)
                except OSError:
                    pass

        proc.send_signal(signal.SIGTERM)
        try:
            rc = proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            raise SuiteFailure("server did not exit after SIGTERM")
        require(rc == 0, f"server exited {rc} after SIGTERM")
        done_line = None
        for line in read_lines(report):
            if line.startswith("DONE "):
                done_line = line
        require(done_line is not None, "server did not report DONE")
        done_fields = validate_done(done_line, ready_fields, mnt)
        stats_line = None
        for line in read_lines(report):
            if line.startswith("STATS "):
                stats_line = line
        require(stats_line is not None, "server did not report STATS")
        stats = parse_kv(stats_line)
        require(stats.get("generation") == "1", f"STATS generation={stats.get('generation')!r}")
        require(int(stats.get("refreshes", "0")) >= 1, "STATS refreshes < 1")
        require(int(stats.get("cacheRejects", "0")) >= 1, "STATS cacheRejects < 1")
        require(int(stats.get("cacheAccepts", "0")) >= 2, "STATS cacheAccepts < 2")
        require(int(stats.get("opens", "0")) >= 1, "STATS opens < 1")
        require(int(stats.get("reads", "0")) >= 1, "STATS reads < 1")
        if ready_fields["notifications"] == "negotiated":
            require(int(stats.get("notificationsEmitted", "0")) >= 1,
                    "STATS notificationsEmitted < 1 with negotiated notifications")
        require(not mountpoint_listed(mnt),
                f"mountpoint {mnt} is still listed in /proc/self/mountinfo")
        print(
            f"ok {label}: DONE status={done_fields['status']} "
            f"cleanUnmount={done_fields['cleanUnmount']} "
            f"mountTool={done_fields['mountTool']} "
            f"mountToolVersion={done_fields['mountToolVersion']} "
            f"protocol={done_fields['protocol']} mountpoint={mnt}"
        )
        print(f"ok {label}: clean-unmount mountpoint={mnt} gone=1")
        if args.report_out and os.path.isfile(report):
            parent = os.path.dirname(args.report_out)
            if parent:
                os.makedirs(parent, exist_ok=True)
            shutil.copyfile(report, args.report_out)
        return 0
    finally:
        if proc.poll() is None:
            proc.send_signal(signal.SIGTERM)
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        log_handle.close()
        if os.path.isdir(mnt) and mountpoint_listed(mnt):
            fusermount = shutil.which("fusermount3")
            if fusermount:
                subprocess.run([fusermount, "-u", "-z", "--", mnt],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        if args.report_out and os.path.isfile(report) and not os.path.exists(args.report_out):
            parent = os.path.dirname(args.report_out)
            if parent:
                os.makedirs(parent, exist_ok=True)
            shutil.copyfile(report, args.report_out)


def main():
    parser = argparse.ArgumentParser(description="Mounted dynamic projection client driver")
    parser.add_argument("--server", required=True, help="built dynamic mounted server")
    parser.add_argument("--lib-dir", default="", help="directory holding server shared libraries")
    parser.add_argument("--workdir", required=True, help="temporary local directory for the run")
    parser.add_argument("--report-out", default="", help="path to copy the server report to")
    parser.add_argument("--label", default="dynamic-mounted", help="ok-line evidence label")
    args = parser.parse_args()
    workdir = os.path.abspath(args.workdir)
    try:
        return run_suite(args)
    except ServerBlocked as blocked:
        print(blocked.line)
        print(f"FAIL {args.label}: server reported BLOCKED before READY", file=sys.stderr)
        show_diagnostics(os.path.join(workdir, "report"),
                         os.path.join(workdir, "server.log"))
        return 2
    except SuiteFailure as failure:
        print(f"FAIL {args.label}: {failure}", file=sys.stderr)
        show_diagnostics(os.path.join(workdir, "report"),
                         os.path.join(workdir, "server.log"))
        return 1
    except Exception as failure:  # unexpected harness failure is loud, not skipped
        print(f"FAIL {args.label}: unexpected error: {failure}", file=sys.stderr)
        show_diagnostics(os.path.join(workdir, "report"),
                         os.path.join(workdir, "server.log"))
        return 1


if __name__ == "__main__":
    sys.exit(main())
