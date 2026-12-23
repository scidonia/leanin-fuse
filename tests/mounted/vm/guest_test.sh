#!/usr/bin/env bash
# Guest-side runner for the privileged mounted cached-projection VM.
#
# Copied to /tmp/p7 by the systemd service and executed as root inside the guest. All output is
# appended to /tmp/shared/guest.log; the final result is written to /tmp/shared/status as 0 only
# when every check and the mounted suite pass, nonzero on any failure; the report and server log
# are copied to /tmp/shared before sync and poweroff. The EXIT trap guarantees status, copied
# outputs, sync, and poweroff on every failure path. The guest shell exports the NixOS system
# PATH first because systemd service PATH does not include environment.systemPackages.
set -u

export PATH=/run/current-system/sw/bin:/run/wrappers/bin:$PATH

shared=/tmp/shared
work=/tmp/p7
run_dir="$work/run"
shared_lib="$work/lib"
status_file="$shared/status"
log_file="$shared/guest.log"
poweroff_cmd="${P7_POWEROFF:-/run/current-system/sw/bin/systemctl}"

mkdir -p "$work" "$work/run" "$shared_lib" 2>/dev/null || true
: > "$log_file" 2>/dev/null || true
exec >> "$log_file" 2>&1

result_status=1

finish() {
  local rc=$?
  trap - EXIT INT TERM
  echo "GUEST-EXIT rc=$rc status=$result_status"
  if [ -f "$run_dir/server.log" ]; then
    cp -f "$run_dir/server.log" "$shared/server.log" 2>/dev/null || echo "ERROR guest_test: copying server.log failed"
  fi
  if [ -f "$run_dir/report" ]; then
    cp -f "$run_dir/report" "$shared/report" 2>/dev/null || echo "ERROR guest_test: copying report failed"
  fi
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

[ -f "$shared/leanin-fuse-mounted-projection" ] || fail "shared server executable is missing"
[ -f "$shared/client_driver.py" ] || fail "shared client_driver.py is missing"
[ -d "$shared/lib" ] || fail "shared lib directory is missing"

cp -f "$shared/leanin-fuse-mounted-projection" "$work/leanin-fuse-mounted-projection" ||
  fail "copying server executable into /tmp/p7 failed"
chmod +x "$work/leanin-fuse-mounted-projection" || fail "chmod server executable failed"
cp -f "$shared/client_driver.py" "$work/client_driver.py" ||
  fail "copying client_driver.py into /tmp/p7 failed"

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
"$loader" --library-path "$shared_lib" "$work/leanin-fuse-mounted-projection" >/dev/null 2>&1 || preflight_rc=$?
[ "$preflight_rc" -eq 2 ] || fail "server usage preflight exited $preflight_rc (expected 2)"
echo "GUEST-PREFLIGHT server-usage-rc=2"

rm -rf "$run_dir"
mkdir -p "$run_dir" || fail "cannot create $run_dir"

if ! python3 -u "$work/client_driver.py" \
    --server "$work/leanin-fuse-mounted-projection" \
    --lib-dir "$shared_lib" \
    --loader "$loader" \
    --workdir "$run_dir" \
    --report-out "$shared/report" \
    --label mounted-vm; then
  fail "client_driver.py failed"
fi

[ -f "$shared/report" ] || fail "mounted suite did not copy report to $shared/report"
[ -f "$run_dir/server.log" ] || fail "mounted suite did not leave server.log"

echo "GUEST-PASS mounted-vm"
result_status=0
exit 0
