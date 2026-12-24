#!/usr/bin/env bash
# Self-contained mounted writable-projection verification gate.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/writable-mounted/run.sh
# If `lake` is absent the script re-executes itself through `nix develop "path:<root>"`.
#
# Steps (each prints `ok <step>` or `FAIL <step>`; the script exits 0 only when every step passes):
#   1. build prerequisites and the mounted server (`examples/writable-projection`,
#      `packages/leanin-fuse-device`, `tests/writable-mounted`);
#   2. host projection evidence: run `host_suite.sh` (which wraps itself in `unshare -Urm` when
#      unprivileged and requires the projection suite evidence lines);
#   3. host passthrough evidence: verify the passthrough session evidence lines from that run;
#   4. privileged NixOS QEMU VM: require accessible `/dev/kvm`, build the nested VM flake under
#      `tests/writable-mounted/vm`, stage the server/driver/libraries into `SHARED_DIR`, run the
#      generated VM runner under a host watchdog with `LD_LIBRARY_PATH` unset, and require guest
#      status 0, kernel-config/module/device markers, privileged kernel passthrough evidence,
#      multi-credential permission evidence, STATS/DONE, and clean unmount.
# Any missing tool, missing KVM, build failure, guest failure, timeout, or missing evidence is an
# explicit FAIL, never a skip. Temporary trees live outside the repository and are removed by the
# cleanup trap.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"

run_tmp=""
vm_root=""
vm_process=""

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ -n "$vm_process" ] && kill -0 "$vm_process" 2>/dev/null; then
    kill -TERM "$vm_process" 2>/dev/null || true
    wait "$vm_process" 2>/dev/null || true
  fi
  if [ -n "$vm_root" ]; then
    local proc pid cmd
    for proc in /proc/[0-9]*; do
      pid="${proc##*/}"
      [ "$pid" = "$$" ] && continue
      [ "$pid" = "$PPID" ] && continue
      [ -r "$proc/cmdline" ] || continue
      cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
      [ -n "$cmd" ] || continue
      case "$cmd" in
        *"$vm_root"*) kill -TERM "$pid" 2>/dev/null || true ;;
      esac
    done
    sleep 0.2
    for proc in /proc/[0-9]*; do
      pid="${proc##*/}"
      [ "$pid" = "$$" ] && continue
      [ "$pid" = "$PPID" ] && continue
      [ -r "$proc/cmdline" ] || continue
      cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
      [ -n "$cmd" ] || continue
      case "$cmd" in
        *"$vm_root"*) kill -KILL "$pid" 2>/dev/null || true ;;
      esac
    done
  fi
  if [ -n "$run_tmp" ] || [ -n "$vm_root" ]; then
    local base line fields mp
    for base in "$run_tmp" "$vm_root"; do
      [ -n "$base" ] || continue
      while IFS= read -r line; do
        read -r -a fields <<< "$line"
        mp="${fields[4]:-}"
        case "$mp" in
          "$base"/*)
            if [ -d "$mp" ]; then
              fusermount3 -u -z -- "$mp" >/dev/null 2>&1 || true
            fi
            ;;
        esac
      done < /proc/self/mountinfo
    done
  fi
  if [ -n "$run_tmp" ] && [ -d "$run_tmp" ]; then
    rm -rf "$run_tmp"
  fi
  if [ -n "$vm_root" ] && [ -d "$vm_root" ]; then
    rm -rf "$vm_root"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if ! command -v lake >/dev/null 2>&1; then
  if command -v nix >/dev/null 2>&1; then
    exec nix develop "path:$root" -c bash "$script_dir/run.sh" "$@"
  fi
  echo "FAIL tests/writable-mounted/run.sh: lake is unavailable and nix is unavailable" >&2
  exit 1
fi

if [ "$#" -ne 0 ]; then
  echo "usage: tests/writable-mounted/run.sh" >&2
  exit 2
fi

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

build_writable_projection() {
  (cd "$root/examples/writable-projection" && lake build)
}

build_device_package() {
  (cd "$root/packages/leanin-fuse-device" && lake build)
}

build_writable_mounted_package() {
  (cd "$root/tests/writable-mounted" && lake build)
}

host_evidence() {
  local log rc pattern
  run_tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-writable-mounted-gate.XXXXXX")" ||
    {
      echo "FAIL host evidence: mktemp failed" >&2
      return 1
    }
  log="$run_tmp/host.log"
  host_reports_dir="$run_tmp/host-reports"
  mkdir -p "$host_reports_dir" ||
    {
      echo "FAIL host evidence: cannot create $host_reports_dir" >&2
      return 1
    }
  LEANIN_FUSE_WRITABLE_MOUNTED_EVIDENCE_DIR="$host_reports_dir" \
    bash "$script_dir/host_suite.sh" > "$log"
  rc=$?
  cat "$log"
  if [ "$rc" -ne 0 ]; then
    return "$rc"
  fi
  for pattern in \
    '^ok writable-mounted-host: namespace op=rename2 ' \
    '^ok writable-mounted-host: metadata-snapshot ' \
    '^ok writable-mounted-host: perm-policy ' \
    '^ok writable-mounted-host: error op=fetch-missing ' \
    '^ok writable-mounted-host: concurrent ' \
    '^ok writable-mounted-host: invalidate-scope ' \
    '^ok writable-mounted-host-faults: READY ' \
    '^ok writable-mounted-host-faults: fault op=put ' \
    '^ok writable-mounted-host-faults: fault op=cache-dir ' \
    '^ok writable-mounted-host-faults: fault op=delete ' \
    '^ok writable-mounted-host-faults: fault op=move ' \
    '^ok writable-mounted-host-faults: DONE status=ok cleanUnmount=ok ' \
    '^ok writable-mounted-host-backing: READY ' \
    '^ok writable-mounted-host-backing: backing-read-open path=data/blob mode=(blocked|privileged) ' \
    '^ok writable-mounted-host-backing: backing-invalidate path=data/blob ' \
    '^ok writable-mounted-host-backing: backing-open path=data/blob mode=write-intent ' \
    '^ok writable-mounted-host-backing: backing-write op=overwrite ' \
    '^ok writable-mounted-host-backing: backing-write op=append ' \
    '^ok writable-mounted-host-backing: backing-write op=truncate ' \
    '^ok writable-mounted-host-backing: backing-continued op=userspace-write ' \
    '^ok writable-mounted-host-backing: backing-continued op=namespace ' \
    '^ok writable-mounted-host-backing: STATS .*activeEntries=0 activeHandles=0 ' \
    '^ok writable-mounted-host-backing: DONE status=ok cleanUnmount=ok ' \
    '^ok writable-mounted-host-backing: clean-unmount mountpoint=.+ gone=1$' \
    '^ok writable-mounted-host-backing: suite complete$' \
    '^ok writable-mounted-host: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ pump=leanin-iosource scope=projection-userspace op=write phase=latency ' \
    '^ok writable-mounted-host: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ pump=leanin-iosource scope=projection-userspace op=write phase=throughput .* rateMiBps=[0-9]+\.[0-9]{3}$' \
    '^ok writable-mounted-host: passthrough evidence verified$'; do
    if ! grep -Eq -- "$pattern" "$log"; then
      echo "FAIL host evidence: missing required evidence matching ${pattern}" >&2
      return 1
    fi
  done
  return 0
}

host_passthrough_evidence() {
  local log="$run_tmp/host.log" pattern
  if [ -z "$run_tmp" ] || [ ! -f "$log" ]; then
    echo "FAIL host passthrough evidence: host evidence log is unavailable" >&2
    return 1
  fi
  for pattern in \
    '^ok writable-mounted-host-passthrough: READY ' \
    '^ok writable-mounted-host-passthrough: backing-write-open path=backing\.txt mode=(blocked|privileged) ' \
    '^ok writable-mounted-host-passthrough: virtual-read path=virtual\.txt bytes=[0-9]+ exact=1$' \
    '^ok writable-mounted-host-passthrough: virtual-write op=overwrite path=virtual\.txt bytes=[0-9]+ exact=1$' \
    '^ok writable-mounted-host-passthrough: virtual-write op=append path=virtual\.txt bytes=[0-9]+ exact=1$' \
    '^ok writable-mounted-host-passthrough: virtual-write op=truncate path=virtual\.txt bytes=8 exact=1$' \
    '^ok writable-mounted-host-passthrough: virtual-write op=fsync path=passthrough-fsync\.bin bytes=4096 exact=1$' \
    '^ok writable-mounted-host-passthrough: virtual-namespace op=mkdir ' \
    '^ok writable-mounted-host-passthrough: virtual-namespace op=rename ' \
    '^ok writable-mounted-host-passthrough: virtual-namespace op=unlink ' \
    '^ok writable-mounted-host-passthrough: virtual-namespace op=rmdir ' \
    '^ok writable-mounted-host-passthrough: STATS .*activeEntries=0 activeHandles=0 ' \
    '^ok writable-mounted-host-passthrough: DONE status=ok cleanUnmount=ok ' \
    '^ok writable-mounted-host-passthrough: clean-unmount mountpoint=.+ gone=1$' \
    '^ok writable-mounted-host-passthrough: suite complete$' \
    '^ok writable-mounted-host-passthrough: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ pump=leanin-iosource scope=passthrough-virtual op=write phase=latency ' \
    '^ok writable-mounted-host-passthrough: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ pump=leanin-iosource scope=passthrough-virtual op=write phase=throughput .* rateMiBps=[0-9]+\.[0-9]{3}$' \
    '^ok writable-mounted-host: passthrough evidence verified$'; do
    if ! grep -Eq -- "$pattern" "$log"; then
      echo "FAIL host passthrough evidence: missing required evidence matching ${pattern}" >&2
      return 1
    fi
  done
  if grep -Eq '^ok writable-mounted-host-passthrough: backing-write-open path=backing\.txt mode=blocked ' "$log"; then
    if grep -Eq '^ok [^:]*: METRIC .* scope=kernel-passthrough ' "$log"; then
      echo "FAIL host passthrough evidence: blocked host path emitted kernel-passthrough METRIC" >&2
      return 1
    fi
  fi
  return 0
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
  echo "FAIL vm: ${name}='${value}' (expected numeric >= ${min})" >&2
  return 1
}

num_eq() {
  local name="$1" value="$2" expected="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value == expected )); then
    return 0
  fi
  echo "FAIL vm: ${name}='${value}' (expected ${expected})" >&2
  return 1
}

stage_shared_libs() {
  local server="$1"
  local dest="$2"
  local line name dest_name path found dir libc_path loader seen=0
  local leanin_lib="$root/tests/writable-mounted/.lake/packages/leanin/.lake/build/lib"
  local core_lib="$root/tests/writable-mounted/.lake/packages/leanin/leanin-core/.lake/build/lib"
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
  local server="$root/tests/writable-mounted/.lake/build/bin/leanin-fuse-writable-mounted"
  local flake="$script_dir/vm"
  local guest_test="$script_dir/vm/guest_test.sh"
  local share vm_tmp vm_build_err vm_log vm vm_runner runner_glob
  local start_time end_time elapsed vm_rc status guest_log report
  local line stats_line value

  command -v nix >/dev/null 2>&1 ||
    { echo "FAIL vm: nix is required to build and run the NixOS VM" >&2; return 1; }
  if [ ! -e /dev/kvm ]; then
    echo "FAIL vm: /dev/kvm is missing; privileged KVM is required (no TCG fallback)" >&2
    return 1
  fi
  if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
    echo "FAIL vm: /dev/kvm is not accessible; privileged KVM is required (no TCG fallback)" >&2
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
  if [ ! -f "$guest_test" ]; then
    echo "FAIL vm: guest runner is missing at $guest_test" >&2
    return 1
  fi
  if [ ! -f "$script_dir/client_driver.py" ]; then
    echo "FAIL vm: client_driver.py is missing under $script_dir" >&2
    return 1
  fi

  vm_root="$(mktemp -d /tmp/wmvm.XXXXXX)" ||
    { echo "FAIL vm: mktemp failed" >&2; return 1; }
  share="$vm_root/s"
  vm_tmp="$vm_root/t"
  vm_build_err="$vm_root/vm_build.err"
  vm_log="$vm_root/vm.log"
  mkdir -p "$share/lib" "$vm_tmp" ||
    { echo "FAIL vm: cannot create temporary staging directories" >&2; return 1; }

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

  cp -f "$server" "$share/leanin-fuse-writable-mounted" ||
    { echo "FAIL vm staging: copying server failed" >&2; return 1; }
  chmod +x "$share/leanin-fuse-writable-mounted" ||
    { echo "FAIL vm staging: chmod server failed" >&2; return 1; }
  cp -f "$script_dir/client_driver.py" "$share/client_driver.py" ||
    { echo "FAIL vm staging: copying client_driver.py failed" >&2; return 1; }
  cp -f "$guest_test" "$share/guest_test.sh" ||
    { echo "FAIL vm staging: copying guest_test.sh failed" >&2; return 1; }
  chmod +x "$share/guest_test.sh" ||
    { echo "FAIL vm staging: chmod guest_test.sh failed" >&2; return 1; }
  stage_shared_libs "$server" "$share/lib" || return 1
  rm -f "$share/status" "$share/guest.log" "$share/report" "$share/report.faults" \
    "$share/report.backing" "$share/report.passthrough" "$share/report.credentials" \
    "$share/server.log" "$share/server.log.faults" "$share/server.log.backing" \
    "$share/server.log.passthrough" "$share/server.log.credentials"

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
  guest_log="$share/guest.log"

  if [ "$vm_rc" -ne 0 ]; then
    echo "FAIL vm: VM runner exited $vm_rc after ${elapsed}s" >&2
    tail -n 120 "$vm_log" >&2 || true
    if [ -f "$guest_log" ]; then
      echo "--- guest log (tail) ---" >&2
      tail -n 200 "$guest_log" >&2 || true
    fi
    return 1
  fi
  if [ ! -f "$share/status" ]; then
    echo "FAIL vm: guest status file $share/status is missing" >&2
    if [ -f "$guest_log" ]; then tail -n 200 "$guest_log" >&2 || true; fi
    return 1
  fi
  status="$(tr -d ' \r\n' < "$share/status" || true)"
  if [ "$status" != "0" ]; then
    echo "FAIL vm: guest status '$status' (expected 0)" >&2
    if [ -f "$guest_log" ]; then tail -n 200 "$guest_log" >&2 || true; fi
    return 1
  fi
  if [ ! -f "$guest_log" ]; then
    echo "FAIL vm: guest log $guest_log is missing" >&2
    return 1
  fi

  for pattern in \
    '^GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)$' \
    '^GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y$' \
    '^GUEST-DEVICE /dev/fuse char=1$' \
    '^GUEST-MODULE fuse loaded=1$' \
    '^GUEST-PREFLIGHT server-usage-rc=2$' \
    '^GUEST-LIBS staged=[0-9]+ loader=/tmp/.*ld-linux-x86-64\.so\.2$' \
    '^GUEST-PASS writable-vm$'; do
    if ! grep -Eq -- "$pattern" "$guest_log"; then
      echo "FAIL vm: guest log lacks required marker matching ${pattern}" >&2
      return 1
    fi
  done

  local label
  for label in writable-vm writable-vm-faults writable-vm-backing writable-vm-passthrough writable-vm-credentials; do
    grep -Eq "^ok ${label}: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=/tmp/.*$" "$guest_log" ||
      { echo "FAIL vm: READY evidence line missing for ${label}" >&2; return 1; }
    grep -Eq "^ok ${label}: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=/tmp/.*$" "$guest_log" ||
      { echo "FAIL vm: DONE evidence line missing for ${label}" >&2; return 1; }
    grep -Eq "^ok ${label}: clean-unmount mountpoint=/tmp/.* gone=1$" "$guest_log" ||
      { echo "FAIL vm: clean-unmount evidence line missing for ${label}" >&2; return 1; }
    grep -Eq "^ok ${label}: suite complete$" "$guest_log" ||
      { echo "FAIL vm: suite completion evidence line missing for ${label}" >&2; return 1; }
  done

  grep -Eq '^ok writable-vm-backing: backing-read-open path=data/blob mode=privileged bytes=64 exact=1 opensBacking-delta=2 kernelOpens-delta=2 kernelCloses-delta=2 registerFailures-delta=0 readsBacking-delta=0 cache=exact remote=exact$' "$guest_log" ||
    { echo "FAIL vm: privileged backing read-open evidence line missing" >&2; return 1; }
  grep -Eq '^ok writable-vm-backing: STATS .*activeEntries=0 activeHandles=0 ' "$guest_log" ||
    { echo "FAIL vm: backing STATS evidence line missing" >&2; return 1; }
  stats_line="$(grep -m1 '^ok writable-vm-backing: STATS ' "$guest_log" || true)"
  [ -n "$stats_line" ] || { echo "FAIL vm: backing STATS line is unavailable" >&2; return 1; }
  num_ge "backing opensBacking" "$(field_value opensBacking "$stats_line")" 1 || return 1
  num_ge "backing kernelOpens" "$(field_value kernelOpens "$stats_line")" 1 || return 1
  num_eq "backing kernelCloses" "$(field_value kernelCloses "$stats_line")" \
    "$(field_value kernelOpens "$stats_line")" || return 1
  num_eq "backing registerFailures" "$(field_value registerFailures "$stats_line")" 0 || return 1
  num_eq "backing readsBacking" "$(field_value readsBacking "$stats_line")" 0 || return 1

  grep -Eq '^ok writable-vm-passthrough: backing-write-open path=backing\.txt mode=privileged patch=12 host-exact=1 mounted-exact=1$' "$guest_log" ||
    { echo "FAIL vm: privileged passthrough kernel write evidence line missing" >&2; return 1; }
  for pattern in \
    '^ok writable-vm-passthrough: virtual-write op=overwrite path=virtual\.txt bytes=18 exact=1$' \
    '^ok writable-vm-passthrough: virtual-write op=append path=virtual\.txt bytes=40 exact=1$' \
    '^ok writable-vm-passthrough: virtual-write op=truncate path=virtual\.txt bytes=8 exact=1$' \
    '^ok writable-vm-passthrough: virtual-write op=fsync path=passthrough-fsync\.bin bytes=4096 exact=1$' \
    '^ok writable-vm-passthrough: virtual-namespace op=mkdir ' \
    '^ok writable-vm-passthrough: virtual-namespace op=rename ' \
    '^ok writable-vm-passthrough: virtual-namespace op=unlink ' \
    '^ok writable-vm-passthrough: virtual-namespace op=rmdir ' \
    '^ok writable-vm-passthrough: STATS .*activeEntries=0 activeHandles=0 '; do
    grep -Eq -- "$pattern" "$guest_log" ||
      { echo "FAIL vm: passthrough evidence missing matching ${pattern}" >&2; return 1; }
  done
  stats_line="$(grep -m1 '^ok writable-vm-passthrough: STATS ' "$guest_log" || true)"
  [ -n "$stats_line" ] || { echo "FAIL vm: passthrough STATS line is unavailable" >&2; return 1; }
  for spec in \
    "writable-vm:projection-userspace:latency" \
    "writable-vm:projection-userspace:throughput" \
    "writable-vm-passthrough:passthrough-virtual:latency" \
    "writable-vm-passthrough:passthrough-virtual:throughput" \
    "writable-vm-passthrough:kernel-passthrough:latency" \
    "writable-vm-passthrough:kernel-passthrough:throughput"; do
    IFS=':' read -r ml ms mp <<< "$spec"
    if [ "$mp" = "latency" ]; then
      metric_pattern="^ok ${ml}: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+(\\.[0-9]+)+ protocol=7\\.[0-9]+ pump=leanin-iosource scope=${ms} op=write phase=latency count=[0-9]+ bytes=[0-9]+ elapsedNs=[0-9]+ minNs=[0-9]+ p50Ns=[0-9]+ p95Ns=[0-9]+ p99Ns=[0-9]+ maxNs=[0-9]+\$"
    else
      metric_pattern="^ok ${ml}: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+(\\.[0-9]+)+ protocol=7\\.[0-9]+ pump=leanin-iosource scope=${ms} op=write phase=throughput count=[0-9]+ bytes=[0-9]+ elapsedNs=[0-9]+ rateMiBps=[0-9]+\\.[0-9]{3}\$"
    fi
    metric_count="$(grep -Ec -- "$metric_pattern" "$guest_log" 2>/dev/null || true)"
    [ "$metric_count" = "1" ] ||
      { echo "FAIL vm: METRIC ${ml} scope=${ms} phase=${mp} count=${metric_count} (expected 1)" >&2; return 1; }
  done
  num_ge "passthrough opensBacking" "$(field_value opensBacking "$stats_line")" 1 || return 1
  num_ge "passthrough opensBackingWritable" "$(field_value opensBackingWritable "$stats_line")" 1 || return 1
  num_ge "passthrough kernelOpens" "$(field_value kernelOpens "$stats_line")" 1 || return 1
  num_eq "passthrough kernelCloses" "$(field_value kernelCloses "$stats_line")" \
    "$(field_value kernelOpens "$stats_line")" || return 1
  num_eq "passthrough registerFailures" "$(field_value registerFailures "$stats_line")" 0 || return 1
  num_eq "passthrough backingWriteRefusals" "$(field_value backingWriteRefusals "$stats_line")" 0 || return 1
  num_eq "passthrough readsBacking" "$(field_value readsBacking "$stats_line")" 0 || return 1

  for pattern in \
    '^ok writable-vm-credentials: perm-base path=perm\.txt bytes=36 exact=1$' \
    '^ok writable-vm-credentials: cred-owner user=uid1000/gid100 role=owner mode=416 read=ok write=ok bytes=36 remote=exact cache=exact$' \
    '^ok writable-vm-credentials: cred-group user=uid2000/gid200 role=group mode=416 read=ok write-errno=13 deniedOpens-delta=[1-9][0-9]* permissionRefusals-delta=[1-9][0-9]* remote=unchanged cache=unchanged$' \
    '^ok writable-vm-credentials: cred-other user=uid3001/gid3001 role=other mode=416 read-errno=13 write-errno=13 deniedOpens-delta=[1-9][0-9]* permissionRefusals-delta=[1-9][0-9]* remote=unchanged cache=unchanged$' \
    '^ok writable-vm-credentials: cred-policy-deny policy=deny fresh-errno=1 pinned=1 remote=unchanged cache=unchanged$' \
    '^ok writable-vm-credentials: cred-policy-allow user=uid3001/gid3001 read=ok bytes=36 exact=1$' \
    '^ok writable-vm-credentials: cred-policy-restore role=other read-errno=13 policy=mode$' \
    '^ok writable-vm-credentials: cred-remap-other user=uid1000/gid100 role=other mode=304 read-errno=13 write-errno=13 remote=unchanged cache=unchanged$' \
    '^ok writable-vm-credentials: cred-remap-owner user=uid2000/gid200 role=owner mode=304 read=ok write-errno=13 remote=unchanged cache=unchanged$' \
    '^ok writable-vm-credentials: cred-remap-group user=uid3001/gid3001 role=group mode=304 read=ok write=ok bytes=36 remote=exact cache=exact$' \
    '^ok writable-vm-credentials: cred-restore mode=420 read-exact=1$'; do
    grep -Eq -- "$pattern" "$guest_log" ||
      { echo "FAIL vm: multi-credential evidence missing matching ${pattern}" >&2; return 1; }
  done
  stats_line="$(grep -m1 '^ok writable-vm-credentials: STATS ' "$guest_log" || true)"
  [ -n "$stats_line" ] || { echo "FAIL vm: credentials STATS line is unavailable" >&2; return 1; }
  num_eq "credentials activeEntries" "$(field_value activeEntries "$stats_line")" 0 || return 1
  num_eq "credentials activeHandles" "$(field_value activeHandles "$stats_line")" 0 || return 1
  num_ge "credentials permissionRefusals" "$(field_value permissionRefusals "$stats_line")" 1 || return 1

  for report in "$share/report" "$share/report.faults" "$share/report.backing" \
                "$share/report.passthrough" "$share/report.credentials"; do
    [ -f "$report" ] || { echo "FAIL vm: report $report is missing" >&2; return 1; }
    grep -Eq '^READY pid=[0-9]+ mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable mountpoint=/tmp/.* pump=leanin-iosource$' "$report" ||
      { echo "FAIL vm: report $report READY line missing or malformed" >&2; return 1; }
    grep -Eq '^STATS pid=[0-9]+ ' "$report" ||
      { echo "FAIL vm: report $report STATS line missing" >&2; return 1; }
    grep -Eq '^DONE pid=[0-9]+ status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=/tmp/.*$' "$report" ||
      { echo "FAIL vm: report $report DONE line missing or malformed" >&2; return 1; }
    if grep -Eq '^BLOCKED ' "$report"; then
      echo "FAIL vm: privileged VM report $report emitted a BLOCKED line" >&2
      return 1
    fi
    if grep -Eq '^ERROR-DETAIL ' "$report"; then
      echo "FAIL vm: privileged VM report $report emitted an ERROR-DETAIL line" >&2
      return 1
    fi
  done
  for report in "$share/report.backing" "$share/report.passthrough"; do
    stats_line="$(grep -m1 '^STATS pid=' "$report" || true)"
    [ -n "$stats_line" ] || { echo "FAIL vm: report $report has no STATS line" >&2; return 1; }
    num_eq "report $(basename "$report") registerFailures" \
      "$(field_value registerFailures "$stats_line")" 0 || return 1
    num_ge "report $(basename "$report") opensBacking" \
      "$(field_value opensBacking "$stats_line")" 1 || return 1
    num_ge "report $(basename "$report") kernelOpens" \
      "$(field_value kernelOpens "$stats_line")" 1 || return 1
    num_eq "report $(basename "$report") kernelCloses" \
      "$(field_value kernelCloses "$stats_line")" \
      "$(field_value kernelOpens "$stats_line")" || return 1
  done

  echo "--- guest evidence ---"
  grep -E '^GUEST-KERNEL-CONFIG |^GUEST-DEVICE |^GUEST-MODULE |^GUEST-PREFLIGHT |^GUEST-LIBS |^GUEST-PASS ' "$guest_log" || true
  grep -E '^ok writable-vm[^:]*: (backing-read-open|backing-write-open|cred-owner|cred-group|cred-other|cred-policy-deny|cred-remap-other|cred-remap-owner|cred-remap-group)' "$guest_log" |
    sed -E 's/^ok (writable-vm[^:]*): /vm-session \1 /' || true
  grep -E '^ok writable-vm[^:]*: METRIC ' "$guest_log" |
    sed -E 's/^ok (writable-vm[^:]*): /vm-session \1 /' || true
  echo "--- report evidence ---"
  grep -E '^(READY|STATS|DONE) ' "$share/report.backing" "$share/report.passthrough" "$share/report.credentials" || true

  echo "ok vm: guest status=0 elapsed=${elapsed}s"
  echo "ok vm: privileged projection kernel read passthrough opensBacking/kernelOpens asserted"
  echo "ok vm: privileged passthrough kernel write bytes exact and STATS asserted"
  echo "ok vm: multi-credential permissions owner/group/other transitions asserted"
  return 0
}

run_step "build writable-projection example" build_writable_projection
run_step "build leanin-fuse-device package" build_device_package
run_step "build writable-mounted package" build_writable_mounted_package
run_step "host projection evidence" host_evidence
run_step "host passthrough evidence" host_passthrough_evidence
run_step "privileged VM passthrough" vm_suite

scope_audit_step() {
  local host_log guest_log report
  local reports=()
  if [ -z "$run_tmp" ] || [ ! -f "$run_tmp/host.log" ]; then
    echo "FAIL scope audit: host evidence log is unavailable" >&2
    return 1
  fi
  if [ -z "$vm_root" ] || [ ! -f "$vm_root/s/guest.log" ]; then
    echo "FAIL scope audit: guest evidence log is unavailable" >&2
    return 1
  fi
  if [ ! -f "$script_dir/scope_audit.sh" ]; then
    echo "FAIL scope audit: scope_audit.sh is unavailable" >&2
    return 1
  fi
  host_log="$run_tmp/host.log"
  guest_log="$vm_root/s/guest.log"
  reports=(
    "$run_tmp/host-reports/report"
    "$run_tmp/host-reports/report.faults"
    "$run_tmp/host-reports/report.backing"
    "$run_tmp/host-reports/report.passthrough"
    "$vm_root/s/report"
    "$vm_root/s/report.faults"
    "$vm_root/s/report.backing"
    "$vm_root/s/report.passthrough"
    "$vm_root/s/report.credentials"
  )
  for report in "${reports[@]}"; do
    if [ ! -f "$report" ]; then
      echo "FAIL scope audit: report $report is unavailable" >&2
      return 1
    fi
  done
  bash "$script_dir/scope_audit.sh" || return 1
  bash "$script_dir/scope_audit.sh" --runtime "$host_log" "$guest_log" "${reports[@]}"
}

run_step "scope audit" scope_audit_step

if [ "$failed" -ne 0 ]; then
  echo "FAIL tests/writable-mounted/run.sh"
  exit 1
fi
echo "ok tests/writable-mounted/run.sh"
exit 0
