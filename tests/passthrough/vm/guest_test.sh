#!/usr/bin/env bash
# Guest-side runner for the privileged mounted writable passthrough VM.
#
# Copied to /tmp/p8 by the systemd service and executed as root inside the guest. All output is
# appended to /tmp/shared/guest.log; the final result is written to /tmp/shared/status as 0 only
# when every check passes, nonzero on any failure; the report and server log are copied to
# /tmp/shared before sync and poweroff. The EXIT trap guarantees cleanup, copied outputs, status,
# sync, and poweroff on every failure path.
set -u

export PATH=/run/current-system/sw/bin:/run/wrappers/bin:$PATH

shared=/tmp/shared
work=/tmp/p8
run_dir="$work/run"
shared_lib="$work/lib"
status_file="$shared/status"
log_file="$shared/guest.log"
poweroff_cmd="${P8_POWEROFF:-/run/current-system/sw/bin/systemctl}"
mnt="$run_dir/mnt"
report="$run_dir/report"
backing="$run_dir/backing.host"
server_log="$run_dir/server.log"
server_proc_pid=""
result_status=1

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

mkdir -p "$work" "$work/run" "$shared_lib" 2>/dev/null || true
: > "$log_file" 2>/dev/null || true
exec >> "$log_file" 2>&1

finish() {
  local rc=$?
  trap - EXIT INT TERM
  if [ -n "$server_proc_pid" ] && kill -0 "$server_proc_pid" 2>/dev/null; then
    kill -TERM "$server_proc_pid" 2>/dev/null || true
    wait "$server_proc_pid" 2>/dev/null || true
  fi
  if [ -d "$mnt" ] && is_mounted "$mnt"; then
    fusermount3 -u -z -- "$mnt" >/dev/null 2>&1 || true
  fi
  if [ -f "$server_log" ]; then
    cp -f "$server_log" "$shared/server.log" 2>/dev/null ||
      echo "ERROR guest_test: copying server.log failed"
  fi
  if [ -f "$report" ]; then
    cp -f "$report" "$shared/report" 2>/dev/null ||
      echo "ERROR guest_test: copying report failed"
  fi
  rm -rf "$run_dir" 2>/dev/null || true
  printf '%s\n' "$result_status" > "$status_file" 2>/dev/null ||
    echo "ERROR guest_test: cannot write $status_file"
  sync 2>/dev/null || true
  "$poweroff_cmd" poweroff -f >/dev/null 2>&1 || true
  exit "$rc"
}
trap finish EXIT
trap 'echo "ERROR guest_test: interrupted by signal"; result_status=1; exit 130' INT TERM

fail() {
  echo "ERROR guest_test: $*"
  result_status=1
  exit 1
}

rm -f "$status_file" "$shared/report" "$shared/server.log"

echo "GUEST-START $(uname -a)"
echo "GUEST-TOOLS kernel=$(uname -r) path=$PATH"

for tool in fusermount3 dd cmp stat ls truncate mkdir mv rm rmdir cat grep sed; do
  command -v "$tool" >/dev/null 2>&1 || fail "required tool $tool is not available on PATH"
done
fusermount_version="$(fusermount3 --version 2>&1 | head -n1)" || fail "fusermount3 --version failed"
echo "GUEST-TOOLS fusermount3=$fusermount_version"

[ -f /etc/kernel-config ] || fail "/etc/kernel-config is missing"
fuse_fs_line="$(grep -E '^CONFIG_FUSE_FS=(m|y)$' /etc/kernel-config 2>/dev/null || true)"
[ -n "$fuse_fs_line" ] || fail "kernel config lacks CONFIG_FUSE_FS=m or CONFIG_FUSE_FS=y"
fuse_passthrough_line="$(grep -E '^CONFIG_FUSE_PASSTHROUGH=y$' /etc/kernel-config 2>/dev/null || true)"
[ -n "$fuse_passthrough_line" ] || fail "kernel config lacks CONFIG_FUSE_PASSTHROUGH=y"
echo "GUEST-KERNEL-CONFIG $fuse_fs_line"
echo "GUEST-KERNEL-CONFIG $fuse_passthrough_line"

[ -c /dev/fuse ] || fail "/dev/fuse is not a character device"
echo "GUEST-DEVICE /dev/fuse char=1"
[ -d /sys/module/fuse ] || fail "/sys/module/fuse is missing"
grep -q '^fuse ' /proc/modules || fail "fuse is not listed in /proc/modules"
echo "GUEST-MODULE fuse loaded=1"

[ -f "$shared/leanin-fuse-mounted-passthrough" ] || fail "shared server executable is missing"
[ -d "$shared/lib" ] || fail "shared lib directory is missing"

cp -f "$shared/leanin-fuse-mounted-passthrough" "$work/leanin-fuse-mounted-passthrough" ||
  fail "copying server executable into /tmp/p8 failed"
chmod +x "$work/leanin-fuse-mounted-passthrough" || fail "chmod server executable failed"

shopt -s nullglob
lib_count=0
for lib in "$shared"/lib/*; do
  [ -f "$lib" ] || continue
  cp -f "$lib" "$shared_lib/" || fail "copying shared library $lib failed"
  lib_count=$((lib_count + 1))
done
shopt -u nullglob
[ "$lib_count" -ge 1 ] || fail "no shared libraries were staged in $shared/lib"
[ -f "$shared_lib/libnetuv.so" ] || fail "libnetuv.so was not staged"
[ -f "$shared_lib/ld-linux-x86-64.so.2" ] || fail "dynamic loader was not staged"
loader="$shared_lib/ld-linux-x86-64.so.2"
echo "GUEST-LIBS staged=$lib_count loader=$loader"

preflight_rc=0
"$loader" --library-path "$shared_lib" "$work/leanin-fuse-mounted-passthrough" >/dev/null 2>&1 || preflight_rc=$?
[ "$preflight_rc" -eq 2 ] || fail "server usage preflight exited $preflight_rc (expected 2)"
echo "GUEST-PREFLIGHT server-usage-rc=2"

rm -rf "$run_dir"
mkdir -p "$run_dir" || fail "cannot create $run_dir"
mkdir "$mnt" || fail "cannot create mountpoint $mnt"
printf 'backing payload for kernel passthrough\n' > "$backing" ||
  fail "cannot write backing fixture"
printf 'hello from virtual passthrough tree\n' > "$run_dir/expected.initial"
printf 'virtual overwrite\n' > "$run_dir/expected.overwrite"
printf 'virtual overwrite\nappended virtual line\n' > "$run_dir/expected.append"
printf 'virtual ' > "$run_dir/expected.trunc"
printf 'move me\n' > "$run_dir/expected.move"
printf 'BACKINGWRITE' > "$run_dir/backing.patch"
printf 'BACKINGWRITE' > "$run_dir/expected.backing"
dd if="$backing" bs=1 skip=12 status=none >> "$run_dir/expected.backing" ||
  fail "cannot compute expected modified backing fixture"

"$loader" --library-path "$shared_lib" "$work/leanin-fuse-mounted-passthrough" \
  "$mnt" "$backing" "$report" writable > "$server_log" 2>&1 &
server_proc_pid=$!

ready=0
for _ in $(seq 1 6000); do
  if [ -f "$report" ] && grep -q '^READY ' "$report"; then
    ready=1
    break
  fi
  if [ -f "$report" ] && grep -q '^BLOCKED ' "$report"; then
    grep -m1 '^BLOCKED ' "$report"
    fail "server reported BLOCKED before READY"
  fi
  if ! kill -0 "$server_proc_pid" 2>/dev/null; then
    break
  fi
  sleep 0.05
done
if [ "$ready" -ne 1 ]; then
  if [ -f "$report" ] && grep -q '^BLOCKED ' "$report"; then
    grep -m1 '^BLOCKED ' "$report"
  fi
  [ -f "$server_log" ] && cat "$server_log"
  fail "server did not report READY"
fi

ready_line="$(grep -m1 '^READY ' "$report")"
server_pid="$(field pid "$ready_line")"
mount_tool="$(field mountTool "$ready_line")"
mount_tool_version="$(field mountToolVersion "$ready_line")"
protocol="$(field protocol "$ready_line")"
flags2_value="$(field flags2 "$ready_line")"
max_stack_depth="$(field maxStackDepth "$ready_line")"
passthrough_state="$(field passthrough "$ready_line")"
mountpoint_reported="$(field mountpoint "$ready_line")"
ready_mode="$(field mode "$ready_line")"

[ "$mount_tool" = "fusermount3" ] || fail "READY mountTool '$mount_tool' != fusermount3"
[[ "$mount_tool_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)*$ ]] || fail "READY mountToolVersion '$mount_tool_version' is not dotted-numeric"
[[ "$protocol" =~ ^[0-9]+\.[0-9]+$ ]] || fail "READY protocol '$protocol' is not major.minor"
[ "${protocol%%.*}" = "7" ] || fail "READY protocol major '${protocol%%.*}' != 7"
[[ "$flags2_value" =~ ^[0-9]+$ ]] || fail "READY flags2 '$flags2_value' is not numeric"
(( flags2_value >= 32 )) || fail "READY flags2=$flags2_value is below the FUSE_PASSTHROUGH bit (32)"
(( (flags2_value & 32) != 0 )) || fail "READY flags2=$flags2_value lacks the FUSE_PASSTHROUGH bit (32)"
[ "$max_stack_depth" = "1" ] || fail "READY maxStackDepth '$max_stack_depth' != 1"
[ "$passthrough_state" = "negotiated" ] || fail "READY passthrough '$passthrough_state' != negotiated"
[ "$ready_mode" = "writable" ] || fail "READY mode '$ready_mode' != writable"
[ "$mountpoint_reported" = "$mnt" ] || fail "READY mountpoint '$mountpoint_reported' != '$mnt'"
[[ "$server_pid" =~ ^[0-9]+$ ]] || fail "READY pid '$server_pid' is not numeric"
echo "ok mounted-write-vm: READY mountTool=$mount_tool mountToolVersion=$mount_tool_version protocol=$protocol flags2=$flags2_value maxStackDepth=$max_stack_depth passthrough=negotiated mode=writable mountpoint=$mnt"

[ -f "$mnt/virtual.txt" ] || fail "virtual.txt is not present"
[ -f "$mnt/backing.txt" ] || fail "backing.txt is not present"
[ -d "$mnt/sub" ] || fail "sub is not a directory"
cat "$mnt/virtual.txt" > "$run_dir/actual.initial" || fail "cat initial virtual.txt failed"
cmp -s "$run_dir/expected.initial" "$run_dir/actual.initial" ||
  fail "initial virtual.txt bytes differ from expected content"

# Virtual userspace path: overwrite, append, truncate, fsync, and namespace operations.
printf 'virtual overwrite\n' > "$mnt/virtual.txt" || fail "overwrite of virtual.txt failed"
cat "$mnt/virtual.txt" > "$run_dir/actual.virtual" || fail "cat overwritten virtual.txt failed"
cmp -s "$run_dir/expected.overwrite" "$run_dir/actual.virtual" ||
  fail "overwritten virtual.txt bytes differ from expected content"

printf 'appended virtual line\n' >> "$mnt/virtual.txt" || fail "append to virtual.txt failed"
cat "$mnt/virtual.txt" > "$run_dir/actual.virtual" || fail "cat appended virtual.txt failed"
cmp -s "$run_dir/expected.append" "$run_dir/actual.virtual" ||
  fail "appended virtual.txt bytes differ from expected content"

truncate -s 8 "$mnt/virtual.txt" || fail "truncate virtual.txt failed"
cat "$mnt/virtual.txt" > "$run_dir/actual.virtual" || fail "cat truncated virtual.txt failed"
cmp -s "$run_dir/expected.trunc" "$run_dir/actual.virtual" ||
  fail "truncated virtual.txt bytes differ from expected content"
trunc_size="$(stat -c %s "$mnt/virtual.txt")" || fail "stat truncated virtual.txt failed"
[ "$trunc_size" = "8" ] || fail "truncated virtual.txt size '$trunc_size' != 8"

dd if=/dev/zero of="$run_dir/expected.zeros" bs=4096 count=1 status=none ||
  fail "cannot create expected zeros fixture"
dd if=/dev/zero of="$mnt/fsync.bin" bs=4096 count=1 conv=fsync status=none ||
  fail "fsync write failed"
cat "$mnt/fsync.bin" > "$run_dir/actual.zeros" || fail "cat fsync.bin failed"
cmp -s "$run_dir/expected.zeros" "$run_dir/actual.zeros" ||
  fail "fsync.bin bytes differ from expected zeros"
fsync_size="$(stat -c %s "$mnt/fsync.bin")" || fail "stat fsync.bin failed"
[ "$fsync_size" = "4096" ] || fail "fsync.bin size '$fsync_size' != 4096"

mkdir "$mnt/newdir" || fail "mkdir newdir failed"
printf 'move me\n' > "$mnt/newdir/move.txt" || fail "create newdir/move.txt failed"
cat "$mnt/newdir/move.txt" > "$run_dir/actual.move" || fail "cat newdir/move.txt failed"
cmp -s "$run_dir/expected.move" "$run_dir/actual.move" ||
  fail "newdir/move.txt bytes differ from expected content"
mv "$mnt/newdir/move.txt" "$mnt/newdir/moved.txt" || fail "mv newdir/move.txt failed"
[ ! -e "$mnt/newdir/move.txt" ] || fail "renamed source newdir/move.txt still exists"
cat "$mnt/newdir/moved.txt" > "$run_dir/actual.move" || fail "cat newdir/moved.txt failed"
cmp -s "$run_dir/expected.move" "$run_dir/actual.move" ||
  fail "newdir/moved.txt bytes differ from expected content"
rm "$mnt/newdir/moved.txt" || fail "rm newdir/moved.txt failed"
[ ! -e "$mnt/newdir/moved.txt" ] || fail "removed file newdir/moved.txt still exists"
rmdir "$mnt/newdir" || fail "rmdir newdir failed"
[ ! -e "$mnt/newdir" ] || fail "removed directory newdir still exists"

expected_ls=$'backing.txt\nfsync.bin\nsub\nvirtual.txt'
ls_out="$(LC_ALL=C ls -1 "$mnt" | LC_ALL=C sort)" || fail "ls of mountpoint failed"
[ "$ls_out" = "$expected_ls" ] ||
  fail "writable ls listing mismatch: observed $(printf '%q' "$ls_out"), expected $(printf '%q' "$expected_ls")"
sub_ls="$(LC_ALL=C ls -1 "$mnt/sub" | LC_ALL=C sort)" || fail "ls of sub directory failed"
[ -z "$sub_ls" ] || fail "sub listing mismatch: observed $(printf '%q' "$sub_ls"), expected empty"
echo "ok mounted-write-vm: virtual userspace mountpoint=$mnt"

# Non-truncating kernel-passthrough backing write: patch the first bytes in place.
dd if="$run_dir/backing.patch" of="$mnt/backing.txt" bs=1 seek=0 conv=notrunc status=none ||
  fail "backing.txt write failed"
cmp -s "$run_dir/expected.backing" "$backing" ||
  fail "host backing bytes were not modified exactly as expected"
cat "$mnt/backing.txt" > "$run_dir/actual.backing" || fail "cat modified backing.txt failed"
cmp -s "$run_dir/expected.backing" "$run_dir/actual.backing" ||
  fail "mounted modified backing.txt bytes differ from host backing"
echo "ok mounted-write-vm: backing-write host-bytes=exact mounted-cat=exact"

kill -TERM "$server_pid" 2>/dev/null || true
server_rc=0
wait "$server_proc_pid" || server_rc=$?
server_proc_pid=""
if [ "$server_rc" -ne 0 ]; then
  [ -f "$report" ] && cat "$report"
  [ -f "$server_log" ] && cat "$server_log"
  fail "server exited $server_rc after stop signal"
fi

done_line="$(grep -m1 '^DONE ' "$report" || true)"
[ -n "$done_line" ] || fail "server did not report a DONE line"
done_status="$(field status "$done_line")"
clean_unmount="$(field cleanUnmount "$done_line")"
done_mount_tool="$(field mountTool "$done_line")"
done_protocol="$(field protocol "$done_line")"
done_mountpoint="$(field mountpoint "$done_line")"
[ "$done_status" = "ok" ] || fail "DONE status '$done_status' != ok"
[ "$clean_unmount" = "ok" ] || fail "DONE cleanUnmount '$clean_unmount' != ok"
[ "$done_mount_tool" = "fusermount3" ] || fail "DONE mountTool '$done_mount_tool' != fusermount3"
[ "$done_protocol" = "$protocol" ] || fail "DONE protocol '$done_protocol' != READY protocol '$protocol'"
[ "$done_mountpoint" = "$mnt" ] || fail "DONE mountpoint '$done_mountpoint' != '$mnt'"
echo "ok mounted-write-vm: DONE status=ok cleanUnmount=ok mountTool=fusermount3 protocol=$protocol mountpoint=$mnt"

stats_line="$(grep -m1 '^STATS ' "$report" || true)"
[ -n "$stats_line" ] || fail "server did not report a STATS line"

stats_at_least() {
  local key="$1" minimum="$2" value
  value="$(field "$key" "$stats_line")"
  [[ "$value" =~ ^[0-9]+$ ]] || fail "STATS $key '$value' is not numeric"
  (( value >= minimum )) || fail "STATS $key=$value is below $minimum"
}

stats_equals() {
  local key="$1" expected="$2" value
  value="$(field "$key" "$stats_line")"
  [[ "$value" =~ ^[0-9]+$ ]] || fail "STATS $key '$value' is not numeric"
  [ "$value" = "$expected" ] || fail "STATS $key=$value (expected $expected)"
}

stats_equals readsBacking 0
stats_at_least opensBacking 1
stats_at_least userspaceWrites 1
stats_at_least writeRequests 1
stats_at_least opensBackingWritable 1
stats_equals activeEntries 0
stats_equals activeHandles 0
stats_equals registerFailures 0
stats_equals backingWriteRefusals 0
echo "ok mounted-write-vm: STATS readsBacking=0 opensBacking=$(field opensBacking "$stats_line") userspaceWrites=$(field userspaceWrites "$stats_line") activeEntries=0 activeHandles=0 registerFailures=0 backingWriteRefusals=0"

if is_mounted "$mnt"; then
  fail "mountpoint $mnt is still listed in /proc/self/mountinfo"
fi
echo "ok mounted-write-vm: clean-unmount mountpoint=$mnt gone=1"

cp -f "$report" "$shared/report" || fail "copying report to $shared/report failed"
cp -f "$server_log" "$shared/server.log" || fail "copying server.log to $shared/server.log failed"

echo "GUEST-PASS mounted-write-vm"
result_status=0
exit 0
