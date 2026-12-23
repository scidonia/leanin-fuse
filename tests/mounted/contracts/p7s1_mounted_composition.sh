#!/usr/bin/env bash
# P7S1B contract: mounted cached-projection fixture, control channel, and no-fallback refusal on
# the unprivileged host.
#
# Run from the worktree root inside the flake dev shell after building the nested package:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s1_mounted_composition.sh
#
# The script self-wraps in `unshare -Urm`, starts the already-built
# `tests/mounted/.lake/build/bin/leanin-fuse-mounted-projection` server directly with the nested
# LeanIn LD_LIBRARY_PATH, drives client-visible filesystem observations and the unique-name
# control lookup channel, triggers one backing open to observe the honest EPERM refusal, parses
# the READY/CONTROL/BLOCKED/STATS/DONE report lines as structured fields, and confirms clean
# cleanup on every exit path. Fixture expectations are read from
# `tests/mounted/MountedProjection/Fixture.lean` rather than retyped.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../../.." && pwd)}"

if [ "${LEANIN_FUSE_MOUNTED_COMPOSITION_IN_USERNS:-0}" != "1" ]; then
  if ! command -v unshare >/dev/null 2>&1; then
    echo "FAIL p7s1b: unshare is unavailable; cannot enter the user/mount namespace"
    echo "p7s1b mounted composition: 0 passed, 1 failed, 1 total"
    exit 1
  fi
  exec unshare -Urm -- env LEANIN_FUSE_MOUNTED_COMPOSITION_IN_USERNS=1 \
    LEANIN_FUSE_WORKTREE="$root" bash "$script_dir/p7s1_mounted_composition.sh" "$@"
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "FAIL p7s1b: python3 is unavailable for client observations"
  echo "p7s1b mounted composition: 0 passed, 1 failed, 1 total"
  exit 1
fi

if ! cd "$root"; then
  echo "FAIL p7s1b: cannot enter repository root $root"
  echo "p7s1b mounted composition: 0 passed, 1 failed, 1 total"
  exit 1
fi

tmp=""
mnt=""
cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ -n "$tmp" ] && [ -d "$tmp" ]; then
    if [ -f "$tmp/server.pid" ]; then
      local spid
      spid="$(cat "$tmp/server.pid" 2>/dev/null || true)"
      if [ -n "$spid" ] && kill -0 "$spid" 2>/dev/null; then
        kill -TERM "$spid" 2>/dev/null || true
        local _
        for _ in $(seq 1 100); do
          kill -0 "$spid" 2>/dev/null || break
          sleep 0.05
        done
        kill -KILL "$spid" 2>/dev/null || true
      fi
    fi
    if [ -n "$mnt" ] && [ -d "$mnt" ]; then
      if awk '{ if ($5 == mnt) found=1 } END { exit !found }' mnt="$mnt" /proc/self/mountinfo 2>/dev/null; then
        fusermount3 -u -z -- "$mnt" >/dev/null 2>&1 || true
      fi
    fi
    rm -rf "$tmp"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-mounted-composition.XXXXXX")" || {
  echo "FAIL p7s1b: cannot create temporary directory"
  echo "p7s1b mounted composition: 0 passed, 1 failed, 1 total"
  exit 1
}
mnt="$tmp/mnt"
mkdir "$mnt" || {
  echo "FAIL p7s1b: cannot create mountpoint $mnt"
  echo "p7s1b mounted composition: 0 passed, 1 failed, 1 total"
  exit 1
}
mkdir "$tmp/cache" || {
  echo "FAIL p7s1b: cannot create cache root"
  echo "p7s1b mounted composition: 0 passed, 1 failed, 1 total"
  exit 1
}
: > "$tmp/control" || {
  echo "FAIL p7s1b: cannot create control file"
  echo "p7s1b mounted composition: 0 passed, 1 failed, 1 total"
  exit 1
}

python3 - "$root" "$tmp" <<'PY'
import errno
import json
import os
import re
import subprocess
import sys
import time

root, tmp = sys.argv[1], sys.argv[2]
mnt = os.path.join(tmp, "mnt")
cache = os.path.join(tmp, "cache")
control = os.path.join(tmp, "control")
report = os.path.join(tmp, "report")
log = os.path.join(tmp, "server.log")
pidfile = os.path.join(tmp, "server.pid")
server_bin = os.path.join(root, "tests/mounted/.lake/build/bin/leanin-fuse-mounted-projection")
fixture_lean = os.path.join(root, "tests/mounted/MountedProjection/Fixture.lean")

passed = 0
failed = 0


def ok(name, detail=""):
    global passed
    passed += 1
    if detail:
        print(f"ok p7s1b: {name} [{detail}]")
    else:
        print(f"ok p7s1b: {name}")


def fail(name, detail):
    global failed
    failed += 1
    print(f"FAIL p7s1b: {name}: {detail}")


def check(name, condition, detail):
    if condition:
        ok(name, detail)
    else:
        fail(name, detail)


def read_report():
    try:
        with open(report, "r", encoding="utf-8", errors="replace") as handle:
            return handle.read().splitlines()
    except OSError:
        return []


def read_file(path):
    with open(path, "rb") as handle:
        return handle.read()


def parse_kv_line(line, first_token):
    tokens = line.split(" ")
    if not tokens or tokens[0] != first_token:
        return None
    fields = {}
    for token in tokens[1:]:
        match = re.fullmatch(r"([A-Za-z0-9_]+)=(.*)", token)
        if not match:
            return None
        key, value = match.groups()
        if key in fields:
            return None
        fields[key] = value
    return fields


def lean_unescape(literal):
    out = []
    index = 0
    mapping = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\", "'": "'"}
    while index < len(literal):
        char = literal[index]
        if char != "\\":
            out.append(char)
            index += 1
            continue
        index += 1
        if index >= len(literal):
            raise ValueError("dangling backslash in Lean string literal")
        escaped = literal[index]
        index += 1
        if escaped in mapping:
            out.append(mapping[escaped])
        elif escaped == "u" and index + 4 <= len(literal):
            out.append(chr(int(literal[index:index + 4], 16)))
            index += 4
        elif escaped == "x" and index + 2 <= len(literal):
            out.append(chr(int(literal[index:index + 2], 16)))
            index += 2
        else:
            raise ValueError(f"unsupported Lean string escape \\{escaped}")
    return "".join(out)


def parse_fixture_constants(path):
    with open(path, "r", encoding="utf-8") as handle:
        text = handle.read()

    def byte_const(name):
        match = re.search(
            r'^def\s+' + re.escape(name) + r'\s*:\s*ByteArray\s*:=\s*"((?:[^"\\]|\\.)*)"\.toUTF8\s*$',
            text,
            re.M,
        )
        if not match:
            raise ValueError(f"missing ByteArray constant {name} in {path}")
        return lean_unescape(match.group(1)).encode("utf-8")

    def uint_const(name):
        match = re.search(
            r"^def\s+" + re.escape(name) + r"\s*:\s*UInt64\s*:=\s*(\d+)\s*$",
            text,
            re.M,
        )
        if not match:
            raise ValueError(f"missing UInt64 constant {name} in {path}")
        return int(match.group(1))

    version_match = re.search(r"def\s+versionFor\b.*?\bgetD\s+(\d+)", text, re.S)
    if not version_match:
        raise ValueError(f"missing default metadata version in {path}")

    return {
        "virtual": byte_const("virtualBytes"),
        "shadow": byte_const("shadowVirtualBytes"),
        "docs_readme": byte_const("docsReadmeBytes"),
        "backing_large_size": uint_const("backingLargeSize"),
        "default_version": int(version_match.group(1)),
    }


def mountinfo_has(path):
    try:
        with open("/proc/self/mountinfo", "r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                parts = line.split(" ")
                if len(parts) > 4 and parts[4] == path:
                    return line.strip()
    except OSError:
        return "UNREADABLE"
    return ""


def cleanup_and_check(proc, mnt_path):
    details = []
    if proc is not None:
        if proc.poll() is None:
            proc.terminate()
            for _ in range(200):
                if proc.poll() is not None:
                    break
                time.sleep(0.05)
            if proc.poll() is None:
                proc.kill()
        try:
            proc.wait(timeout=2)
        except Exception:
            details.append("server process did not exit")
    listed = mountinfo_has(mnt_path)
    if listed == "UNREADABLE":
        details.append("cannot read /proc/self/mountinfo")
    elif listed:
        subprocess.run(
            ["fusermount3", "-u", "-z", "--", mnt_path],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        still = mountinfo_has(mnt_path)
        if still:
            details.append(f"mountpoint still mounted: {still!r}")
    leftovers = []
    try:
        pids = os.listdir("/proc")
    except OSError as exc:
        pids = []
        details.append(f"cannot scan /proc: {exc}")
    for entry in pids:
        if not entry.isdigit():
            continue
        pid = int(entry)
        if pid == os.getpid():
            continue
        try:
            with open(f"/proc/{pid}/cmdline", "rb") as handle:
                raw = handle.read()
        except OSError:
            continue
        cmd = raw.replace(b"\0", b" ").decode("utf-8", "replace").strip()
        if mnt_path in cmd or (server_bin in cmd and tmp in cmd):
            leftovers.append(f"pid={pid} cmd={cmd!r}")
    if leftovers:
        details.append("leftover processes: " + "; ".join(leftovers))
    if details:
        fail("cleanup leaves no server process or mounted path", "; ".join(details))
    else:
        ok("cleanup leaves no server process or mounted path")


def run_checks():
    try:
        consts = parse_fixture_constants(fixture_lean)
        ok("fixture constants parsed from MountedProjection/Fixture.lean")
    except Exception as exc:
        fail("fixture constants parsed from MountedProjection/Fixture.lean", str(exc))
        return
    check(
        "fixture default metadata version is 1",
        consts["default_version"] == 1,
        f"observed={consts['default_version']}",
    )

    if not (os.path.isfile(server_bin) and os.access(server_bin, os.X_OK)):
        fail(
            "prebuilt server executable exists",
            f"missing or not executable: {server_bin}",
        )
        return
    ok("prebuilt server executable exists", server_bin)

    proc = None
    log_handle = None
    try:
        env = os.environ.copy()
        leanin_libs = os.path.join(
            root, "tests/mounted/.lake/packages/leanin/.lake/build/lib"
        )
        leanin_core_libs = os.path.join(
            root,
            "tests/mounted/.lake/packages/leanin/leanin-core/.lake/build/lib",
        )
        inherited = env.get("LD_LIBRARY_PATH", "")
        env["LD_LIBRARY_PATH"] = ":".join(
            part for part in (leanin_libs, leanin_core_libs, inherited) if part
        )
        log_handle = open(log, "wb")
        proc = subprocess.Popen(
            [server_bin, mnt, cache, control, report],
            cwd=root,
            stdout=log_handle,
            stderr=subprocess.STDOUT,
            env=env,
        )
        with open(pidfile, "w", encoding="utf-8") as handle:
            handle.write(str(proc.pid))

        ready_line = None
        for _ in range(600):
            lines = read_report()
            for line in lines:
                if line.startswith("READY "):
                    ready_line = line
                    break
            if ready_line:
                break
            if any(line.startswith("BLOCKED ") for line in lines):
                break
            if proc.poll() is not None:
                break
            time.sleep(0.05)
        if ready_line is None:
            fail(
                "READY line emitted within watchdog",
                f"report={read_report()!r} exit={proc.poll()}",
            )
            return

        ready = parse_kv_line(ready_line, "READY")
        expected_ready_keys = {
            "pid",
            "mountTool",
            "mountToolVersion",
            "protocol",
            "flags",
            "flags2",
            "maxStackDepth",
            "passthrough",
            "mountpoint",
            "pump",
        }
        if ready is None:
            fail("READY line parsed as structured key=value fields", repr(ready_line))
            return
        check(
            "READY line exact field set",
            set(ready.keys()) == expected_ready_keys,
            f"observed={sorted(ready.keys())} expected={sorted(expected_ready_keys)}",
        )
        check(
            "READY.pid is numeric and equals started server pid",
            re.fullmatch(r"\d+", ready.get("pid", "")) is not None
            and int(ready["pid"]) == proc.pid,
            f"reported={ready.get('pid')!r} process={proc.pid}",
        )
        check(
            "READY.mountTool is fusermount3",
            ready.get("mountTool") == "fusermount3",
            f"observed={ready.get('mountTool')!r}",
        )
        check(
            "READY.mountToolVersion is dotted-numeric",
            re.fullmatch(r"\d+(?:\.\d+)+", ready.get("mountToolVersion", ""))
            is not None,
            f"observed={ready.get('mountToolVersion')!r}",
        )
        check(
            "READY.protocol is 7.<minor>",
            re.fullmatch(r"7\.\d+", ready.get("protocol", "")) is not None,
            f"observed={ready.get('protocol')!r}",
        )
        check(
            "READY.flags is decimal",
            re.fullmatch(r"\d+", ready.get("flags", "")) is not None,
            f"observed={ready.get('flags')!r}",
        )
        flags2_text = ready.get("flags2", "")
        check(
            "READY.flags2 is decimal and carries FUSE_PASSTHROUGH bit 32",
            re.fullmatch(r"\d+", flags2_text) is not None
            and (int(flags2_text) & 32) != 0,
            f"observed={flags2_text!r}",
        )
        check(
            "READY.maxStackDepth is 1",
            ready.get("maxStackDepth") == "1",
            f"observed={ready.get('maxStackDepth')!r}",
        )
        check(
            "READY.passthrough is negotiated",
            ready.get("passthrough") == "negotiated",
            f"observed={ready.get('passthrough')!r}",
        )
        check(
            "READY.mountpoint equals scenario mountpoint",
            ready.get("mountpoint") == mnt,
            f"observed={ready.get('mountpoint')!r} expected={mnt!r}",
        )
        check(
            "READY.pump is leanin-iosource",
            ready.get("pump") == "leanin-iosource",
            f"observed={ready.get('pump')!r}",
        )

        # --- fixture tree ------------------------------------------------------------
        expected_root = sorted(
            [
                "docs",
                "alias",
                "virtual.txt",
                "backing.bin",
                "small.bin",
                "fail-fetch.bin",
                "shadowed.txt",
                "broken-metadata",
                "perm.txt",
                ".metadata.json",
            ]
        )
        try:
            root_entries = sorted(os.listdir(mnt))
            check(
                "fixture root listing equals exact fixture entry set",
                root_entries == expected_root,
                f"observed={root_entries} expected={expected_root}",
            )
            docs_entries = sorted(os.listdir(os.path.join(mnt, "docs")))
            alias_entries = sorted(os.listdir(os.path.join(mnt, "alias")))
            check(
                "docs listing includes readme.txt and .metadata.json",
                docs_entries == [".metadata.json", "readme.txt"],
                f"observed={docs_entries}",
            )
            check(
                "alias listing equals docs listing",
                alias_entries == docs_entries,
                f"alias={alias_entries} docs={docs_entries}",
            )
        except OSError as exc:
            fail("fixture tree listings readable", f"listdir failed: {exc}")

        # --- userspace content -------------------------------------------------------
        content_cases = [
            ("virtual.txt", "virtual"),
            ("shadowed.txt", "shadow"),
            ("docs/readme.txt", "docs_readme"),
            ("alias/readme.txt", "docs_readme"),
        ]
        for relative, key in content_cases:
            try:
                data = read_file(os.path.join(mnt, relative))
                check(
                    f"{relative} returns byte-exact Fixture.{key} bytes",
                    data == consts[key],
                    f"observed={data!r} expected={consts[key]!r}",
                )
            except OSError as exc:
                fail(f"{relative} readable", f"read failed: {exc}")

        # --- per-scope metadata ------------------------------------------------------
        uid = os.getuid()
        gid = os.getgid()
        expected_metadata_entries = {
            "directory": "docs",
            "generated-for": f"uid={uid},gid={gid}",
            "metadata-version": str(consts["default_version"]),
        }
        try:
            docs_meta = read_file(os.path.join(mnt, "docs", ".metadata.json"))
            alias_meta = read_file(os.path.join(mnt, "alias", ".metadata.json"))
            check(
                "docs and alias .metadata.json bytes are equal",
                docs_meta == alias_meta,
                f"docs={docs_meta!r} alias={alias_meta!r}",
            )
            for label, raw in (("docs", docs_meta), ("alias", alias_meta)):
                try:
                    doc = json.loads(raw.decode("utf-8"))
                    struct_ok = isinstance(doc, dict) and set(doc.keys()) == {
                        "version",
                        "entries",
                    }
                    version_ok = (
                        struct_ok
                        and isinstance(doc["version"], int)
                        and not isinstance(doc["version"], bool)
                        and doc["version"] == consts["default_version"]
                    )
                    entries = doc.get("entries") if struct_ok else None
                    pairs_ok = isinstance(entries, list) and all(
                        isinstance(pair, list)
                        and len(pair) == 2
                        and isinstance(pair[0], str)
                        and isinstance(pair[1], str)
                        for pair in entries
                    )
                    pairs_dict = dict(entries) if pairs_ok else {}
                    check(
                        f"{label} .metadata.json structured metadata bindings",
                        version_ok
                        and pairs_ok
                        and pairs_dict == expected_metadata_entries,
                        f"json={doc!r} expected_version={consts['default_version']} expected_entries={expected_metadata_entries}",
                    )
                except (ValueError, UnicodeDecodeError) as exc:
                    fail(
                        f"{label} .metadata.json structured metadata bindings",
                        f"invalid JSON: {exc}; raw={raw!r}",
                    )
        except OSError as exc:
            fail("docs/alias .metadata.json readable", f"read failed: {exc}")

        # --- control channel ---------------------------------------------------------
        def write_control(line):
            with open(control, "w", encoding="utf-8") as handle:
                handle.write(line + "\n")

        def trigger_control_lookup(seq):
            path = os.path.join(mnt, f".control-apply-{seq}")
            try:
                os.stat(path)
                return None
            except OSError as exc:
                return exc.errno

        def wait_control(seq):
            prefix = f"CONTROL seq={seq} "
            for _ in range(400):
                matching = [
                    line for line in read_report() if line.startswith(prefix)
                ]
                if matching:
                    return matching
                if proc.poll() is not None:
                    return [
                        line for line in read_report() if line.startswith(prefix)
                    ]
                time.sleep(0.02)
            return [
                line for line in read_report() if line.startswith(prefix)
            ]

        write_control("policy-deny docs/readme.txt perm")
        lookup_errno = trigger_control_lookup(1)
        check(
            "control lookup .control-apply-1 yields ENOENT",
            lookup_errno == errno.ENOENT,
            f"observed errno={lookup_errno}",
        )
        control1 = wait_control(1)
        check(
            "CONTROL seq=1 status=ok detail=policy-deny",
            control1 == ["CONTROL seq=1 status=ok detail=policy-deny"],
            f"observed={control1!r}",
        )
        try:
            with open(os.path.join(mnt, "docs", "readme.txt"), "rb") as handle:
                denied_data = handle.read()
            fail(
                "denied docs/readme.txt open fails EPERM",
                f"open/read succeeded with {len(denied_data)} bytes",
            )
        except OSError as exc:
            check(
                "denied docs/readme.txt open fails EPERM",
                exc.errno == errno.EPERM,
                f"errno={exc.errno} ({exc.strerror})",
            )

        write_control("policy-mode docs/readme.txt")
        lookup_errno2 = trigger_control_lookup(2)
        check(
            "control lookup .control-apply-2 yields ENOENT",
            lookup_errno2 == errno.ENOENT,
            f"observed errno={lookup_errno2}",
        )
        control2 = wait_control(2)
        check(
            "CONTROL seq=2 status=ok detail=policy-mode",
            control2 == ["CONTROL seq=2 status=ok detail=policy-mode"],
            f"observed={control2!r}",
        )
        try:
            restored = read_file(os.path.join(mnt, "docs", "readme.txt"))
            check(
                "restored docs/readme.txt open/read returns Fixture.docsReadmeBytes",
                restored == consts["docs_readme"],
                f"observed={restored!r} expected={consts['docs_readme']!r}",
            )
        except OSError as exc:
            fail(
                "restored docs/readme.txt open/read returns Fixture.docsReadmeBytes",
                f"open/read failed: {exc}",
            )

        # --- no-fallback backing refusal --------------------------------------------
        backing_path = os.path.join(mnt, "backing.bin")
        try:
            with open(backing_path, "rb") as handle:
                backing_data = handle.read()
            fail(
                "backing.bin open/read refused with EPERM, not backing data",
                f"no error; read {len(backing_data)} bytes",
            )
        except OSError as exc:
            check(
                "backing.bin open/read refused with EPERM, not backing data",
                exc.errno == errno.EPERM,
                f"errno={exc.errno} ({exc.strerror})",
            )

        exit_rc = None
        for _ in range(600):
            exit_rc = proc.poll()
            if exit_rc is not None:
                break
            time.sleep(0.05)
        if exit_rc is None:
            fail(
                "server exits nonzero after BLOCKED within watchdog",
                "server still running after watchdog window",
            )
        else:
            check(
                "server exits nonzero after BLOCKED",
                exit_rc != 0,
                f"exit={exit_rc}",
            )

        report_lines = read_report()
        expected_blocked = (
            "BLOCKED phase=backing-open errno=1 detail=registering backing file for logical "
            f"id 1 failed: errno 1 mountTool=fusermount3 protocol={ready.get('protocol')} "
            f"mountpoint={mnt}"
        )
        blocked_lines = [
            line for line in report_lines if line.startswith("BLOCKED ")
        ]
        check(
            "exactly one BLOCKED backing-open line with exact bound fields",
            blocked_lines == [expected_blocked],
            f"observed={blocked_lines!r} expected={[expected_blocked]!r}",
        )
        bad_claims = [
            line
            for line in report_lines
            if line.startswith(("READY ", "CONTROL ")) and "backing" in line
        ]
        check(
            "READY/CONTROL lines do not report backing success",
            bad_claims == [],
            f"observed={bad_claims!r}",
        )

        # --- DONE and STATS ----------------------------------------------------------
        done_lines = [line for line in report_lines if line.startswith("DONE ")]
        check(
            "exactly one DONE line present",
            len(done_lines) == 1,
            f"observed={done_lines!r}",
        )
        if len(done_lines) == 1:
            done = parse_kv_line(done_lines[0], "DONE")
            if done is None:
                fail("DONE line parsed as structured key=value fields", repr(done_lines[0]))
            else:
                expected_done_keys = {
                    "pid",
                    "status",
                    "cleanUnmount",
                    "mountTool",
                    "mountToolVersion",
                    "protocol",
                    "mountpoint",
                }
                check(
                    "DONE line exact field set",
                    set(done.keys()) == expected_done_keys,
                    f"observed={sorted(done.keys())}",
                )
                check(
                    "DONE.status is error",
                    done.get("status") == "error",
                    f"observed={done.get('status')!r}",
                )
                check(
                    "DONE.cleanUnmount is ok",
                    done.get("cleanUnmount") == "ok",
                    f"observed={done.get('cleanUnmount')!r}",
                )
                check(
                    "DONE.mountTool equals READY.mountTool",
                    done.get("mountTool") == ready.get("mountTool"),
                    f"DONE={done.get('mountTool')!r} READY={ready.get('mountTool')!r}",
                )
                check(
                    "DONE.mountToolVersion equals READY.mountToolVersion",
                    done.get("mountToolVersion") == ready.get("mountToolVersion"),
                    f"DONE={done.get('mountToolVersion')!r} READY={ready.get('mountToolVersion')!r}",
                )
                check(
                    "DONE.protocol equals READY.protocol",
                    done.get("protocol") == ready.get("protocol"),
                    f"DONE={done.get('protocol')!r} READY={ready.get('protocol')!r}",
                )
                check(
                    "DONE.mountpoint equals READY.mountpoint",
                    done.get("mountpoint") == mnt,
                    f"DONE={done.get('mountpoint')!r} READY={ready.get('mountpoint')!r}",
                )
                check(
                    "DONE.pid equals READY.pid",
                    done.get("pid") == ready.get("pid"),
                    f"DONE={done.get('pid')!r} READY={ready.get('pid')!r}",
                )
        check(
            "no DONE status=ok line present",
            not any(
                line.startswith("DONE ") and "status=ok" in line.split(" ")
                for line in report_lines
            ),
            f"observed={done_lines!r}",
        )

        stats_lines = [line for line in report_lines if line.startswith("STATS ")]
        check(
            "exactly one STATS line present",
            len(stats_lines) == 1,
            f"observed={stats_lines!r}",
        )
        if len(stats_lines) == 1:
            stats = parse_kv_line(stats_lines[0], "STATS")
            if stats is None:
                fail("STATS line parsed as structured key=value fields", repr(stats_lines[0]))
            else:
                required_exact = {
                    "opensBacking": 0,
                    "registerFailures": 1,
                    "kernelOpens": 0,
                    "kernelCloses": 0,
                    "closeFailures": 0,
                    "activeEntries": 0,
                    "activeHandles": 0,
                    "readsBacking": 0,
                    "controlApplied": 2,
                    "scopes": 1,
                    "scopesNegotiated": 1,
                    "adapterRegisterFailures": 1,
                    "fetchFailures": 0,
                }
                required_lower = {
                    "fetches": 1,
                    "opensVirtual": 4,
                    "readsVirtual": 4,
                    "metadataRequests": 1,
                }
                numeric_keys = set(required_exact) | set(required_lower)
                malformed = {
                    key: stats.get(key, "<missing>")
                    for key in sorted(numeric_keys)
                    if re.fullmatch(r"\d+", stats.get(key, "")) is None
                }
                check(
                    "STATS required fields present and numeric",
                    malformed == {},
                    f"malformed={malformed} observed={stats!r}",
                )
                if malformed == {}:
                    values = {key: int(stats[key]) for key in numeric_keys}
                    mismatches = {
                        key: {"observed": values[key], "expected": expected}
                        for key, expected in required_exact.items()
                        if values[key] != expected
                    }
                    check(
                        "STATS exact safety and control counters",
                        mismatches == {},
                        f"mismatches={mismatches}",
                    )
                    below = {
                        key: {"observed": values[key], "minimum": minimum}
                        for key, minimum in required_lower.items()
                        if values[key] < minimum
                    }
                    observed_lower = ", ".join(
                        f"{key}={values[key]}" for key in sorted(required_lower)
                    )
                    check(
                        "STATS virtual, fetch, and metadata traffic lower bounds",
                        below == {},
                        f"below={below} observed={{{observed_lower}}}",
                    )

        cache_file = os.path.join(
            cache, "users", str(uid), str(gid), "backing.bin"
        )
        cache_exists = os.path.isfile(cache_file)
        cache_size = os.path.getsize(cache_file) if cache_exists else None
        check(
            "per-scope cache file users/<uid>/<gid>/backing.bin has Fixture.backingLargeSize",
            cache_exists and cache_size == consts["backing_large_size"],
            f"path={cache_file} exists={cache_exists} size={cache_size} expected={consts['backing_large_size']}",
        )

        listed = mountinfo_has(mnt)
        check(
            "mountpoint absent from /proc/self/mountinfo after exit",
            listed == "",
            f"observed={listed!r}",
        )
    finally:
        try:
            cleanup_and_check(proc, mnt)
        except Exception as exc:
            fail(
                "cleanup leaves no server process or mounted path",
                f"cleanup exception: {exc}",
            )
        if log_handle is not None:
            try:
                log_handle.close()
            except OSError:
                pass


def main():
    try:
        run_checks()
    except Exception as exc:
        import traceback

        fail("unexpected failure", f"{type(exc).__name__}: {exc}")
        traceback.print_exc(file=sys.stderr)
    total = passed + failed
    print(f"p7s1b mounted composition: {passed} passed, {failed} failed, {total} total")
    return 0 if failed == 0 else 1


sys.exit(main())
PY
rc=$?
exit "$rc"
