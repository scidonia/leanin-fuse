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
# report and exits nonzero without claiming mounted success. With `--writable` the server mounts
# writable, the READY line carries `mode=writable`, and the checks first exercise userspace
# virtual writes (overwrite, append, truncate, fsync, mkdir/create/rename/remove/rmdir) and then
# a non-truncating kernel-passthrough write to `backing.txt`, verifying the host backing bytes,
# STATS writable counters, and clean unmount.
set -u

mode="read-only"
case $# in
  0) ;;
  1)
    if [ "$1" = "--writable" ]; then
      mode="writable"
    else
      echo "usage: mounted-passthrough.sh [--writable]" >&2
      exit 2
    fi
    ;;
  *)
    echo "usage: mounted-passthrough.sh [--writable]" >&2
    exit 2
    ;;
esac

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

server_args=("$mnt" "$backing" "$report")
if [ "$mode" = "writable" ]; then
  server_args+=("writable")
fi

(
  cd "$root/packages/leanin-fuse-device" || exit 1
  lake exe leanin-fuse-mounted-passthrough "${server_args[@]}"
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
ready_mode="$(field mode "$ready_line")"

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

if [ "$mode" = "writable" ]; then
  [ "$ready_mode" = "writable" ] || fail "writable READY mode '$ready_mode' != 'writable'"
  echo "mounted passthrough: mode=writable mountTool=$mount_tool mountToolVersion=$mount_tool_version protocol=$protocol flags2=$flags2_value maxStackDepth=$max_stack_depth mountpoint=$mnt"
else
  [ -z "$ready_mode" ] || fail "read-only READY unexpectedly reported mode '$ready_mode'"
  echo "mounted passthrough: mountTool=$mount_tool mountToolVersion=$mount_tool_version protocol=$protocol flags2=$flags2_value maxStackDepth=$max_stack_depth mountpoint=$mnt"
fi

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
if [ "$mode" != "writable" ]; then
  check_cat "backing.txt" "$backing"
fi

if [ "$mode" = "writable" ]; then
  # First verify the virtual userspace path: overwrite, append, truncate, fsync, and namespace
  # mutations, each with exact bytes and listings.
  printf 'virtual overwrite\n' > "$mnt/virtual.txt" ||
    fail_or_blocked "overwrite of virtual.txt failed"
  printf 'virtual overwrite\n' > "$tmp/expected.virtual"
  cat "$mnt/virtual.txt" > "$tmp/actual.virtual" || fail_or_blocked "cat overwritten virtual.txt failed"
  cmp -s "$tmp/expected.virtual" "$tmp/actual.virtual" ||
    fail_or_blocked "overwritten virtual.txt bytes differ from expected content"

  printf 'appended virtual line\n' >> "$mnt/virtual.txt" ||
    fail_or_blocked "append to virtual.txt failed"
  printf 'virtual overwrite\nappended virtual line\n' > "$tmp/expected.virtual"
  cat "$mnt/virtual.txt" > "$tmp/actual.virtual" || fail_or_blocked "cat appended virtual.txt failed"
  cmp -s "$tmp/expected.virtual" "$tmp/actual.virtual" ||
    fail_or_blocked "appended virtual.txt bytes differ from expected content"

  truncate -s 8 "$mnt/virtual.txt" || fail_or_blocked "truncate virtual.txt failed"
  printf 'virtual ' > "$tmp/expected.virtual"
  cat "$mnt/virtual.txt" > "$tmp/actual.virtual" || fail_or_blocked "cat truncated virtual.txt failed"
  cmp -s "$tmp/expected.virtual" "$tmp/actual.virtual" ||
    fail_or_blocked "truncated virtual.txt bytes differ from expected content"
  virtual_trunc_size="$(stat -c %s "$mnt/virtual.txt")" ||
    fail_or_blocked "stat truncated virtual.txt failed"
  [ "$virtual_trunc_size" = "8" ] ||
    fail_or_blocked "truncated virtual.txt size $virtual_trunc_size != 8"

  dd if=/dev/zero of="$tmp/expected.zeros" bs=4096 count=1 status=none ||
    fail "cannot create expected zeros fixture"
  dd if=/dev/zero of="$mnt/fsync.bin" bs=4096 count=1 conv=fsync status=none ||
    fail_or_blocked "fsync write failed"
  cat "$mnt/fsync.bin" > "$tmp/actual.zeros" || fail_or_blocked "cat fsync.bin failed"
  cmp -s "$tmp/expected.zeros" "$tmp/actual.zeros" ||
    fail_or_blocked "fsync.bin bytes differ from expected zeros"
  fsync_size="$(stat -c %s "$mnt/fsync.bin")" || fail_or_blocked "stat fsync.bin failed"
  [ "$fsync_size" = "4096" ] || fail_or_blocked "fsync.bin size $fsync_size != 4096"

  mkdir "$mnt/newdir" || fail_or_blocked "mkdir newdir failed"
  printf 'move me\n' > "$mnt/newdir/move.txt" ||
    fail_or_blocked "create newdir/move.txt failed"
  printf 'move me\n' > "$tmp/expected.move"
  cat "$mnt/newdir/move.txt" > "$tmp/actual.move" ||
    fail_or_blocked "cat newdir/move.txt failed"
  cmp -s "$tmp/expected.move" "$tmp/actual.move" ||
    fail_or_blocked "newdir/move.txt bytes differ from expected content"
  mv "$mnt/newdir/move.txt" "$mnt/newdir/moved.txt" ||
    fail_or_blocked "mv newdir/move.txt failed"
  if [ -e "$mnt/newdir/move.txt" ]; then
    fail "renamed source newdir/move.txt still exists"
  fi
  cat "$mnt/newdir/moved.txt" > "$tmp/actual.move" ||
    fail_or_blocked "cat newdir/moved.txt failed"
  cmp -s "$tmp/expected.move" "$tmp/actual.move" ||
    fail_or_blocked "newdir/moved.txt bytes differ from expected content"
  rm "$mnt/newdir/moved.txt" || fail_or_blocked "rm newdir/moved.txt failed"
  if [ -e "$mnt/newdir/moved.txt" ]; then
    fail "removed file newdir/moved.txt still exists"
  fi
  rmdir "$mnt/newdir" || fail_or_blocked "rmdir newdir failed"
  if [ -e "$mnt/newdir" ]; then
    fail "removed directory newdir still exists"
  fi

  expected_writable_ls=$'backing.txt\nfsync.bin\nsub\nvirtual.txt'
  writable_ls="$(LC_ALL=C ls -1 "$mnt" | LC_ALL=C sort)" ||
    fail_or_blocked "ls of writable mountpoint failed"
  [ "$writable_ls" = "$expected_writable_ls" ] ||
    fail_or_blocked "writable ls listing mismatch: observed $(printf '%q' "$writable_ls"), expected $(printf '%q' "$expected_writable_ls")"
  writable_sub_ls="$(LC_ALL=C ls -1 "$mnt/sub" | LC_ALL=C sort)" ||
    fail_or_blocked "ls of writable sub directory failed"
  [ -z "$writable_sub_ls" ] ||
    fail_or_blocked "writable sub listing mismatch: observed $(printf '%q' "$writable_sub_ls"), expected empty"

  echo "ok mounted passthrough writable: virtual userspace path mountpoint=$mnt"

  # Then perform a kernel-passthrough backing write without truncation: patch the first bytes in
  # place with dd conv=notrunc, verify the host backing bytes changed exactly, and verify the
  # mounted file matches the host backing.
  printf 'BACKINGWRITE' > "$tmp/backing.patch"
  printf 'BACKINGWRITE' > "$tmp/expected.backing"
  dd if="$backing" bs=1 skip=12 status=none >> "$tmp/expected.backing" ||
    fail "cannot compute expected modified backing fixture"
  if ! dd if="$tmp/backing.patch" of="$mnt/backing.txt" bs=1 seek=0 conv=notrunc status=none; then
    fail_or_blocked "backing.txt write failed"
  fi
  if ! cmp -s "$tmp/expected.backing" "$backing"; then
    fail_or_blocked "host backing bytes were not modified exactly as expected"
  fi
  cat "$mnt/backing.txt" > "$tmp/actual.backing" ||
    fail_or_blocked "cat modified backing.txt failed"
  cmp -s "$tmp/expected.backing" "$tmp/actual.backing" ||
    fail_or_blocked "mounted modified backing.txt bytes differ from host backing"
else
  # The mount is read-only: opening a file for writing must fail and the content stay unchanged.
  if (printf 'x' > "$mnt/backing.txt") 2>/dev/null; then
    fail "write to read-only mount unexpectedly succeeded"
  fi
  check_cat "backing.txt" "$backing"
fi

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
if [ "$mode" = "writable" ]; then
  check_stats_at_least userspaceWrites 1
  check_stats_at_least writeRequests 1
  check_stats_at_least opensBackingWritable 1
  check_stats_equals backingWriteRefusals 0
fi

if is_mounted "$mnt"; then
  fail "mountpoint $mnt is still mounted after server exit"
fi

if [ "$mode" = "writable" ]; then
  echo "ok mounted passthrough writable: mountTool=$mount_tool protocol=$protocol"
else
  echo "ok mounted passthrough: mountTool=$mount_tool protocol=$protocol"
fi
exit 0
