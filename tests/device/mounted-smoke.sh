#!/usr/bin/env bash
# Driven by tests/device/run.sh (or directly from the worktree root inside the flake dev shell).
#
# Runs the mounted smoke over the `Fuse.Mem` provider: starts the
# `leanin-fuse-mounted-smoke` server for a temporary mountpoint, waits for its machine-readable
# READY report (mount tool and negotiated FUSE protocol version), performs `ls`, `cat`,
# concurrent readers, extended-operation checks (`tests/device/extended_client.py`), and a
# read-only write refusal against the mount, stops the server, checks the server's STATS opcode
# counts, the clean-unmount report, and that the mountpoint is no longer mounted, and unmounts on
# every exit path. With `--writable` the server mounts writable through `Shim.mountWritable`, the
# READY line carries `mode=writable`, and the client checks exercise create, overwrite, append,
# truncate, fsync, mkdir, rename, remove, rmdir, extended operations, and concurrent writers with
# exact byte checks instead of the read-only refusal. The extended-operation checks require a
# host `python3` and fail explicitly when it is absent. When the caller lacks CAP_SYS_ADMIN and is
# not root, the whole mount + clients + server run is re-executed inside `unshare -Urm`; a mount
# or userns failure is reported with its exact blocker and exits nonzero.
set -u

mode="read-only"
case $# in
  0) ;;
  1)
    if [ "$1" = "--writable" ]; then
      mode="writable"
    else
      echo "usage: mounted-smoke.sh [--writable]" >&2
      exit 2
    fi
    ;;
  *)
    echo "usage: mounted-smoke.sh [--writable]" >&2
    exit 2
    ;;
esac

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../.." && pwd)}"

if ! command -v python3 >/dev/null 2>&1; then
  echo "FAIL mounted smoke: python3 is required for extended operation checks" >&2
  exit 1
fi

if [ "${LEANIN_FUSE_SMOKE_IN_USERNS:-0}" != "1" ]; then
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
      echo "FAIL mounted smoke: no CAP_SYS_ADMIN/root and unshare is unavailable" >&2
      exit 1
    fi
    exec unshare -Urm -- env LEANIN_FUSE_SMOKE_IN_USERNS=1 \
      LEANIN_FUSE_WORKTREE="$root" bash "$script_dir/mounted-smoke.sh" "$@"
  fi
fi

tmp=""
mnt=""
report=""
log=""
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

fail() {
  echo "FAIL mounted smoke: $*" >&2
  exit 1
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-mounted-smoke.XXXXXX")" || fail "mktemp failed"
mnt="$tmp/mnt"
mkdir "$mnt" || fail "cannot create mountpoint $mnt"
report="$tmp/report"
log="$tmp/server.log"

printf 'hello from leanin-fuse mounted smoke\n' > "$tmp/expected.hello"
printf '42\n' > "$tmp/expected.answer"
printf 'nested value\n' > "$tmp/expected.nested"

server_args=("$mnt" "$report")
if [ "$mode" = "writable" ]; then
  server_args+=("writable")
fi

(
  cd "$root/packages/leanin-fuse-device" || exit 1
  lake exe leanin-fuse-mounted-smoke "${server_args[@]}"
) > "$log" 2>&1 &
server_proc_pid=$!

ready=0
for _ in $(seq 1 600); do
  if [ -f "$report" ] && grep -q '^READY ' "$report"; then
    ready=1
    break
  fi
  if ! kill -0 "$server_proc_pid" 2>/dev/null; then
    break
  fi
  sleep 0.05
done

if [ "$ready" -ne 1 ]; then
  wait "$server_proc_pid" 2>/dev/null
  server_rc=$?
  server_proc_pid=""
  echo "FAIL mounted smoke: server did not report READY (exit $server_rc)" >&2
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
reported_mountpoint="$(field mountpoint "$ready_line")"

[ "$mount_tool" = "fusermount3" ] || fail "unexpected mount tool '$mount_tool' (expected fusermount3)"
[[ "$mount_tool_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)*$ ]] || fail "mountToolVersion '$mount_tool_version' is not dotted-numeric"
[[ "$protocol" =~ ^[0-9]+\.[0-9]+$ ]] || fail "protocol '$protocol' is not major.minor"
[ "${protocol%%.*}" = "7" ] || fail "unexpected negotiated FUSE protocol major '$protocol'"
[ "$reported_mountpoint" = "$mnt" ] || fail "reported mountpoint '$reported_mountpoint' != '$mnt'"
[[ "$server_pid" =~ ^[0-9]+$ ]] || fail "reported server pid '$server_pid' is not numeric"

ready_mode="$(field mode "$ready_line")"
if [ "$mode" = "writable" ]; then
  [ "$ready_mode" = "writable" ] || fail "writable READY mode '$ready_mode' != 'writable'"
  echo "mounted smoke: mode=writable mountTool=$mount_tool mountToolVersion=$mount_tool_version protocol=$protocol mountpoint=$mnt"
else
  [ -z "$ready_mode" ] || fail "read-only READY unexpectedly reported mode '$ready_mode'"
  echo "mounted smoke: mountTool=$mount_tool mountToolVersion=$mount_tool_version protocol=$protocol mountpoint=$mnt"
fi

# Directory listing: direct children sorted, dotfiles hidden by ls.
ls_out="$(LC_ALL=C ls -1 "$mnt" | LC_ALL=C sort)" || fail "ls of mountpoint failed"
if [ "$mode" = "writable" ]; then
  expected_ls=$'answer.txt\nhello.txt\nsub\nwrite.txt'
else
  expected_ls=$'answer.txt\nhello.txt\nlink-to-hello\nsub\nxattr.txt'
fi
[ "$ls_out" = "$expected_ls" ] || fail "ls listing mismatch: observed $(printf '%q' "$ls_out"), expected $(printf '%q' "$expected_ls")"

sub_ls="$(LC_ALL=C ls -1 "$mnt/sub" | LC_ALL=C sort)" || fail "ls of nested directory failed"
[ "$sub_ls" = "nested.txt" ] || fail "nested listing mismatch: observed $(printf '%q' "$sub_ls")"

# Sequential reads with exact byte comparison.
check_cat() {
  local rel="$1"
  local expected="$2"
  local actual="$tmp/actual.$(printf '%s' "$rel" | tr '/' '_')"
  cat "$mnt/$rel" > "$actual" || fail "cat $rel failed"
  cmp -s "$expected" "$actual" || fail "cat $rel bytes differ from expected content"
}
check_cat "hello.txt" "$tmp/expected.hello"
check_cat "answer.txt" "$tmp/expected.answer"
check_cat "sub/nested.txt" "$tmp/expected.nested"

# Concurrent readers: several simultaneous cat processes over the mounted files.
reader_pids=()
reader_expected=()
reader_output=()
for i in $(seq 1 12); do
  case $((i % 3)) in
    0) rel="hello.txt"; exp="$tmp/expected.hello" ;;
    1) rel="answer.txt"; exp="$tmp/expected.answer" ;;
    *) rel="sub/nested.txt"; exp="$tmp/expected.nested" ;;
  esac
  out="$tmp/reader.$i.out"
  ( cat "$mnt/$rel" > "$out" ) &
  reader_pids+=("$!")
  reader_expected+=("$exp")
  reader_output+=("$out")
done
for idx in "${!reader_pids[@]}"; do
  wait "${reader_pids[$idx]}" || fail "concurrent reader $((idx + 1)) exited nonzero"
  cmp -s "${reader_expected[$idx]}" "${reader_output[$idx]}" ||
    fail "concurrent reader $((idx + 1)) bytes differ from expected content"
done

if [ "$mode" = "writable" ]; then
  # Verify the initial writable tree fixture.
  printf 'initial write content\n' > "$tmp/expected.write" || fail "cannot create expected write fixture"
  cat "$mnt/write.txt" > "$tmp/actual.write" || fail "cat write.txt failed"
  cmp -s "$tmp/expected.write" "$tmp/actual.write" || fail "initial write.txt bytes differ from expected content"

  # Create a new file through shell redirection and verify exact bytes.
  printf 'created via redirect\n' > "$mnt/created.txt" || fail "create created.txt failed"
  printf 'created via redirect\n' > "$tmp/expected.created"
  cat "$mnt/created.txt" > "$tmp/actual.created" || fail "cat created.txt failed"
  cmp -s "$tmp/expected.created" "$tmp/actual.created" || fail "created.txt bytes differ from expected content"

  # Overwrite an existing writable file through truncating redirection.
  printf 'overwritten content\n' > "$mnt/write.txt" || fail "overwrite write.txt failed"
  printf 'overwritten content\n' > "$tmp/expected.overwritten"
  cat "$mnt/write.txt" > "$tmp/actual.write" || fail "cat overwritten write.txt failed"
  cmp -s "$tmp/expected.overwritten" "$tmp/actual.write" || fail "overwritten write.txt bytes differ from expected content"

  # Append to the existing file and verify the exact concatenation.
  printf ' plus append\n' >> "$mnt/write.txt" || fail "append to write.txt failed"
  printf 'overwritten content\n plus append\n' > "$tmp/expected.appended"
  cat "$mnt/write.txt" > "$tmp/actual.write" || fail "cat appended write.txt failed"
  cmp -s "$tmp/expected.appended" "$tmp/actual.write" || fail "appended write.txt bytes differ from expected content"

  # Truncate and verify both the exact prefix bytes and the stat size.
  truncate -s 4 "$mnt/write.txt" || fail "truncate write.txt failed"
  printf 'over' > "$tmp/expected.truncated"
  cat "$mnt/write.txt" > "$tmp/actual.write" || fail "cat truncated write.txt failed"
  cmp -s "$tmp/expected.truncated" "$tmp/actual.write" || fail "truncated write.txt bytes differ from expected prefix"
  trunc_size="$(stat -c %s "$mnt/write.txt")" || fail "stat write.txt failed"
  [ "$trunc_size" = "4" ] || fail "truncated write.txt size '$trunc_size' != 4"

  # fsync a 4096-byte zero write and verify exact size and bytes.
  dd if=/dev/zero of="$tmp/expected.zeros" bs=4096 count=1 status=none || fail "cannot create expected zeros fixture"
  dd if=/dev/zero of="$mnt/fsync.bin" bs=4096 count=1 conv=fsync status=none || fail "fsync write failed"
  cat "$mnt/fsync.bin" > "$tmp/actual.zeros" || fail "cat fsync.bin failed"
  cmp -s "$tmp/expected.zeros" "$tmp/actual.zeros" || fail "fsync.bin bytes differ from expected zeros"
  fsync_size="$(stat -c %s "$mnt/fsync.bin")" || fail "stat fsync.bin failed"
  [ "$fsync_size" = "4096" ] || fail "fsync.bin size '$fsync_size' != 4096"

  # mkdir, create a file inside it, rename it, verify absence/exact bytes, remove and rmdir.
  mkdir "$mnt/newdir" || fail "mkdir newdir failed"
  printf 'move me\n' > "$mnt/newdir/move.txt" || fail "create newdir/move.txt failed"
  printf 'move me\n' > "$tmp/expected.move"
  cat "$mnt/newdir/move.txt" > "$tmp/actual.move" || fail "cat newdir/move.txt failed"
  cmp -s "$tmp/expected.move" "$tmp/actual.move" || fail "newdir/move.txt bytes differ from expected content"
  mv "$mnt/newdir/move.txt" "$mnt/newdir/moved.txt" || fail "mv newdir/move.txt failed"
  if [ -e "$mnt/newdir/move.txt" ]; then
    fail "renamed source newdir/move.txt still exists"
  fi
  cat "$mnt/newdir/moved.txt" > "$tmp/actual.move" || fail "cat newdir/moved.txt failed"
  cmp -s "$tmp/expected.move" "$tmp/actual.move" || fail "newdir/moved.txt bytes differ from expected content"
  rm "$mnt/newdir/moved.txt" || fail "rm newdir/moved.txt failed"
  if [ -e "$mnt/newdir/moved.txt" ]; then
    fail "removed file newdir/moved.txt still exists"
  fi
  rmdir "$mnt/newdir" || fail "rmdir newdir failed"
  if [ -e "$mnt/newdir" ]; then
    fail "removed directory newdir still exists"
  fi

  # Extended operations on the writable mount; the client removes every ext-* entry it creates.
  python3 "$script_dir/extended_client.py" writable "$mnt" "$tmp" ||
    fail "extended writable client failed"

  # Concurrent writers: simultaneous shell redirections to distinct files, each exactly checked.
  writer_pids=()
  for i in $(seq 1 8); do
    printf 'concurrent writer %s\n' "$i" > "$tmp/expected.conc.$i"
    ( printf 'concurrent writer %s\n' "$i" > "$mnt/conc.$i" ) &
    writer_pids+=("$!")
  done
  for idx in "${!writer_pids[@]}"; do
    wait "${writer_pids[$idx]}" || fail "concurrent writer $((idx + 1)) exited nonzero"
  done
  for i in $(seq 1 8); do
    cat "$mnt/conc.$i" > "$tmp/actual.conc.$i" || fail "cat conc.$i failed"
    cmp -s "$tmp/expected.conc.$i" "$tmp/actual.conc.$i" ||
      fail "concurrent writer $i bytes differ from expected content"
  done

  expected_writable_ls="$(
    {
      printf '%s\n' answer.txt created.txt fsync.bin hello.txt sub write.txt
      for i in $(seq 1 8); do printf 'conc.%s\n' "$i"; done
    } | LC_ALL=C sort
  )"
  writable_ls="$(LC_ALL=C ls -1 "$mnt" | LC_ALL=C sort)" || fail "ls of writable mountpoint failed"
  [ "$writable_ls" = "$expected_writable_ls" ] ||
    fail "writable ls listing mismatch: observed $(printf '%q' "$writable_ls"), expected $(printf '%q' "$expected_writable_ls")"
else
  # Extended read-only operations and mutation refusals.
  python3 "$script_dir/extended_client.py" read-only "$mnt" "$tmp" ||
    fail "extended read-only client failed"

  # The mount is read-only: opening a file for writing must fail and the content stay unchanged.
  if (printf 'x' > "$mnt/hello.txt") 2>/dev/null; then
    fail "write to read-only mount unexpectedly succeeded"
  fi
  check_cat "hello.txt" "$tmp/expected.hello"
fi

if [ -n "$server_pid" ]; then
  kill -TERM "$server_pid" 2>/dev/null || true
fi
server_rc=0
wait "$server_proc_pid" || server_rc=$?
server_proc_pid=""
[ "$server_rc" -eq 0 ] || {
  echo "--- server log ---" >&2
  cat "$log" >&2 || true
  echo "--- report ---" >&2
  cat "$report" >&2 || true
  fail "server exited $server_rc after stop signal"
}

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
[ "$done_status" = "ok" ] || {
  cat "$report" >&2 || true
  fail "server reported DONE status '$done_status'"
}
[ "$clean_unmount" = "ok" ] || fail "server reported cleanUnmount '$clean_unmount'"
[ "$done_mount_tool" = "fusermount3" ] || fail "DONE reported mountTool '$done_mount_tool'"
[ "$done_protocol" = "$protocol" ] || fail "DONE protocol '$done_protocol' != READY protocol '$protocol'"

stats_line="$(grep -m1 '^STATS ' "$report" || true)"
[ -n "$stats_line" ] || {
  echo "--- report ---" >&2
  cat "$report" >&2 || true
  fail "server did not report a STATS line"
}
stats_keys="readdirplus readlink getxattr listxattr statx lseek fsyncdir symlink link mknod setxattr removexattr fallocate copy_file_range"
for key in $stats_keys; do
  value="$(field "$key" "$stats_line")"
  [[ "$value" =~ ^[0-9]+$ ]] ||
    fail "STATS $key missing or non-numeric: '$value'"
done
required_stats="readdirplus readlink getxattr listxattr statx lseek fsyncdir"
if [ "$mode" = "writable" ]; then
  required_stats="$required_stats symlink link mknod setxattr removexattr fallocate copy_file_range"
fi
for key in $required_stats; do
  value="$(field "$key" "$stats_line")"
  [ "$value" -gt 0 ] || {
    echo "STATS line: $stats_line" >&2
    fail "STATS $key is zero"
  }
done

if is_mounted "$mnt"; then
  fail "mountpoint $mnt is still mounted after server exit"
fi

if [ "$mode" = "writable" ]; then
  echo "ok mounted writable smoke: mountTool=$mount_tool mountToolVersion=$mount_tool_version protocol=$protocol cleanUnmount=ok"
else
  echo "ok mounted smoke: mountTool=$mount_tool mountToolVersion=$mount_tool_version protocol=$protocol cleanUnmount=ok"
fi
exit 0
