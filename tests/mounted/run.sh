#!/usr/bin/env bash
# Self-contained mounted cached-projection verification gate.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/mounted/run.sh
# If `lake` is absent the script re-executes itself through `nix develop "path:<root>"`.
#
# Steps (each prints `ok <step>` or `FAIL <step>`; the script exits 0 only when every step passes):
#   1. build prerequisites and the mounted server (`examples/cached-projection`,
#      `packages/leanin-fuse-device`, `tests/mounted`);
#   2. host evidence: on an unprivileged host run `host_blocker.sh` and require its exact
#      `ok host-blocker: BLOCKED phase=backing-open errno=1 ...` evidence; on a privileged host
#      run `client_driver.py` directly against the built server;
#   3. privileged NixOS QEMU VM: require accessible `/dev/kvm`, build the nested VM flake under
#      `tests/mounted/vm`, stage the host-built server/driver/libraries into `SHARED_DIR`, run the
#      generated VM runner under a host watchdog with `LD_LIBRARY_PATH` unset, and require guest
#      status 0, kernel-config/module/device markers, READY/STATS/DONE and clean-unmount evidence;
#   4. scope audit: run `tests/mounted/scope_audit.sh` read-only scope/absence checks, then verify
#      the host evidence log, guest log, and server report captured by this run (`--runtime`).
# Any missing tool, missing KVM, guest failure, timeout, or missing evidence is an explicit FAIL,
# never a skip. Temporary trees live outside the repository and are removed by the cleanup trap.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"

if ! command -v lake >/dev/null 2>&1; then
  if command -v nix >/dev/null 2>&1; then
    exec nix develop "path:$root" -c bash "$script_dir/run.sh" "$@"
  fi
  echo "FAIL tests/mounted/run.sh: lake is unavailable and nix is unavailable" >&2
  exit 1
fi

if [ "$#" -ne 0 ]; then
  echo "usage: tests/mounted/run.sh" >&2
  exit 2
fi

if ! command -v nix >/dev/null 2>&1; then
  echo "FAIL tests/mounted/run.sh: nix is required to build and run the NixOS VM" >&2
  exit 1
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-mounted-gate.XXXXXX")" || {
  echo "FAIL tests/mounted/run.sh: mktemp failed" >&2
  exit 1
}
host_mnt=""
vm_process=""
host_evidence_log=""
runtime_guest_log=""
runtime_report=""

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

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ -n "$vm_process" ] && kill -0 "$vm_process" 2>/dev/null; then
    kill -TERM "$vm_process" 2>/dev/null || true
    wait "$vm_process" 2>/dev/null || true
  fi
  if [ -n "$host_mnt" ] && [ -d "$host_mnt" ]; then
    if is_mounted "$host_mnt"; then
      fusermount3 -u -z -- "$host_mnt" >/dev/null 2>&1 || true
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

has_cap_sys_admin() {
  local capeff="" has=0
  if [ -r /proc/self/status ]; then
    capeff="$(sed -n 's/^CapEff:[[:space:]]*//p' /proc/self/status | head -n1)"
  fi
  if [ -n "$capeff" ]; then
    if (( (16#$capeff & 0x200000) != 0 )); then
      has=1
    fi
  fi
  printf '%s' "$has"
}

failed=0
run_step() {
  local name="$1"
  shift
  echo "== $name"
  if "$@"; then
    echo "ok $name"
  else
    echo "FAIL $name"
    failed=1
  fi
}

build_cached_projection() {
  (cd "$root/examples/cached-projection" && lake build)
}

build_device_package() {
  (cd "$root/packages/leanin-fuse-device" && lake build)
}

build_mounted_package() {
  (cd "$root/tests/mounted" && lake build)
}

host_evidence_privileged() {
  local work="$tmp/host"
  local server="$root/tests/mounted/.lake/build/bin/leanin-fuse-mounted-projection"
  local libdir="$root/tests/mounted/.lake/packages/leanin/.lake/build/lib"
  local log="$work/host.log"
  mkdir -p "$work" || return 1
  host_evidence_log="$log"
  if ! command -v python3 >/dev/null 2>&1; then
    echo "FAIL host evidence: python3 is required for the privileged host suite" >&2
    return 1
  fi
  if [ ! -x "$server" ]; then
    echo "FAIL host evidence: server executable is not built at $server" >&2
    return 1
  fi
  host_mnt="$work/run/mnt"
  if ! python3 "$script_dir/client_driver.py" \
      --server "$server" \
      --lib-dir "$libdir" \
      --workdir "$work/run" \
      --report-out "$work/report" \
      --label mounted-host > "$log" 2>&1; then
    cat "$log"
    return 1
  fi
  cat "$log"
  grep -Eq '^ok mounted-host: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated pump=leanin-iosource mountpoint=.+$' "$log" ||
    { echo "FAIL host evidence: READY evidence line missing" >&2; return 1; }
  grep -Eq '^ok mounted-host: STATS .*readsBacking=0 .*activeEntries=0 activeHandles=0 ' "$log" ||
    { echo "FAIL host evidence: STATS evidence line missing" >&2; return 1; }
  grep -Eq '^ok mounted-host: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=.+$' "$log" ||
    { echo "FAIL host evidence: DONE evidence line missing" >&2; return 1; }
  grep -Eq '^ok mounted-host: clean-unmount mountpoint=.+ gone=1$' "$log" ||
    { echo "FAIL host evidence: clean-unmount evidence line missing" >&2; return 1; }
  return 0
}

host_evidence_unprivileged() {
  local log="$tmp/host_blocker.log"
  host_evidence_log="$log"
  if ! LEANIN_FUSE_WORKTREE="$root" bash "$script_dir/host_blocker.sh" > "$log" 2>&1; then
    cat "$log"
    return 1
  fi
  cat "$log"
  grep -Eq '^ok host-blocker: BLOCKED phase=backing-open errno=1 detail=.+ mountTool=fusermount3 protocol=7\.[0-9]+ mountpoint=.+$' "$log" ||
    { echo "FAIL host evidence: exact BLOCKED phase=backing-open errno=1 line missing" >&2; return 1; }
  grep -Eq '^ok host-blocker: DONE status=error cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)* protocol=7\.[0-9]+ mountpoint=.+$' "$log" ||
    { echo "FAIL host evidence: clean unmount DONE evidence missing" >&2; return 1; }
  grep -Eq '^ok host-blocker: STATS opensBacking=0 registerFailures=[1-9][0-9]* kernelOpens=0$' "$log" ||
    { echo "FAIL host evidence: blocker STATS evidence missing" >&2; return 1; }
  return 0
}

host_evidence() {
  if [ "$(id -u)" -ne 0 ] || [ "$(has_cap_sys_admin)" -eq 0 ]; then
    host_evidence_unprivileged
  else
    host_evidence_privileged
  fi
}

stage_shared_libs() {
  local server="$1"
  local dest="$2"
  local line name dest_name path found dir libc_path loader
  local leanin_lib="$root/tests/mounted/.lake/packages/leanin/.lake/build/lib"
  local core_lib="$root/tests/mounted/.lake/packages/leanin/leanin-core/.lake/build/lib"
  local seen=0
  mkdir -p "$dest" || return 1
  while IFS= read -r line; do
    case "$line" in
      *"=> not found"*)
        name="$(printf '%s\n' "$line" | awk '{print $1}')"
        dest_name="$(basename "$name")"
        found=0
        for dir in "$leanin_lib" "$core_lib"; do
          if [ -f "$dir/$name" ]; then
            cp -fL "$dir/$name" "$dest/$dest_name" || return 1
            found=1
            break
          fi
        done
        if [ "$found" -eq 0 ]; then
          echo "FAIL vm staging: cannot locate shared library $name" >&2
          return 1
        fi
        seen=1
        ;;
      *"=> /"*)
        name="$(printf '%s\n' "$line" | awk '{print $1}')"
        dest_name="$(basename "$name")"
        path="$(printf '%s\n' "$line" | awk '{print $3}')"
        if [ ! -f "$path" ]; then
          echo "FAIL vm staging: resolved library $name is missing at $path" >&2
          return 1
        fi
        cp -fL "$path" "$dest/$dest_name" || return 1
        seen=1
        ;;
      *)
        continue
        ;;
    esac
  done < <(ldd "$server" 2>&1 || true)
  if [ "$seen" -ne 1 ]; then
    echo "FAIL vm staging: no shared libraries discovered for $server" >&2
    return 1
  fi
  libc_path="$(ldd "$server" 2>&1 | awk '/libc\.so\.6 => \// {print $3; exit}')"
  if [ -z "$libc_path" ]; then
    echo "FAIL vm staging: libc.so.6 resolution not found for $server" >&2
    return 1
  fi
  loader="${libc_path%/*}/ld-linux-x86-64.so.2"
  if [ ! -f "$loader" ]; then
    echo "FAIL vm staging: dynamic loader sibling $loader is missing" >&2
    return 1
  fi
  cp -fL "$loader" "$dest/ld-linux-x86-64.so.2" || return 1
  if [ ! -f "$dest/libnetuv.so" ]; then
    echo "FAIL vm staging: libnetuv.so was not staged into $dest" >&2
    return 1
  fi
  if [ ! -f "$dest/ld-linux-x86-64.so.2" ]; then
    echo "FAIL vm staging: ld-linux-x86-64.so.2 was not staged into $dest" >&2
    return 1
  fi
  return 0
}

vm_suite() {
  local server="$root/tests/mounted/.lake/build/bin/leanin-fuse-mounted-projection"
  local flake="$root/tests/mounted/vm"
  local share="$tmp/share"
  local vm_tmp="$tmp/vm_tmp"
  local vm_build_err="$tmp/vm_build.err"
  local vm_log="$tmp/vm.log"
  local vm vm_runner runner_glob start_time end_time elapsed vm_rc status
  local guest_log="$share/guest.log"
  local report="$share/report"
  runtime_guest_log="$guest_log"
  runtime_report="$report"

  if [ ! -e /dev/kvm ]; then
    echo "FAIL vm: /dev/kvm is missing; privileged KVM is required (no TCG fallback)" >&2
    return 1
  fi
  if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
    echo "FAIL vm: /dev/kvm is not accessible; privileged KVM is required" >&2
    return 1
  fi
  if [ ! -x "$server" ]; then
    echo "FAIL vm: server executable is not built at $server" >&2
    return 1
  fi
  if [ ! -f "$flake/flake.nix" ] || [ ! -f "$flake/flake.lock" ]; then
    echo "FAIL vm: nested flake or flake.lock is missing under $flake" >&2
    return 1
  fi

  if ! vm="$(nix build --no-link --print-out-paths "path:$flake" 2> "$vm_build_err")"; then
    echo "FAIL vm: nix build of $flake failed" >&2
    tail -n 120 "$vm_build_err" >&2 || true
    return 1
  fi
  vm="$(printf '%s\n' "$vm" | tail -n1)"
  if [ -z "$vm" ] || [ ! -d "$vm" ]; then
    echo "FAIL vm: nix build returned no usable VM output path" >&2
    return 1
  fi
  vm_runner=""
  for runner_glob in "$vm"/bin/run-*-vm; do
    if [ -x "$runner_glob" ]; then
      vm_runner="$runner_glob"
      break
    fi
  done
  if [ -z "$vm_runner" ]; then
    echo "FAIL vm: no generated run-*-vm script under $vm/bin" >&2
    return 1
  fi

  mkdir -p "$share/lib" "$vm_tmp" || return 1
  cp -f "$server" "$share/leanin-fuse-mounted-projection" ||
    { echo "FAIL vm staging: copying server failed" >&2; return 1; }
  chmod +x "$share/leanin-fuse-mounted-projection" ||
    { echo "FAIL vm staging: chmod server failed" >&2; return 1; }
  cp -f "$script_dir/client_driver.py" "$share/client_driver.py" ||
    { echo "FAIL vm staging: copying client_driver.py failed" >&2; return 1; }
  cp -f "$script_dir/vm/guest_test.sh" "$share/guest_test.sh" ||
    { echo "FAIL vm staging: copying guest_test.sh failed" >&2; return 1; }
  chmod +x "$share/guest_test.sh" ||
    { echo "FAIL vm staging: chmod guest_test.sh failed" >&2; return 1; }
  stage_shared_libs "$server" "$share/lib" || return 1
  rm -f "$share/status" "$share/guest.log" "$share/report" "$share/server.log"

  echo "vm runner: $vm_runner"
  start_time="$(date +%s)"
  vm_rc=0
  (cd "$vm_tmp" && exec env -u LD_LIBRARY_PATH SHARED_DIR="$share" TMPDIR="$vm_tmp" \
    timeout --kill-after=15s 300s "$vm_runner") > "$vm_log" 2>&1 &
  vm_process=$!
  wait "$vm_process" || vm_rc=$?
  vm_process=""
  end_time="$(date +%s)"
  elapsed=$((end_time - start_time))
  echo "vm boot+guest seconds=$elapsed"
  if [ "$vm_rc" -ne 0 ]; then
    echo "FAIL vm: VM runner exited $vm_rc after ${elapsed}s" >&2
    tail -n 120 "$vm_log" >&2 || true
    if [ -f "$guest_log" ]; then
      echo "--- guest log (tail) ---" >&2
      tail -n 160 "$guest_log" >&2 || true
    fi
    return 1
  fi

  if [ ! -f "$share/status" ]; then
    echo "FAIL vm: guest status file $share/status is missing" >&2
    if [ -f "$guest_log" ]; then tail -n 160 "$guest_log" >&2 || true; fi
    return 1
  fi
  status="$(tr -d ' \r\n' < "$share/status" || true)"
  if [ "$status" != "0" ]; then
    echo "FAIL vm: guest status '$status' (expected 0)" >&2
    if [ -f "$guest_log" ]; then tail -n 160 "$guest_log" >&2 || true; fi
    return 1
  fi
  if [ ! -f "$guest_log" ]; then
    echo "FAIL vm: guest log $guest_log is missing" >&2
    return 1
  fi

  grep -Eq '^GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)$' "$guest_log" ||
    { echo "FAIL vm: guest kernel config line CONFIG_FUSE_FS=(m|y) missing" >&2; return 1; }
  grep -Eq '^GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y$' "$guest_log" ||
    { echo "FAIL vm: guest kernel config line CONFIG_FUSE_PASSTHROUGH=y missing" >&2; return 1; }
  grep -Eq '^GUEST-DEVICE /dev/fuse char=1$' "$guest_log" ||
    { echo "FAIL vm: guest /dev/fuse evidence missing" >&2; return 1; }
  grep -Eq '^GUEST-MODULE fuse loaded=1$' "$guest_log" ||
    { echo "FAIL vm: guest fuse module evidence missing" >&2; return 1; }
  grep -Eq '^GUEST-PASS mounted-vm$' "$guest_log" ||
    { echo "FAIL vm: guest PASS marker missing" >&2; return 1; }
  grep -Eq '^ok mounted-vm: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated pump=leanin-iosource mountpoint=/tmp/.*$' "$guest_log" ||
    { echo "FAIL vm: guest READY evidence line missing" >&2; return 1; }
  grep -Eq '^ok mounted-vm: STATS readsBacking=0 opensBacking=[0-9]+ opensVirtual=[0-9]+ readsVirtual=[0-9]+ kernelOpens=[0-9]+ kernelCloses=[0-9]+ activeEntries=0 activeHandles=0 ' "$guest_log" ||
    { echo "FAIL vm: guest STATS evidence line missing" >&2; return 1; }
  grep -Eq '^ok mounted-vm: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=/tmp/.*$' "$guest_log" ||
    { echo "FAIL vm: guest DONE evidence line missing" >&2; return 1; }
  grep -Eq '^ok mounted-vm: clean-unmount mountpoint=/tmp/.* gone=1$' "$guest_log" ||
    { echo "FAIL vm: guest clean-unmount evidence line missing" >&2; return 1; }

  if [ ! -f "$report" ]; then
    echo "FAIL vm: guest report $report is missing" >&2
    return 1
  fi
  grep -Eq '^READY pid=[0-9]+ mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mountpoint=/tmp/.* pump=leanin-iosource$' "$report" ||
    { echo "FAIL vm: report READY line missing or malformed" >&2; return 1; }
  grep -Eq '^STATS .*readsBacking=0 .*activeEntries=0 activeHandles=0 ' "$report" ||
    { echo "FAIL vm: report STATS line missing readsBacking=0 evidence" >&2; return 1; }
  grep -Eq '^DONE pid=[0-9]+ status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=/tmp/.*$' "$report" ||
    { echo "FAIL vm: report DONE line missing clean-unmount evidence" >&2; return 1; }

  echo "--- guest evidence ---"
  grep -E '^GUEST-KERNEL-CONFIG |^GUEST-DEVICE |^GUEST-MODULE |^ok mounted-vm: |^GUEST-PASS ' "$guest_log" || true
  echo "--- report evidence ---"
  grep -E '^(READY|STATS|DONE) ' "$report" || true

  echo "ok vm: guest status=0 elapsed=${elapsed}s"
  echo "ok vm: kernel config CONFIG_FUSE_FS and CONFIG_FUSE_PASSTHROUGH asserted"
  echo "ok vm: report READY/STATS/DONE cleanUnmount=ok readsBacking=0"
  return 0
}

scope_audit_step() {
  bash "$script_dir/scope_audit.sh" --runtime \
    "$host_evidence_log" "$runtime_guest_log" "$runtime_report"
}

run_step "build cached-projection example" build_cached_projection
run_step "build leanin-fuse-device package" build_device_package
run_step "build mounted projection server" build_mounted_package
run_step "host evidence" host_evidence
run_step "privileged VM passthrough" vm_suite
run_step "scope audit" scope_audit_step

if [ "$failed" -ne 0 ]; then
  echo "FAIL tests/mounted/run.sh"
  exit 1
fi
echo "ok tests/mounted/run.sh"
exit 0
