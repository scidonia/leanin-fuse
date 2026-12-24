#!/usr/bin/env bash
# Guest-side runner for the privileged mounted writable projection VM.
#
# Copied to /tmp/wm by the systemd service and executed as root inside the guest. All output is
# appended to /tmp/shared/guest.log; the final result is written to /tmp/shared/status as 0 only
# when every check and both mounted suites pass, nonzero on any failure; reports and server logs
# are copied to /tmp/shared before sync and poweroff. The EXIT trap guarantees copied outputs,
# status, sync, and poweroff on every failure path. The guest shell exports the NixOS system PATH
# first because the systemd service PATH does not include environment.systemPackages.
set -u

export PATH=/run/current-system/sw/bin:/run/wrappers/bin:$PATH

shared=/tmp/shared
work=/tmp/wm
run_dir="$work/run"
shared_lib="$work/lib"
status_file="$shared/status"
log_file="$shared/guest.log"
poweroff_cmd="${WM_POWEROFF:-/run/current-system/sw/bin/systemctl}"
result_status=1

mkdir -p "$work" "$work/run" "$shared_lib" 2>/dev/null || true
: > "$log_file" 2>/dev/null || true
exec >> "$log_file" 2>&1

copy_logs() {
  local pair src dest
  for pair in \
    "server.log:server.log" \
    "faults/server.log:server.log.faults" \
    "backing/server.log:server.log.backing" \
    "passthrough/server.log:server.log.passthrough" \
    "credentials/server.log:server.log.credentials"; do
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
  copy_logs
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

rm -f "$status_file" "$shared/report" "$shared/report.faults" \
  "$shared/report.backing" "$shared/report.passthrough" "$shared/report.credentials" \
  "$shared/server.log" "$shared/server.log.faults" "$shared/server.log.backing" \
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

[ -f "$shared/leanin-fuse-writable-mounted" ] || fail "shared server executable is missing"
[ -f "$shared/client_driver.py" ] || fail "shared client_driver.py is missing"
[ -d "$shared/lib" ] || fail "shared lib directory is missing"

cp -f "$shared/leanin-fuse-writable-mounted" "$work/leanin-fuse-writable-mounted" ||
  fail "copying server executable into /tmp/wm failed"
chmod +x "$work/leanin-fuse-writable-mounted" || fail "chmod server executable failed"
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
"$loader" --library-path "$shared_lib" "$work/leanin-fuse-writable-mounted" >/dev/null 2>&1 ||
  preflight_rc=$?
[ "$preflight_rc" -eq 2 ] || fail "server usage preflight exited $preflight_rc (expected 2)"
echo "GUEST-PREFLIGHT server-usage-rc=2"

rm -rf "$run_dir"
mkdir -p "$run_dir/all" "$run_dir/credentials" || fail "cannot create $run_dir"

if ! python3 -u "$work/client_driver.py" \
    --mode projection \
    --phase all \
    --server "$work/leanin-fuse-writable-mounted" \
    --lib-dir "$shared_lib" \
    --loader "$loader" \
    --workdir "$run_dir/all" \
    --report-out "$shared/report" \
    --label writable-vm; then
  fail "projection suite failed"
fi

if ! python3 -u "$work/client_driver.py" \
    --mode projection \
    --phase credentials \
    --server "$work/leanin-fuse-writable-mounted" \
    --lib-dir "$shared_lib" \
    --loader "$loader" \
    --workdir "$run_dir/credentials" \
    --report-out "$shared/report.credentials" \
    --label writable-vm-credentials; then
  fail "credentials suite failed"
fi

copy_logs

for report in "$shared/report" "$shared/report.faults" "$shared/report.backing" \
              "$shared/report.passthrough" "$shared/report.credentials"; do
  [ -f "$report" ] || fail "report $report is missing"
  grep -q '^READY ' "$report" || fail "report $report lacks a READY line"
  grep -q '^STATS ' "$report" || fail "report $report lacks a STATS line"
  grep -q '^DONE .* status=ok cleanUnmount=ok ' "$report" ||
    fail "report $report lacks a clean DONE line"
  if grep -q '^BLOCKED ' "$report"; then
    grep -m1 '^BLOCKED ' "$report"
    fail "privileged VM report $report emitted a BLOCKED line"
  fi
  if grep -q '^ERROR-DETAIL ' "$report"; then
    grep -m1 '^ERROR-DETAIL ' "$report"
    fail "privileged VM report $report emitted an ERROR-DETAIL line"
  fi
done

grep -Eq '^ok writable-vm-backing: backing-read-open path=data/blob mode=privileged bytes=64 exact=1 opensBacking-delta=2 kernelOpens-delta=2 kernelCloses-delta=2 registerFailures-delta=0 readsBacking-delta=0 cache=exact remote=exact$' "$log_file" ||
  fail "privileged backing read-open evidence missing"
grep -Eq '^ok writable-vm-passthrough: backing-write-open path=backing\.txt mode=privileged patch=12 host-exact=1 mounted-exact=1$' "$log_file" ||
  fail "privileged passthrough kernel write evidence missing"
for role in cred-owner cred-group cred-other cred-policy-deny cred-remap-other \
            cred-remap-owner cred-remap-group; do
  grep -Eq "^ok writable-vm-credentials: ${role} " "$log_file" ||
    fail "multi-credential evidence line ${role} missing"
done
grep -Eq '^ok writable-vm-credentials: STATS .*activeEntries=0 activeHandles=0 .*permissionRefusals=[1-9][0-9]* ' "$log_file" ||
  fail "multi-credential STATS evidence missing"

echo "GUEST-PASS writable-vm"
result_status=0
exit 0
