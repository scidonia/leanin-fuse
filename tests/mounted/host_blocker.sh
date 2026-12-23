#!/usr/bin/env bash
# Unprivileged-host blocker probe for the mounted cached-projection server.
#
# From the worktree root inside the flake dev shell, with the server already built:
#   nix develop "path:$PWD" -c bash tests/mounted/host_blocker.sh
#
# The probe:
# 1. when the caller is not root or lacks CAP_SYS_ADMIN, re-executes itself inside
#    `unshare -Urm` (and fails explicitly without faking a blocker if the caller is privileged
#    in the initial namespace: this script is only the unprivileged-host path);
# 2. creates temporary mountpoint, cache root, control file, and report outside the repository;
# 3. starts the built `leanin-fuse-mounted-projection` server, waits for its machine-readable
#    READY report (or a BLOCKED line; the watchdog timeout is a failure, never a skip), and parses
#    the mount tool, tool version, negotiated FUSE protocol, flags, flags2 with the
#    FUSE_PASSTHROUGH bit (32), maxStackDepth=1, passthrough=negotiated, pump=leanin-iosource, and
#    mountpoint;
# 4. triggers a backing-file open by reading `backing.bin`; the kernel refuses
#    FUSE_DEV_IOC_BACKING_OPEN without initial-namespace CAP_SYS_ADMIN with EPERM, so the server
#    must report the exact
#    `BLOCKED phase=backing-open errno=1 detail=<...> mountTool=fusermount3 protocol=<7.x> mountpoint=<mnt>`
#    line and signal stop;
# 5. stops the server if it is still running, asserts DONE status=error and cleanUnmount=ok with
#    matching mount tool/version/protocol/mountpoint, asserts no success claim (exit 0 or
#    opensBacking > 0), and asserts the mountpoint is gone from /proc/self/mountinfo;
# 6. exits 0 only when that exact blocker evidence and clean unmount are observed, printing
#    machine-readable `ok host-blocker: ...` lines. The cleanup trap unmounts and removes the
#    temporary tree on every exit path.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../.." && pwd)}"

if [ "${LEANIN_FUSE_MOUNTED_HOST_BLOCKER_IN_USERNS:-0}" != "1" ]; then
  capeff=""
  if [ -r /proc/self/status ]; then
    capeff="$(sed -n 's/^CapEff:[[:space:]]*//p' /proc/self/status | head -n1)"
  fi
  has_cap_admin=0
  if [ -n "$capeff" ]; then
    if (( (16#$capeff & 0x200000) != 0 )); then
      has_cap_admin=1
    fi
  fi
  if [ "$(id -u)" -eq 0 ] && [ "$has_cap_admin" -eq 1 ]; then
    echo "FAIL host-blocker: caller is privileged (root/CAP_SYS_ADMIN); tests/mounted/host_blocker.sh is the unprivileged-host blocker path, not a privileged passthrough runner" >&2
    exit 1
  fi
  if ! command -v unshare >/dev/null 2>&1; then
    echo "FAIL host-blocker: caller lacks root/CAP_SYS_ADMIN and unshare is unavailable" >&2
    exit 1
  fi
  exec unshare -Urm -- env LEANIN_FUSE_MOUNTED_HOST_BLOCKER_IN_USERNS=1 \
    LEANIN_FUSE_WORKTREE="$root" bash "$script_dir/host_blocker.sh" "$@"
fi

tmp=""
mnt=""
report=""
log=""
cache=""
control=""
server_pid=""
server_proc_pid=""

is_mounted() {
  local path="$1"
  local line fields
  while IFS= read -r line; do
    read -r -a fields <<< "$line"
    if [ "${fields[4]:-}" = "$path" ]; then
      return 0
    fi
  done < /proc/self/mountinfo
  return 1
}

field() {
  local key="$1"
  local line="$2"
  printf '%s\n' "$line" | tr ' ' '\n' | sed -n "s/^${key}=//p" | head -n1
}

find_blocked() {
  local line=""
  if [ -n "$report" ] && [ -f "$report" ]; then
    line="$(grep -m1 '^BLOCKED ' "$report" 2>/dev/null || true)"
  fi
  if [ -z "$line" ] && [ -n "$log" ] && [ -f "$log" ]; then
    line="$(grep -m1 '^BLOCKED ' "$log" 2>/dev/null || true)"
  fi
  printf '%s' "$line"
}

fail() {
  echo "FAIL host-blocker: $*" >&2
  exit 1
}

dump_logs() {
  if [ -n "$log" ] && [ -f "$log" ]; then
    echo "--- server log ---" >&2
    cat "$log" >&2 || true
  fi
  if [ -n "$report" ] && [ -f "$report" ]; then
    echo "--- report ---" >&2
    cat "$report" >&2 || true
  fi
}

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  local pid
  for pid in "$server_pid" "$server_proc_pid"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done
  if [ -n "$server_proc_pid" ]; then
    wait "$server_proc_pid" 2>/dev/null || true
  fi
  if [ -n "$mnt" ] && [ -d "$mnt" ]; then
    if is_mounted "$mnt"; then
      fusermount3 -u -z -- "$mnt" >/dev/null 2>&1 || true
    fi
  fi
  if [ -n "$tmp" ] && [ -d "$tmp" ]; then
    rm -rf "$tmp"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-mounted-blocker.XXXXXX")" || fail "mktemp failed"
mnt="$tmp/mnt"
cache="$tmp/cache"
control="$tmp/control"
report="$tmp/report"
log="$tmp/server.log"
mkdir "$mnt" || fail "cannot create mountpoint $mnt"
mkdir "$cache" || fail "cannot create cache root $cache"
: > "$control" || fail "cannot create control file $control"

server_bin="$root/tests/mounted/.lake/build/bin/leanin-fuse-mounted-projection"
if [ ! -x "$server_bin" ]; then
  fail "server executable is not built at $server_bin; run (cd tests/mounted && lake build leanin-fuse-mounted-projection) first"
fi

leanin_libs="$root/tests/mounted/.lake/packages/leanin/.lake/build/lib"
leanin_core_libs="$root/tests/mounted/.lake/packages/leanin/leanin-core/.lake/build/lib"
(
  cd "$root/tests/mounted" || exit 1
  LD_LIBRARY_PATH="$leanin_libs:$leanin_core_libs${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    "$server_bin" "$mnt" "$cache" "$control" "$report"
) > "$log" 2>&1 &
server_proc_pid=$!

ready=0
blocked_before_ready=0
for _ in $(seq 1 600); do
  if [ -f "$report" ] && grep -q '^READY ' "$report"; then
    ready=1
    break
  fi
  if [ -f "$report" ] && grep -q '^BLOCKED ' "$report"; then
    blocked_before_ready=1
    break
  fi
  if ! kill -0 "$server_proc_pid" 2>/dev/null; then
    break
  fi
  sleep 0.05
done

if [ "$blocked_before_ready" -eq 1 ]; then
  line="$(find_blocked)"
  printf '%s\n' "$line" >&2
  dump_logs
  fail "server reported BLOCKED before READY"
fi

if [ "$ready" -ne 1 ]; then
  dump_logs
  fail "server did not report READY (watchdog/exit failure)"
fi

ready_line="$(grep -m1 '^READY ' "$report")"
server_pid="$(field pid "$ready_line")"
mount_tool="$(field mountTool "$ready_line")"
mount_tool_version="$(field mountToolVersion "$ready_line")"
protocol="$(field protocol "$ready_line")"
flags_value="$(field flags "$ready_line")"
flags2_value="$(field flags2 "$ready_line")"
max_stack_depth="$(field maxStackDepth "$ready_line")"
passthrough_state="$(field passthrough "$ready_line")"
reported_mountpoint="$(field mountpoint "$ready_line")"
pump_state="$(field pump "$ready_line")"

[ "$mount_tool" = "fusermount3" ] || fail "unexpected mount tool '$mount_tool' (expected fusermount3)"
[[ "$mount_tool_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)*$ ]] || fail "mountToolVersion '$mount_tool_version' is not dotted-numeric"
[[ "$protocol" =~ ^[0-9]+\.[0-9]+$ ]] || fail "protocol '$protocol' is not major.minor"
[ "${protocol%%.*}" = "7" ] || fail "unexpected negotiated FUSE protocol major '$protocol'"
[[ "$flags_value" =~ ^[0-9]+$ ]] || fail "READY flags '$flags_value' is not numeric"
[[ "$flags2_value" =~ ^[0-9]+$ ]] || fail "READY flags2 '$flags2_value' is not numeric"
(( (flags2_value & 32) != 0 )) || fail "READY flags2=$flags2_value does not carry the FUSE_PASSTHROUGH bit (32)"
[ "$max_stack_depth" = "1" ] || fail "READY maxStackDepth '$max_stack_depth' != 1"
[ "$passthrough_state" = "negotiated" ] || fail "READY passthrough '$passthrough_state' != negotiated"
[ "$pump_state" = "leanin-iosource" ] || fail "READY pump '$pump_state' != leanin-iosource"
[ "$reported_mountpoint" = "$mnt" ] || fail "reported mountpoint '$reported_mountpoint' != '$mnt'"
[[ "$server_pid" =~ ^[0-9]+$ ]] || fail "reported server pid '$server_pid' is not numeric"

echo "host-blocker: mountTool=$mount_tool mountToolVersion=$mount_tool_version protocol=$protocol flags=$flags_value flags2=$flags2_value maxStackDepth=$max_stack_depth passthrough=$passthrough_state mountpoint=$mnt"

# Trigger a backing-file open. On an unprivileged host (or user namespace without
# initial-namespace CAP_SYS_ADMIN) FUSE_DEV_IOC_BACKING_OPEN returns EPERM; the open itself is
# expected to fail and the server must report the exact blocker line.
if command -v timeout >/dev/null 2>&1; then
  timeout 15 cat "$mnt/backing.bin" > "$tmp/backing.out" 2> "$tmp/backing.err" || true
else
  cat "$mnt/backing.bin" > "$tmp/backing.out" 2> "$tmp/backing.err" || true
fi

blocked_line=""
for _ in $(seq 1 600); do
  blocked_line="$(find_blocked)"
  if [ -n "$blocked_line" ]; then
    break
  fi
  if ! kill -0 "$server_proc_pid" 2>/dev/null; then
    break
  fi
  sleep 0.05
done
if [ -z "$blocked_line" ]; then
  blocked_line="$(find_blocked)"
fi
[ -n "$blocked_line" ] || {
  dump_logs
  fail "server did not report BLOCKED phase=backing-open after backing open (watchdog/exit failure)"
}

if [[ ! "$blocked_line" =~ ^BLOCKED\ phase=backing-open\ errno=1\ detail=(.+)\ mountTool=fusermount3\ protocol=([0-9]+\.[0-9]+)\ mountpoint=(.+)$ ]]; then
  fail "BLOCKED line does not have the exact expected blocker fields: $blocked_line"
fi
blocked_detail="${BASH_REMATCH[1]}"
blocked_protocol="${BASH_REMATCH[2]}"
blocked_mountpoint="${BASH_REMATCH[3]}"
[ -n "$blocked_detail" ] || fail "BLOCKED detail is empty"
[ "$blocked_protocol" = "$protocol" ] ||
  fail "BLOCKED protocol '$blocked_protocol' != READY protocol '$protocol'"
[ "$blocked_mountpoint" = "$mnt" ] ||
  fail "BLOCKED mountpoint '$blocked_mountpoint' != '$mnt'"

# Wait for the server's own stop signal path to drain and unmount; stop it if still running.
exited=0
for _ in $(seq 1 600); do
  if ! kill -0 "$server_proc_pid" 2>/dev/null; then
    exited=1
    break
  fi
  sleep 0.05
done
if [ "$exited" -ne 1 ]; then
  kill -TERM "$server_pid" 2>/dev/null || true
  for _ in $(seq 1 600); do
    if ! kill -0 "$server_proc_pid" 2>/dev/null; then
      exited=1
      break
    fi
    sleep 0.05
  done
fi
if [ "$exited" -ne 1 ]; then
  dump_logs
  fail "server did not exit after BLOCKED and TERM stop signal"
fi

server_rc=0
wait "$server_proc_pid" || server_rc=$?
server_proc_pid=""

done_line="$(grep -m1 '^DONE ' "$report" || true)"
[ -n "$done_line" ] || {
  dump_logs
  fail "server did not report a DONE line"
}
done_status="$(field status "$done_line")"
clean_unmount="$(field cleanUnmount "$done_line")"
done_mount_tool="$(field mountTool "$done_line")"
done_tool_version="$(field mountToolVersion "$done_line")"
done_protocol="$(field protocol "$done_line")"
done_mountpoint="$(field mountpoint "$done_line")"

[ "$done_status" = "error" ] || {
  dump_logs
  fail "server reported DONE status '$done_status' (expected error after BLOCKED)"
}
[ "$server_rc" -ne 0 ] || {
  dump_logs
  fail "server exited 0 after BLOCKED (success claim is not allowed)"
}
[ "$clean_unmount" = "ok" ] || fail "server reported cleanUnmount '$clean_unmount'"
[ "$done_mount_tool" = "fusermount3" ] || fail "DONE reported mountTool '$done_mount_tool'"
[ "$done_tool_version" = "$mount_tool_version" ] ||
  fail "DONE mountToolVersion '$done_tool_version' != READY mountToolVersion '$mount_tool_version'"
[ "$done_protocol" = "$protocol" ] || fail "DONE protocol '$done_protocol' != READY protocol '$protocol'"
[ "$done_mountpoint" = "$mnt" ] || fail "DONE mountpoint '$done_mountpoint' != '$mnt'"

stats_line="$(grep -m1 '^STATS ' "$report" || true)"
[ -n "$stats_line" ] || {
  dump_logs
  fail "server did not report a STATS line"
}
opens_backing="$(field opensBacking "$stats_line")"
register_failures="$(field registerFailures "$stats_line")"
kernel_opens="$(field kernelOpens "$stats_line")"
[[ "$opens_backing" =~ ^[0-9]+$ ]] || fail "STATS opensBacking '$opens_backing' is not numeric"
[[ "$register_failures" =~ ^[0-9]+$ ]] || fail "STATS registerFailures '$register_failures' is not numeric"
[[ "$kernel_opens" =~ ^[0-9]+$ ]] || fail "STATS kernelOpens '$kernel_opens' is not numeric"
[ "$opens_backing" = "0" ] || fail "STATS opensBacking=$opens_backing (no backing open may succeed after BLOCKED)"
[ "$register_failures" -ge 1 ] || fail "STATS registerFailures=$register_failures (expected at least one failed registration)"
[ "$kernel_opens" = "0" ] || fail "STATS kernelOpens=$kernel_opens (no kernel backing id may be registered after BLOCKED)"

if is_mounted "$mnt"; then
  fail "mountpoint $mnt is still mounted after server exit"
fi

echo "ok host-blocker: $blocked_line"
echo "ok host-blocker: DONE status=$done_status cleanUnmount=$clean_unmount mountTool=$done_mount_tool mountToolVersion=$done_tool_version protocol=$done_protocol mountpoint=$done_mountpoint"
echo "ok host-blocker: STATS opensBacking=$opens_backing registerFailures=$register_failures kernelOpens=$kernel_opens"
exit 0
