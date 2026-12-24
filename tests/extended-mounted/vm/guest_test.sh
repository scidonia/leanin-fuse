#!/usr/bin/env bash
# Guest-side runner for the privileged mounted extended-operation VM.
#
# Copied to /tmp/wm by the systemd service and executed as root inside the guest. All output is
# appended to /tmp/shared/guest.log; the final result is written to /tmp/shared/status as 0 only
# when every check and all three mounted sessions pass, nonzero on any failure; reports and server
# logs are copied to /tmp/shared before sync and poweroff. The EXIT trap guarantees copied outputs,
# status, sync, and poweroff on every failure path. The guest shell exports the NixOS system PATH
# first because the systemd service PATH does not include environment.systemPackages.
set -u
export PATH=/run/current-system/sw/bin:/run/wrappers/bin:$PATH
export PYTHONDONTWRITEBYTECODE=1

shared=/tmp/shared
work=/tmp/wm
run_dir="$work/run"
shared_lib="$work/lib"
status_file="$shared/status"
log_file="$shared/guest.log"
poweroff_cmd="${WM_POWEROFF:-/run/current-system/sw/bin/systemctl}"
result_status=1

mkdir -p "$work" "$run_dir" "$shared_lib" 2>/dev/null || true
: > "$log_file" 2>/dev/null || true
exec >> "$log_file" 2>&1

copy_outputs() {
  local pair src dest
  for pair in \
    "projection/server.log:server.log.projection" \
    "passthrough/server.log:server.log.passthrough" \
    "credentials/server.log:server.log.credentials" \
    "projection/report:report.projection" \
    "passthrough/report:report.passthrough" \
    "credentials/report:report.credentials"; do
    src="$run_dir/${pair%%:*}"
    dest="$shared/${pair##*:}"
    if [ -f "$src" ]; then
      cp -f "$src" "$dest" 2>/dev/null || echo "ERROR guest_test: copying $dest failed"
    fi
  done
}

finish() {
  local rc=$?
  trap - EXIT INT TERM
  echo "GUEST-EXIT rc=$rc status=$result_status"
  copy_outputs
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

field_value() {
  local key="$1" line="$2"
  printf '%s\n' "$line" | tr ' ' '\n' | sed -n "s/^${key}=//p" | head -n1
}

num_ge() {
  local name="$1" value="$2" min="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value >= min )); then
    return 0
  fi
  fail "${name}='${value}' (expected numeric >= ${min})"
}

num_eq() {
  local name="$1" value="$2" expected="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value == expected )); then
    return 0
  fi
  fail "${name}='${value}' (expected ${expected})"
}

check_metric_line() {
  local file="$1" label="$2" scope="$3" op="$4" phase="$5" expected_count="$6"
  local expected_bytes="$7" pattern hits
  if [ "$phase" = "latency" ]; then
    pattern="^ok ${label}: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ pump=leanin-iosource scope=${scope} op=${op} phase=latency count=${expected_count} bytes=${expected_bytes} elapsedNs=[0-9]+ minNs=[0-9]+ p50Ns=[0-9]+ p95Ns=[0-9]+ p99Ns=[0-9]+ maxNs=[0-9]+\$"
  elif [ "$phase" = "throughput" ]; then
    pattern="^ok ${label}: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ pump=leanin-iosource scope=${scope} op=${op} phase=throughput count=${expected_count} bytes=${expected_bytes} elapsedNs=[0-9]+ rateMiBps=[0-9]+\.[0-9]{3}\$"
  else
    fail "check_metric_line unknown phase '$phase'"
  fi
  hits="$(grep -Ec -- "$pattern" "$file" 2>/dev/null || true)"
  [ "$hits" = "1" ] ||
    fail "METRIC evidence ${label} scope=${scope} op=${op} phase=${phase} count=${hits} (expected 1)"
}

rm -f "$status_file" "$shared/report.projection" "$shared/report.passthrough" \
  "$shared/report.credentials" "$shared/server.log.projection" \
  "$shared/server.log.passthrough" "$shared/server.log.credentials"

echo "GUEST-START $(uname -a)"
echo "GUEST-TOOLS kernel=$(uname -r) path=$PATH"

python3_bin="$(command -v python3 2>/dev/null || true)"
[ -n "$python3_bin" ] || fail "python3 is not available on PATH"
fusermount_bin="$(command -v fusermount3 2>/dev/null || true)"
[ -n "$fusermount_bin" ] || fail "fusermount3 is not available on PATH"
python3_version="$(python3 --version 2>&1)" || fail "python3 --version failed"
fusermount_version="$(fusermount3 --version 2>&1 | head -n1)" || fail "fusermount3 --version failed"
echo "GUEST-TOOLS python3=$python3_version fusermount3=$fusermount_version"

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

[ -f "$shared/leanin-fuse-extended-mounted" ] || fail "shared server executable is missing"
[ -f "$shared/client_driver.py" ] || fail "shared client_driver.py is missing"
[ -d "$shared/lib" ] || fail "shared lib directory is missing"

cp -f "$shared/leanin-fuse-extended-mounted" "$work/leanin-fuse-extended-mounted" ||
  fail "copying server executable into /tmp/wm failed"
chmod +x "$work/leanin-fuse-extended-mounted" || fail "chmod server executable failed"
cp -f "$shared/client_driver.py" "$work/client_driver.py" ||
  fail "copying client_driver.py into /tmp/wm failed"

shopt -s nullglob
lib_count=0
for lib in "$shared"/lib/*; do
  [ -f "$lib" ] || continue
  cp -fL "$lib" "$shared_lib/" || fail "copying shared library $lib failed"
  lib_count=$((lib_count + 1))
done
shopt -u nullglob
[ "$lib_count" -ge 1 ] || fail "no shared libraries were staged in $shared/lib"
[ -f "$shared_lib/libnetuv.so" ] || fail "libnetuv.so was not staged"
[ -f "$shared_lib/ld-linux-x86-64.so.2" ] || fail "dynamic loader was not staged"
loader="$shared_lib/ld-linux-x86-64.so.2"
echo "GUEST-LIBS staged=$lib_count loader=$loader"

preflight_rc=0
"$loader" --library-path "$shared_lib" "$work/leanin-fuse-extended-mounted" >/dev/null 2>&1 ||
  preflight_rc=$?
[ "$preflight_rc" -eq 2 ] || fail "server usage preflight exited $preflight_rc (expected 2)"
echo "GUEST-PREFLIGHT server-usage-rc=2"

rm -rf "$run_dir"
mkdir -p "$run_dir/projection" "$run_dir/passthrough" "$run_dir/credentials" ||
  fail "cannot create $run_dir"

session_rc=0
python3 -B -u "$work/client_driver.py" \
  --mode projection \
  --server "$work/leanin-fuse-extended-mounted" \
  --lib-dir "$shared_lib" \
  --loader "$loader" \
  --workdir "$run_dir/projection" \
  --report-out "$shared/report.projection" \
  --label extended-vm-projection || session_rc=$?
[ "$session_rc" -eq 0 ] || fail "projection session exited $session_rc"

session_rc=0
python3 -B -u "$work/client_driver.py" \
  --mode passthrough \
  --server "$work/leanin-fuse-extended-mounted" \
  --lib-dir "$shared_lib" \
  --loader "$loader" \
  --workdir "$run_dir/passthrough" \
  --report-out "$shared/report.passthrough" \
  --label extended-vm-passthrough || session_rc=$?
[ "$session_rc" -eq 0 ] || fail "passthrough session exited $session_rc"

session_rc=0
python3 -B -u "$work/client_driver.py" \
  --mode credentials \
  --server "$work/leanin-fuse-extended-mounted" \
  --lib-dir "$shared_lib" \
  --loader "$loader" \
  --workdir "$run_dir/credentials" \
  --report-out "$shared/report.credentials" \
  --label extended-vm-credentials || session_rc=$?
[ "$session_rc" -eq 0 ] || fail "credentials session exited $session_rc"

copy_outputs

for report in report.projection report.passthrough report.credentials; do
  path="$shared/$report"
  [ -f "$path" ] || fail "report $path is missing"
  grep -Eq '^READY pid=[0-9]+ mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=/tmp/.*$' "$path" ||
    fail "report $path READY line missing or malformed"
  grep -Eq '^STATS pid=[0-9]+ ' "$path" ||
    fail "report $path STATS line missing"
  grep -Eq '^DONE pid=[0-9]+ status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=/tmp/.*$' "$path" ||
    fail "report $path DONE line missing or malformed"
  if grep -Eq '^(BLOCKED|ERROR|ERROR-DETAIL) ' "$path"; then
    fail "privileged VM report $path emitted a BLOCKED or ERROR line"
  fi
done

for label in extended-vm-projection extended-vm-passthrough extended-vm-credentials; do
  grep -Eq "^ok ${label}: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=/tmp/.*$" "$log_file" ||
    fail "READY evidence line missing for ${label}"
  grep -Eq "^ok ${label}: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=/tmp/.*$" "$log_file" ||
    fail "DONE evidence line missing for ${label}"
  grep -Eq "^ok ${label}: clean-unmount mountpoint=/tmp/.* gone=1$" "$log_file" ||
    fail "clean-unmount evidence line missing for ${label}"
  grep -Fqx "ok ${label}: suite complete" "$log_file" ||
    fail "suite completion evidence line missing for ${label}"
done

grep -Fqx 'ok extended-vm-projection: backing-read-open path=data/backing.bin mode=privileged bytes=262144 exact=1 blocked-lines=0 cache=exact remote=exact' "$log_file" ||
  fail "privileged projection backing-read-open evidence line missing"
grep -Fqx 'ok extended-vm-passthrough: backing-write-open path=backing.txt mode=privileged patch=12 host-exact=1 mounted-exact=1' "$log_file" ||
  fail "privileged passthrough backing-write-open evidence line missing"
grep -Fqx 'ok extended-vm-passthrough: backing-write-final pattern=b host-exact=1 mounted-exact=1' "$log_file" ||
  fail "privileged passthrough backing-write-final evidence line missing"
if grep -Eq '^ok extended-vm-(projection|passthrough): blocker ' "$log_file"; then
  fail "privileged VM session emitted a blocker evidence line"
fi

stats_line="$(grep -m1 '^ok extended-vm-projection: STATS ' "$log_file" || true)"
[ -n "$stats_line" ] || fail "projection STATS evidence line missing"
num_ge "projection opensBacking" "$(field_value opensBacking "$stats_line")" 1
num_ge "projection kernelOpens" "$(field_value kernelOpens "$stats_line")" 1
num_eq "projection kernelCloses" "$(field_value kernelCloses "$stats_line")" \
  "$(field_value kernelOpens "$stats_line")"
num_eq "projection registerFailures" "$(field_value registerFailures "$stats_line")" 0
num_eq "projection readsBacking" "$(field_value readsBacking "$stats_line")" 0
num_eq "projection activeEntries" "$(field_value activeEntries "$stats_line")" 0
num_eq "projection activeHandles" "$(field_value activeHandles "$stats_line")" 0

stats_line="$(grep -m1 '^ok extended-vm-passthrough: STATS ' "$log_file" || true)"
[ -n "$stats_line" ] || fail "passthrough STATS evidence line missing"
num_ge "passthrough opensBacking" "$(field_value opensBacking "$stats_line")" 1
num_ge "passthrough opensBackingWritable" "$(field_value opensBackingWritable "$stats_line")" 1
num_ge "passthrough kernelOpens" "$(field_value kernelOpens "$stats_line")" 1
num_eq "passthrough kernelCloses" "$(field_value kernelCloses "$stats_line")" \
  "$(field_value kernelOpens "$stats_line")"
num_eq "passthrough registerFailures" "$(field_value registerFailures "$stats_line")" 0
num_eq "passthrough readsBacking" "$(field_value readsBacking "$stats_line")" 0
num_eq "passthrough backingWriteRefusals" "$(field_value backingWriteRefusals "$stats_line")" 0
num_eq "passthrough activeEntries" "$(field_value activeEntries "$stats_line")" 0
num_eq "passthrough activeHandles" "$(field_value activeHandles "$stats_line")" 0

grep -Fqx 'ok extended-vm-credentials: cred-owner user=uid1000/gid100 role=owner read=ok write=ok bytes=23 remote=exact cache=exact xattr-set=1 xattr-get=1 xattr-list=1' "$log_file" ||
  fail "credential owner evidence line missing"
grep -Fqx 'ok extended-vm-credentials: cred-policy user=uid1000/gid100 path=cred/policy.txt open-errno=1 setxattr-errno=1 getxattr-errno=1 listxattr-errno=1 removexattr-errno=1 unchanged=1' "$log_file" ||
  fail "credential policy evidence line missing"
grep -Fqx 'ok extended-vm-credentials: cred-owner-namespace user=uid1000/gid100 symlink=ok mknod=ok hardlink=ok fallocate=ok copy-destination=ok cleanup=1' "$log_file" ||
  fail "credential owner namespace evidence line missing"
grep -Fqx 'ok extended-vm-credentials: cred-group user=uid2000/gid100 role=group read=ok getxattr=ok setxattr-errno=13 removexattr-errno=13 open-write-errno=13 fallocate-errno=13 copy-destination-errno=13 namespace-eacces=1' "$log_file" ||
  fail "credential group evidence line missing"
grep -Fqx 'ok extended-vm-credentials: cred-other user=uid3001/gid3001 role=other read=ok getxattr=ok setxattr-errno=13 removexattr-errno=13 open-write-errno=13 fallocate-errno=13 copy-destination-errno=13 namespace-eacces=1' "$log_file" ||
  fail "credential other evidence line missing"
grep -Fqx 'ok extended-vm-credentials: cred-denied state=unchanged bytes=unchanged xattrs=unchanged remote=unchanged cache=unchanged' "$log_file" ||
  fail "credential denied-unchanged evidence line missing"
grep -Fqx 'ok extended-vm-credentials: cred-owner-xattr-remove user=uid1000/gid100 remove=1 get-missing-errno=61' "$log_file" ||
  fail "credential owner xattr remove evidence line missing"

stats_line="$(grep -m1 '^ok extended-vm-credentials: STATS ' "$log_file" || true)"
[ -n "$stats_line" ] || fail "credentials STATS evidence line missing"
num_eq "credentials activeEntries" "$(field_value activeEntries "$stats_line")" 0
num_eq "credentials activeHandles" "$(field_value activeHandles "$stats_line")" 0
num_ge "credentials permissionRefusals" "$(field_value permissionRefusals "$stats_line")" 1
num_eq "credentials registerFailures" "$(field_value registerFailures "$stats_line")" 0
num_eq "credentials readsBacking" "$(field_value readsBacking "$stats_line")" 0

check_metric_line "$log_file" "extended-vm-projection" "extended-projection" "copy_file_range" "latency" 64 262144
check_metric_line "$log_file" "extended-vm-projection" "extended-projection" "copy_file_range" "throughput" 256 1048576
check_metric_line "$log_file" "extended-vm-projection" "extended-projection" "getxattr" "latency" 64 576
check_metric_line "$log_file" "extended-vm-projection" "kernel-backing-read" "read" "latency" 64 262144
check_metric_line "$log_file" "extended-vm-projection" "kernel-backing-read" "read" "throughput" 64 262144
check_metric_line "$log_file" "extended-vm-passthrough" "extended-virtual" "copy_file_range" "latency" 64 262144
check_metric_line "$log_file" "extended-vm-passthrough" "extended-virtual" "copy_file_range" "throughput" 256 1048576
check_metric_line "$log_file" "extended-vm-passthrough" "extended-virtual" "getxattr" "latency" 64 576
check_metric_line "$log_file" "extended-vm-passthrough" "kernel-backing-write" "write" "latency" 64 262144
check_metric_line "$log_file" "extended-vm-passthrough" "kernel-backing-write" "write" "throughput" 64 262144

if grep -Eq '^FAIL |^ERROR ' "$log_file"; then
  fail "guest log contains a FAIL or ERROR line"
fi

echo "GUEST-PASS extended-vm"
result_status=0
exit 0
