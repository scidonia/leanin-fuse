#!/usr/bin/env bash
# Driven by tests/passthrough/run.sh (or directly from the worktree root inside the flake dev
# shell).
#
# Runs the mounted mixed-tree passthrough server: starts
# `leanin-fuse-mounted-passthrough` for a temporary mountpoint and a host backing file, waits for
# its machine-readable READY report (mount tool, tool version, negotiated FUSE protocol version,
# negotiated flags2/maxStackDepth, mountpoint), checks the client-visible tree (listing, metadata,
# exact-byte virtual and backing `cat`, read-only write refusal), stops the server, checks the
# STATS and DONE reports and that the mountpoint is no longer mounted, and unmounts from the
# cleanup trap on every exit path. When the caller lacks CAP_SYS_ADMIN and is not root, the whole
# mount + clients + server run is re-executed inside `unshare -Urm`. A host that refuses
# FUSE_DEV_IOC_BACKING_OPEN reports its exact `BLOCKED phase=backing-open ...` line from the
# report and exits nonzero without claiming mounted success.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../.." && pwd)}"

if [ "${LEANIN_FUSE_PASSTHROUGH_IN_USERNS:-0}" != "1" ]; then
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
  if [ "$(id -u)" -ne 0 ] || [ "$has_cap_admin" -eq 0 ]; then
    if ! command -v unshare >/dev/null 2>&1; then
      echo "FAIL mounted passthrough: no CAP_SYS_ADMIN/root and unshare is unavailable" >&2
      exit 1
    fi
    exec unshare -Urm -- env LEANIN_FUSE_PASSTHROUGH_IN_USERNS=1 \
      LEANIN_FUSE_WORKTREE="$root" bash "$script_dir/mounted-passthrough.sh" "$@"
  fi
fi

tmp=""
mnt=""
report=""
log=""
backing=""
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
  echo "FAIL mounted passthrough: $*" >&2
  exit 1
}

fail_or_blocked() {
  local message="$1"
  local line
  line="$(find_blocked)"
  if [ -n "$line" ]; then
    printf '%s\n' "$line" >&2
    exit 1
  fi
  fail "$message"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-mounted-passthrough.XXXXXX")" || fail "mktemp failed"
mnt="$tmp/mnt"
mkdir "$mnt" || fail "cannot create mountpoint $mnt"
report="$tmp/report"
log="$tmp/server.log"
backing="$tmp/backing.host"
printf 'backing payload for kernel passthrough\n' > "$backing" || fail "cannot write backing fixture"
virtual_expected="$tmp/expected.virtual"
printf 'hello from virtual passthrough tree\n' > "$virtual_expected" || fail "cannot write virtual fixture"

(
  cd "$root/packages/leanin-fuse-device" || exit 1
  lake exe leanin-fuse-mounted-passthrough "$mnt" "$backing" "$report"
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
  exit 1
fi

if [ "$ready" -ne 1 ]; then
  wait "$server_proc_pid" 2>/dev/null
  server_rc=$?
  server_proc_pid=""
  line="$(find_blocked)"
  if [ -n "$line" ]; then
    printf '%s\n' "$line" >&2
    exit 1
  fi
  echo "FAIL mounted passthrough: server did not report READY (exit $server_rc)" >&2
  if [ -f "$log" ]; then
    echo "--- server log ---" >&2
    cat "$log" >&2
  fi
  if [ -f "$report" ]; then
    echo "--- report ---" >&2
    cat "$report" >&2
  fi
  exit 1
fi

ready_line="$(grep -m1 '^READY ' "$report")"
server_pid="$(field pid "$ready_line")"
mount_tool="$(field mountTool "$ready_line")"
mount_tool_version="$(field mountToolVersion "$ready_line")"
protocol="$(field protocol "$ready_line")"
flags2_value="$(field flags2 "$ready_line")"
max_stack_depth="$(field maxStackDepth "$ready_line")"
passthrough_state="$(field passthrough "$ready_line")"
reported_mountpoint="$(field mountpoint "$ready_line")"

[ "$mount_tool" = "fusermount3" ] || fail "unexpected mount tool '$mount_tool' (expected fusermount3)"
[[ "$mount_tool_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)*$ ]] || fail "mountToolVersion '$mount_tool_version' is not dotted-numeric"
[[ "$protocol" =~ ^[0-9]+\.[0-9]+$ ]] || fail "protocol '$protocol' is not major.minor"
[ "${protocol%%.*}" = "7" ] || fail "unexpected negotiated FUSE protocol major '$protocol'"
[[ "$flags2_value" =~ ^[0-9]+$ ]] || fail "READY flags2 '$flags2_value' is not numeric"
(( flags2_value >= 32 )) || fail "READY flags2=$flags2_value is below the FUSE_PASSTHROUGH bit (32)"
(( (flags2_value & 32) != 0 )) || fail "READY flags2=$flags2_value does not carry the FUSE_PASSTHROUGH bit (32)"
[ "$max_stack_depth" = "1" ] || fail "READY maxStackDepth '$max_stack_depth' != 1"
[ "$passthrough_state" = "negotiated" ] || fail "READY passthrough '$passthrough_state' != negotiated"
[ "$reported_mountpoint" = "$mnt" ] || fail "reported mountpoint '$reported_mountpoint' != '$mnt'"
[[ "$server_pid" =~ ^[0-9]+$ ]] || fail "reported server pid '$server_pid' is not numeric"

echo "mounted passthrough: mountTool=$mount_tool mountToolVersion=$mount_tool_version protocol=$protocol flags2=$flags2_value maxStackDepth=$max_stack_depth mountpoint=$mnt"

# Metadata operations: file and directory attributes and sizes.
if ! test -f "$mnt/backing.txt"; then
  fail_or_blocked "backing.txt is not a regular file"
fi
if ! test -f "$mnt/virtual.txt"; then
  fail_or_blocked "virtual.txt is not a regular file"
fi
if ! test -d "$mnt/sub"; then
  fail_or_blocked "sub is not a directory"
fi
backing_size_expected="$(wc -c < "$backing" | tr -d ' ')"
virtual_size_expected="$(wc -c < "$virtual_expected" | tr -d ' ')"
backing_size="$(stat -c %s "$mnt/backing.txt")" || fail_or_blocked "stat of backing.txt failed"
virtual_size="$(stat -c %s "$mnt/virtual.txt")" || fail_or_blocked "stat of virtual.txt failed"
[ "$backing_size" = "$backing_size_expected" ] ||
  fail_or_blocked "backing.txt size $backing_size != host backing size $backing_size_expected"
[ "$virtual_size" = "$virtual_size_expected" ] ||
  fail_or_blocked "virtual.txt size $virtual_size != expected virtual size $virtual_size_expected"

# Directory listing: direct children sorted, dotfiles hidden by ls.
ls_out="$(LC_ALL=C ls -1 "$mnt" | LC_ALL=C sort)" || fail_or_blocked "ls of mountpoint failed"
expected_ls=$'backing.txt\nsub\nvirtual.txt'
[ "$ls_out" = "$expected_ls" ] ||
  fail_or_blocked "ls listing mismatch: observed $(printf '%q' "$ls_out"), expected $(printf '%q' "$expected_ls")"
sub_ls="$(LC_ALL=C ls -1 "$mnt/sub" | LC_ALL=C sort)" || fail_or_blocked "ls of sub directory failed"
[ -z "$sub_ls" ] ||
  fail_or_blocked "sub listing mismatch: observed $(printf '%q' "$sub_ls"), expected empty"

check_cat() {
  local rel="$1"
  local expected="$2"
  local actual="$tmp/actual.$(printf '%s' "$rel" | tr '/' '_')"
  if ! cat "$mnt/$rel" > "$actual" 2>"$tmp/cat.err"; then
    local line
    line="$(find_blocked)"
    if [ -n "$line" ]; then
      printf '%s\n' "$line" >&2
      exit 1
    fi
    fail "cat $rel failed: $(cat "$tmp/cat.err" 2>/dev/null)"
  fi
  local line
  line="$(find_blocked)"
  if [ -n "$line" ]; then
    printf '%s\n' "$line" >&2
    exit 1
  fi
  cmp -s "$expected" "$actual" || fail "cat $rel bytes differ from expected content"
}

# Virtual reads are served in userspace from Fuse.Mem; backing reads are served by the kernel.
check_cat "virtual.txt" "$virtual_expected"
check_cat "backing.txt" "$backing"

# The mount is read-only: opening a file for writing must fail and the content stay unchanged.
if (printf 'x' > "$mnt/backing.txt") 2>/dev/null; then
  fail "write to read-only mount unexpectedly succeeded"
fi
check_cat "backing.txt" "$backing"

line="$(find_blocked)"
if [ -n "$line" ]; then
  printf '%s\n' "$line" >&2
  exit 1
fi

if [ -n "$server_pid" ]; then
  kill -TERM "$server_pid" 2>/dev/null || true
fi
server_rc=0
wait "$server_proc_pid" || server_rc=$?
server_proc_pid=""
if [ "$server_rc" -ne 0 ]; then
  line="$(find_blocked)"
  if [ -n "$line" ]; then
    printf '%s\n' "$line" >&2
    exit 1
  fi
  echo "--- server log ---" >&2
  cat "$log" >&2 || true
  echo "--- report ---" >&2
  cat "$report" >&2 || true
  fail "server exited $server_rc after stop signal"
fi

done_line="$(grep -m1 '^DONE ' "$report" || true)"
[ -n "$done_line" ] || {
  echo "--- server log ---" >&2
  cat "$log" >&2 || true
  fail "server did not report a DONE line"
}
done_status="$(field status "$done_line")"
clean_unmount="$(field cleanUnmount "$done_line")"
done_protocol="$(field protocol "$done_line")"
done_mount_tool="$(field mountTool "$done_line")"
done_tool_version="$(field mountToolVersion "$done_line")"
done_mountpoint="$(field mountpoint "$done_line")"
[ "$done_status" = "ok" ] || {
  cat "$report" >&2 || true
  fail "server reported DONE status '$done_status'"
}
[ "$clean_unmount" = "ok" ] || fail "server reported cleanUnmount '$clean_unmount'"
[ "$done_mount_tool" = "fusermount3" ] || fail "DONE reported mountTool '$done_mount_tool'"
[ "$done_tool_version" = "$mount_tool_version" ] ||
  fail "DONE mountToolVersion '$done_tool_version' != READY mountToolVersion '$mount_tool_version'"
[ "$done_protocol" = "$protocol" ] || fail "DONE protocol '$done_protocol' != READY protocol '$protocol'"
[ "$done_mountpoint" = "$mnt" ] || fail "DONE mountpoint '$done_mountpoint' != '$mnt'"

stats_line="$(grep -m1 '^STATS ' "$report" || true)"
[ -n "$stats_line" ] || {
  cat "$report" >&2 || true
  fail "server did not report a STATS line"
}

check_stats_at_least() {
  local key="$1"
  local minimum="$2"
  local value
  value="$(field "$key" "$stats_line")"
  [[ "$value" =~ ^[0-9]+$ ]] || fail "STATS $key '$value' is not numeric"
  (( value >= minimum )) || fail "STATS $key=$value is below $minimum"
}

check_stats_equals() {
  local key="$1"
  local expected="$2"
  local value
  value="$(field "$key" "$stats_line")"
  [[ "$value" =~ ^[0-9]+$ ]] || fail "STATS $key '$value' is not numeric"
  [ "$value" = "$expected" ] || fail "STATS $key=$value (expected $expected)"
}

check_stats_equals readsBacking 0
check_stats_at_least readsVirtual 1
check_stats_at_least opensBacking 1
check_stats_at_least opensVirtual 1
check_stats_at_least metadataRequests 1
check_stats_at_least releases 1
check_stats_at_least kernelOpens 1
check_stats_at_least kernelCloses 1
check_stats_equals activeEntries 0
check_stats_equals activeHandles 0
check_stats_equals registerFailures 0
check_stats_equals releaseFailures 0
check_stats_equals closeFailures 0

if is_mounted "$mnt"; then
  fail "mountpoint $mnt is still mounted after server exit"
fi

echo "ok mounted passthrough: mountTool=$mount_tool protocol=$protocol"
exit 0
