#!/usr/bin/env bash
# Self-contained mounted extended-operation verification gate.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/extended-mounted/run.sh
# If `lake` is absent the script re-executes itself through `nix develop "path:<root>"`.
#
# Steps (each prints `ok <step>` or `FAIL <step>`; the script exits 0 only when every step passes):
#   1. build prerequisites and the mounted server (`examples/writable-projection`,
#      `packages/leanin-fuse-device`, `tests/extended-mounted`);
#   2. host projection evidence: run `host_suite.sh` (which wraps itself in `unshare -Urm` when
#      unprivileged and requires the projection suite evidence lines);
#   3. host passthrough evidence: check the relayed passthrough suite evidence lines and report
#      from the same host run;
#   4. privileged NixOS QEMU VM: require accessible `/dev/kvm`, build the nested VM flake under
#      `tests/extended-mounted/vm`, stage the server/driver/guest runner/libraries into
#      `SHARED_DIR`, run the generated VM runner under a host watchdog with `LD_LIBRARY_PATH`
#      unset, and require guest status 0, kernel-config/module/device markers, privileged kernel
#      read/write passthrough evidence, multi-credential permission evidence, METRIC lines,
#      STATS/DONE, and clean unmount;
#   5. scope audit: run `scope_audit.sh` in static mode and then in `--runtime` mode over the
#      host log, guest log, and the five host/guest server reports while the temporary trees are
#      still present, and require unchanged repository status and no Python bytecode under the
#      package.
# Any missing tool, missing KVM, build failure, host failure, guest failure, timeout, or missing
# evidence is an explicit FAIL, never a skip. Temporary trees live outside the repository and are
# removed by the cleanup trap.
set -u
export PYTHONDONTWRITEBYTECODE=1

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"

run_tmp=""
host_log=""
host_reports=""
vm_root=""
vm_process=""
repo_status_before=""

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
  rm -rf "$script_dir/__pycache__"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if ! command -v lake >/dev/null 2>&1; then
  if command -v nix >/dev/null 2>&1; then
    exec env PYTHONDONTWRITEBYTECODE=1 nix develop "path:$root" -c bash "$script_dir/run.sh" "$@"
  fi
  echo "FAIL tests/extended-mounted/run.sh: lake is unavailable and nix is unavailable" >&2
  exit 1
fi

if [ "$#" -ne 0 ]; then
  echo "usage: tests/extended-mounted/run.sh" >&2
  exit 2
fi

repo_status_before="$(git -C "$root" status --porcelain=v1 -uall 2>/dev/null || true)"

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

build_extended_mounted_package() {
  (cd "$root/tests/extended-mounted" && lake build)
}

host_projection_evidence() {
  local log rc report pattern
  run_tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-extended-mounted-gate.XXXXXX")" ||
    {
      echo "FAIL host projection evidence: mktemp failed" >&2
      return 1
    }
  host_log="$run_tmp/host.log"
  host_reports="$run_tmp/host-reports"
  mkdir -p "$host_reports" ||
    {
      echo "FAIL host projection evidence: cannot create $host_reports" >&2
      return 1
    }
  LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR="$host_reports" \
    bash "$script_dir/host_suite.sh" > "$host_log" 2>&1
  rc=$?
  cat "$host_log"
  if [ "$rc" -ne 0 ]; then
    echo "FAIL host projection evidence: host_suite.sh exited $rc" >&2
    return 1
  fi
  log="$host_log"
  report="$host_reports/report.projection"
  if [ ! -f "$report" ]; then
    echo "FAIL host projection evidence: projection server report is missing at $report" >&2
    return 1
  fi
  for pattern in \
    '^ok extended-mounted-host: projection evidence verified$' \
    '^ok extended-mounted-host-projection: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=.+$' \
    '^ok extended-mounted-host-projection: readdirplus path=/ext exact=1 attrs=exact$' \
    '^ok extended-mounted-host-projection: fixture path=data/backing\.bin size=262144 mode=438$' \
    '^ok extended-mounted-host-projection: statx path=ext/mutable\.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact$' \
    '^ok extended-mounted-host-projection: backing-read-open path=data/backing\.bin mode=(blocked|privileged) ' \
    '^ok extended-mounted-host-projection: perm-readonly path=ext/readonly\.txt ' \
    '^ok extended-mounted-host-projection: perm-mode path=ext/perm-0444\.txt ' \
    '^ok extended-mounted-host-projection: perm-policy path=ext/deny\.txt ' \
    '^ok extended-mounted-host-projection: perm-dir path=ext/dir-0555 ' \
    '^ok extended-mounted-host-projection: refusal-state ' \
    '^ok extended-mounted-host-projection: symlink path=ext/xe-link ' \
    '^ok extended-mounted-host-projection: hardlink path=ext/xe-hard ' \
    '^ok extended-mounted-host-projection: mknod path=ext/xe-mknod ' \
    '^ok extended-mounted-host-projection: fsyncdir paths=root,ext ok=1$' \
    '^ok extended-mounted-host-projection: xattr path=ext/xt-xattr ' \
    '^ok extended-mounted-host-projection: xattr-link path=ext/xt-xshare ' \
    '^ok extended-mounted-host-projection: fallocate path=ext/xt-falloc\.bin ' \
    '^ok extended-mounted-host-projection: copy-file-range ' \
    '^ok extended-mounted-host-projection: lseek path=ext/xt-lseek\.bin ' \
    '^ok extended-mounted-host-projection: STATS .*readdirplus=[1-9][0-9]* .*readlink=[1-9][0-9]* .*getxattr=[1-9][0-9]* .*listxattr=[1-9][0-9]* .*statx=[1-9][0-9]* .*lseek=[1-9][0-9]* .*fsyncdir=[1-9][0-9]* .*symlink=[1-9][0-9]* .*link=[1-9][0-9]* .*mknod=[1-9][0-9]* .*setxattr=[1-9][0-9]* .*removexattr=[1-9][0-9]* .*fallocate=[1-9][0-9]* .*copy_file_range=[1-9][0-9]* ' \
    '^ok extended-mounted-host-projection: STATS .*activeEntries=0 activeHandles=0 ' \
    '^ok extended-mounted-host-projection: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=.+$' \
    '^ok extended-mounted-host-projection: clean-unmount mountpoint=.+ gone=1$' \
    '^ok extended-mounted-host-projection: suite complete$'; do
    if ! grep -Eq -- "$pattern" "$log"; then
      echo "FAIL host projection evidence: missing required evidence matching ${pattern}" >&2
      return 1
    fi
  done
  if grep -Eq '^FAIL ' "$log"; then
    echo "FAIL host projection evidence: host log contains a FAIL line" >&2
    return 1
  fi
  if grep -Eq '^(BLOCKED|ERROR) ' "$log"; then
    echo "FAIL host projection evidence: host log contains a raw BLOCKED or ERROR line" >&2
    return 1
  fi
  if ! grep -Eq '^READY ' "$report" || ! grep -Eq '^STATS ' "$report" ||
     ! grep -Eq '^DONE pid=[0-9]+ status=ok cleanUnmount=ok ' "$report"; then
    echo "FAIL host projection evidence: report $report lacks READY/STATS/DONE(status=ok cleanUnmount=ok)" >&2
    return 1
  fi
  return 0
}

host_passthrough_evidence() {
  local log report pattern
  log="$host_log"
  if [ -z "$log" ] || [ ! -f "$log" ]; then
    echo "FAIL host passthrough evidence: host log is missing from the projection step" >&2
    return 1
  fi
  report="$host_reports/report.passthrough"
  if [ ! -f "$report" ]; then
    echo "FAIL host passthrough evidence: passthrough server report is missing at $report" >&2
    return 1
  fi
  for pattern in \
    '^ok extended-mounted-host: passthrough evidence verified$' \
    '^ok extended-mounted-host-passthrough: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=.+$' \
    '^ok extended-mounted-host-passthrough: readdirplus path=/ext exact=1 attrs=exact$' \
    '^ok extended-mounted-host-passthrough: fixture path=backing\.txt size=262144 mode=438$' \
    '^ok extended-mounted-host-passthrough: statx path=ext/mutable\.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact$' \
    '^ok extended-mounted-host-passthrough: backing-write-open path=backing\.txt mode=(blocked|privileged) ' \
    '^ok extended-mounted-host-passthrough: perm-readonly path=ext/readonly\.txt ' \
    '^ok extended-mounted-host-passthrough: perm-mode path=ext/perm-0444\.txt ' \
    '^ok extended-mounted-host-passthrough: perm-policy path=ext/deny\.txt ' \
    '^ok extended-mounted-host-passthrough: perm-dir path=ext/dir-0555 ' \
    '^ok extended-mounted-host-passthrough: refusal-state ' \
    '^ok extended-mounted-host-passthrough: symlink path=ext/xe-link ' \
    '^ok extended-mounted-host-passthrough: hardlink path=ext/xe-hard ' \
    '^ok extended-mounted-host-passthrough: mknod path=ext/xe-mknod ' \
    '^ok extended-mounted-host-passthrough: fsyncdir paths=root,ext ok=1$' \
    '^ok extended-mounted-host-passthrough: xattr path=ext/xt-xattr ' \
    '^ok extended-mounted-host-passthrough: xattr-link path=ext/xt-xshare ' \
    '^ok extended-mounted-host-passthrough: fallocate path=ext/xt-falloc\.bin ' \
    '^ok extended-mounted-host-passthrough: copy-file-range ' \
    '^ok extended-mounted-host-passthrough: lseek path=ext/xt-lseek\.bin ' \
    '^ok extended-mounted-host-passthrough: STATS .*readdirplus=[1-9][0-9]* .*readlink=[1-9][0-9]* .*getxattr=[1-9][0-9]* .*listxattr=[1-9][0-9]* .*statx=[1-9][0-9]* .*lseek=[1-9][0-9]* .*fsyncdir=[1-9][0-9]* .*symlink=[1-9][0-9]* .*link=[1-9][0-9]* .*mknod=[1-9][0-9]* .*setxattr=[1-9][0-9]* .*removexattr=[1-9][0-9]* .*fallocate=[1-9][0-9]* .*copy_file_range=[1-9][0-9]* ' \
    '^ok extended-mounted-host-passthrough: STATS .*activeEntries=0 activeHandles=0 ' \
    '^ok extended-mounted-host-passthrough: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=.+$' \
    '^ok extended-mounted-host-passthrough: clean-unmount mountpoint=.+ gone=1$' \
    '^ok extended-mounted-host-passthrough: suite complete$'; do
    if ! grep -Eq -- "$pattern" "$log"; then
      echo "FAIL host passthrough evidence: missing required evidence matching ${pattern}" >&2
      return 1
    fi
  done
  if grep -Eq '^FAIL ' "$log"; then
    echo "FAIL host passthrough evidence: host log contains a FAIL line" >&2
    return 1
  fi
  if grep -Eq '^(BLOCKED|ERROR) ' "$log"; then
    echo "FAIL host passthrough evidence: host log contains a raw BLOCKED or ERROR line" >&2
    return 1
  fi
  if ! grep -Eq '^READY ' "$report" || ! grep -Eq '^STATS ' "$report" ||
     ! grep -Eq '^DONE pid=[0-9]+ status=ok cleanUnmount=ok ' "$report"; then
    echo "FAIL host passthrough evidence: report $report lacks READY/STATS/DONE(status=ok cleanUnmount=ok)" >&2
    return 1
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

check_metric_line() {
  local file="$1" label="$2" scope="$3" op="$4" phase="$5" expected_count="$6"
  local expected_bytes="$7" pattern hits
  if [ "$phase" = "latency" ]; then
    pattern="^ok ${label}: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+([.][0-9]+)+ protocol=7[.][0-9]+ pump=leanin-iosource scope=${scope} op=${op} phase=latency count=${expected_count} bytes=${expected_bytes} elapsedNs=[0-9]+ minNs=[0-9]+ p50Ns=[0-9]+ p95Ns=[0-9]+ p99Ns=[0-9]+ maxNs=[0-9]+\$"
  elif [ "$phase" = "throughput" ]; then
    pattern="^ok ${label}: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+([.][0-9]+)+ protocol=7[.][0-9]+ pump=leanin-iosource scope=${scope} op=${op} phase=throughput count=${expected_count} bytes=${expected_bytes} elapsedNs=[0-9]+ rateMiBps=[0-9]+[.][0-9]{3}\$"
  else
    echo "FAIL vm: check_metric_line unknown phase '$phase'" >&2
    return 1
  fi
  hits="$(grep -Ec -- "$pattern" "$file" 2>/dev/null || true)"
  [ "$hits" = "1" ] ||
    {
      echo "FAIL vm: METRIC evidence ${label} scope=${scope} op=${op} phase=${phase} count=${hits} (expected 1)" >&2
      return 1
    }
}

stage_shared_libs() {
  local server="$1"
  local dest="$2"
  local line name dest_name path found dir libc_path loader seen=0
  local leanin_lib="$root/tests/extended-mounted/.lake/packages/leanin/.lake/build/lib"
  local core_lib="$root/tests/extended-mounted/.lake/packages/leanin/leanin-core/.lake/build/lib"
  local device_lib="$root/packages/leanin-fuse-device/.lake/build/lib"
  local package_lib="$root/tests/extended-mounted/.lake/build/lib"
  mkdir -p "$dest" || return 1
  while IFS= read -r line; do
    case "$line" in
      *"=> not found"*)
        name="$(printf '%s\n' "$line" | awk '{print $1}')"
        dest_name="$(basename "$name")"
        found=0
        for dir in "$leanin_lib" "$core_lib" "$device_lib" "$package_lib"; do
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
  libc_path="$(ldd "$server" 2>&1 | awk '/libc[.]so[.]6 => \// {print $3; exit}')"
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
  local server="$root/tests/extended-mounted/.lake/build/bin/leanin-fuse-extended-mounted"
  local flake="$script_dir/vm"
  local guest_test="$script_dir/vm/guest_test.sh"
  local share vm_tmp vm_build_err vm_log vm vm_runner runner_glob
  local start_time end_time elapsed vm_rc status guest_log report label stats_line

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

  vm_root="$(mktemp -d "${TMPDIR:-/tmp}/xmvm.XXXXXX")" ||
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

  cp -f "$server" "$share/leanin-fuse-extended-mounted" ||
    { echo "FAIL vm staging: copying server failed" >&2; return 1; }
  chmod +x "$share/leanin-fuse-extended-mounted" ||
    { echo "FAIL vm staging: chmod server failed" >&2; return 1; }
  cp -f "$script_dir/client_driver.py" "$share/client_driver.py" ||
    { echo "FAIL vm staging: copying client_driver.py failed" >&2; return 1; }
  cp -f "$guest_test" "$share/guest_test.sh" ||
    { echo "FAIL vm staging: copying guest_test.sh failed" >&2; return 1; }
  chmod +x "$share/guest_test.sh" ||
    { echo "FAIL vm staging: chmod guest_test.sh failed" >&2; return 1; }
  stage_shared_libs "$server" "$share/lib" || return 1
  rm -f "$share/status" "$share/guest.log" "$share/report.projection" \
    "$share/report.passthrough" "$share/report.credentials" \
    "$share/server.log.projection" "$share/server.log.passthrough" \
    "$share/server.log.credentials"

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
    '^GUEST-LIBS staged=[0-9]+ loader=/tmp/.*ld-linux-x86-64[.]so[.]2$' \
    '^GUEST-PASS extended-vm$' \
    '^GUEST-EXIT rc=0 status=0$'; do
    if ! grep -Eq -- "$pattern" "$guest_log"; then
      echo "FAIL vm: guest log lacks required marker matching ${pattern}" >&2
      return 1
    fi
  done

  for label in extended-vm-projection extended-vm-passthrough extended-vm-credentials; do
    grep -Eq "^ok ${label}: READY mountTool=fusermount3 mountToolVersion=[0-9]+([.][0-9]+)+ protocol=7[.][0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=/tmp/.*$" "$guest_log" ||
      { echo "FAIL vm: READY evidence line missing for ${label}" >&2; return 1; }
    grep -Eq "^ok ${label}: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+([.][0-9]+)+ protocol=7[.][0-9]+ mountpoint=/tmp/.*$" "$guest_log" ||
      { echo "FAIL vm: DONE evidence line missing for ${label}" >&2; return 1; }
    grep -Eq "^ok ${label}: clean-unmount mountpoint=/tmp/.* gone=1$" "$guest_log" ||
      { echo "FAIL vm: clean-unmount evidence line missing for ${label}" >&2; return 1; }
    grep -Fqx "ok ${label}: suite complete" "$guest_log" ||
      { echo "FAIL vm: suite completion evidence line missing for ${label}" >&2; return 1; }
  done

  grep -Fqx 'ok extended-vm-projection: backing-read-open path=data/backing.bin mode=privileged bytes=262144 exact=1 blocked-lines=0 cache=exact remote=exact' "$guest_log" ||
    { echo "FAIL vm: privileged projection backing-read-open evidence line missing" >&2; return 1; }
  grep -Fqx 'ok extended-vm-passthrough: backing-write-open path=backing.txt mode=privileged patch=12 host-exact=1 mounted-exact=1' "$guest_log" ||
    { echo "FAIL vm: privileged passthrough backing-write-open evidence line missing" >&2; return 1; }
  grep -Fqx 'ok extended-vm-passthrough: backing-write-final pattern=b host-exact=1 mounted-exact=1' "$guest_log" ||
    { echo "FAIL vm: privileged passthrough backing-write-final evidence line missing" >&2; return 1; }
  if grep -Eq '^ok extended-vm-(projection|passthrough): blocker ' "$guest_log"; then
    echo "FAIL vm: privileged VM session emitted a blocker evidence line" >&2
    return 1
  fi

  stats_line="$(grep -m1 '^ok extended-vm-projection: STATS ' "$guest_log" || true)"
  [ -n "$stats_line" ] || { echo "FAIL vm: projection STATS evidence line missing" >&2; return 1; }
  num_ge "projection opensBacking" "$(field_value opensBacking "$stats_line")" 1 || return 1
  num_ge "projection kernelOpens" "$(field_value kernelOpens "$stats_line")" 1 || return 1
  num_eq "projection kernelCloses" "$(field_value kernelCloses "$stats_line")" \
    "$(field_value kernelOpens "$stats_line")" || return 1
  num_eq "projection registerFailures" "$(field_value registerFailures "$stats_line")" 0 || return 1
  num_eq "projection readsBacking" "$(field_value readsBacking "$stats_line")" 0 || return 1
  num_eq "projection activeEntries" "$(field_value activeEntries "$stats_line")" 0 || return 1
  num_eq "projection activeHandles" "$(field_value activeHandles "$stats_line")" 0 || return 1

  stats_line="$(grep -m1 '^ok extended-vm-passthrough: STATS ' "$guest_log" || true)"
  [ -n "$stats_line" ] || { echo "FAIL vm: passthrough STATS evidence line missing" >&2; return 1; }
  num_ge "passthrough opensBacking" "$(field_value opensBacking "$stats_line")" 1 || return 1
  num_ge "passthrough opensBackingWritable" "$(field_value opensBackingWritable "$stats_line")" 1 || return 1
  num_ge "passthrough kernelOpens" "$(field_value kernelOpens "$stats_line")" 1 || return 1
  num_eq "passthrough kernelCloses" "$(field_value kernelCloses "$stats_line")" \
    "$(field_value kernelOpens "$stats_line")" || return 1
  num_eq "passthrough registerFailures" "$(field_value registerFailures "$stats_line")" 0 || return 1
  num_eq "passthrough readsBacking" "$(field_value readsBacking "$stats_line")" 0 || return 1
  num_eq "passthrough backingWriteRefusals" "$(field_value backingWriteRefusals "$stats_line")" 0 || return 1
  num_eq "passthrough activeEntries" "$(field_value activeEntries "$stats_line")" 0 || return 1
  num_eq "passthrough activeHandles" "$(field_value activeHandles "$stats_line")" 0 || return 1

  for line in \
    'ok extended-vm-credentials: cred-owner user=uid1000/gid100 role=owner read=ok write=ok bytes=23 remote=exact cache=exact xattr-set=1 xattr-get=1 xattr-list=1' \
    'ok extended-vm-credentials: cred-policy user=uid1000/gid100 path=cred/policy.txt open-errno=1 setxattr-errno=1 getxattr-errno=1 listxattr-errno=1 removexattr-errno=1 unchanged=1' \
    'ok extended-vm-credentials: cred-owner-namespace user=uid1000/gid100 symlink=ok mknod=ok hardlink=ok fallocate=ok copy-destination=ok cleanup=1' \
    'ok extended-vm-credentials: cred-group user=uid2000/gid100 role=group read=ok getxattr=ok setxattr-errno=13 removexattr-errno=13 open-write-errno=13 fallocate-errno=13 copy-destination-errno=13 namespace-eacces=1' \
    'ok extended-vm-credentials: cred-other user=uid3001/gid3001 role=other read=ok getxattr=ok setxattr-errno=13 removexattr-errno=13 open-write-errno=13 fallocate-errno=13 copy-destination-errno=13 namespace-eacces=1' \
    'ok extended-vm-credentials: cred-denied state=unchanged bytes=unchanged xattrs=unchanged remote=unchanged cache=unchanged' \
    'ok extended-vm-credentials: cred-owner-xattr-remove user=uid1000/gid100 remove=1 get-missing-errno=61'; do
    grep -Fqx -- "$line" "$guest_log" ||
      { echo "FAIL vm: credential evidence line missing: $line" >&2; return 1; }
  done

  stats_line="$(grep -m1 '^ok extended-vm-credentials: STATS ' "$guest_log" || true)"
  [ -n "$stats_line" ] || { echo "FAIL vm: credentials STATS evidence line missing" >&2; return 1; }
  num_eq "credentials activeEntries" "$(field_value activeEntries "$stats_line")" 0 || return 1
  num_eq "credentials activeHandles" "$(field_value activeHandles "$stats_line")" 0 || return 1
  num_ge "credentials permissionRefusals" "$(field_value permissionRefusals "$stats_line")" 1 || return 1
  num_eq "credentials registerFailures" "$(field_value registerFailures "$stats_line")" 0 || return 1
  num_eq "credentials readsBacking" "$(field_value readsBacking "$stats_line")" 0 || return 1

  check_metric_line "$guest_log" "extended-vm-projection" "extended-projection" "copy_file_range" "latency" 64 262144 || return 1
  check_metric_line "$guest_log" "extended-vm-projection" "extended-projection" "copy_file_range" "throughput" 256 1048576 || return 1
  check_metric_line "$guest_log" "extended-vm-projection" "extended-projection" "getxattr" "latency" 64 576 || return 1
  check_metric_line "$guest_log" "extended-vm-projection" "kernel-backing-read" "read" "latency" 64 262144 || return 1
  check_metric_line "$guest_log" "extended-vm-projection" "kernel-backing-read" "read" "throughput" 64 262144 || return 1
  check_metric_line "$guest_log" "extended-vm-passthrough" "extended-virtual" "copy_file_range" "latency" 64 262144 || return 1
  check_metric_line "$guest_log" "extended-vm-passthrough" "extended-virtual" "copy_file_range" "throughput" 256 1048576 || return 1
  check_metric_line "$guest_log" "extended-vm-passthrough" "extended-virtual" "getxattr" "latency" 64 576 || return 1
  check_metric_line "$guest_log" "extended-vm-passthrough" "kernel-backing-write" "write" "latency" 64 262144 || return 1
  check_metric_line "$guest_log" "extended-vm-passthrough" "kernel-backing-write" "write" "throughput" 64 262144 || return 1

  for report in "$share/report.projection" "$share/report.passthrough" "$share/report.credentials"; do
    [ -f "$report" ] || { echo "FAIL vm: report $report is missing" >&2; return 1; }
    grep -Eq '^READY pid=[0-9]+ mountTool=fusermount3 mountToolVersion=[0-9]+([.][0-9]+)+ protocol=7[.][0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=/tmp/.*$' "$report" ||
      { echo "FAIL vm: report $report READY line missing or malformed" >&2; return 1; }
    grep -Eq '^STATS pid=[0-9]+ ' "$report" ||
      { echo "FAIL vm: report $report STATS line missing" >&2; return 1; }
    grep -Eq '^DONE pid=[0-9]+ status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+([.][0-9]+)+ protocol=7[.][0-9]+ mountpoint=/tmp/.*$' "$report" ||
      { echo "FAIL vm: report $report DONE line missing or malformed" >&2; return 1; }
    if grep -Eq '^(BLOCKED|ERROR|ERROR-DETAIL) ' "$report"; then
      echo "FAIL vm: privileged VM report $report emitted a BLOCKED or ERROR line" >&2
      return 1
    fi
  done

  stats_line="$(grep -m1 '^STATS pid=' "$share/report.projection" || true)"
  [ -n "$stats_line" ] || { echo "FAIL vm: projection report has no STATS line" >&2; return 1; }
  num_ge "projection report opensBacking" "$(field_value opensBacking "$stats_line")" 1 || return 1
  num_ge "projection report kernelOpens" "$(field_value kernelOpens "$stats_line")" 1 || return 1
  num_eq "projection report kernelCloses" "$(field_value kernelCloses "$stats_line")" \
    "$(field_value kernelOpens "$stats_line")" || return 1
  num_eq "projection report registerFailures" "$(field_value registerFailures "$stats_line")" 0 || return 1
  num_eq "projection report readsBacking" "$(field_value readsBacking "$stats_line")" 0 || return 1
  num_eq "projection report activeEntries" "$(field_value activeEntries "$stats_line")" 0 || return 1
  num_eq "projection report activeHandles" "$(field_value activeHandles "$stats_line")" 0 || return 1

  stats_line="$(grep -m1 '^STATS pid=' "$share/report.passthrough" || true)"
  [ -n "$stats_line" ] || { echo "FAIL vm: passthrough report has no STATS line" >&2; return 1; }
  num_ge "passthrough report opensBacking" "$(field_value opensBacking "$stats_line")" 1 || return 1
  num_ge "passthrough report opensBackingWritable" "$(field_value opensBackingWritable "$stats_line")" 1 || return 1
  num_ge "passthrough report kernelOpens" "$(field_value kernelOpens "$stats_line")" 1 || return 1
  num_eq "passthrough report kernelCloses" "$(field_value kernelCloses "$stats_line")" \
    "$(field_value kernelOpens "$stats_line")" || return 1
  num_eq "passthrough report registerFailures" "$(field_value registerFailures "$stats_line")" 0 || return 1
  num_eq "passthrough report readsBacking" "$(field_value readsBacking "$stats_line")" 0 || return 1
  num_eq "passthrough report backingWriteRefusals" "$(field_value backingWriteRefusals "$stats_line")" 0 || return 1
  num_eq "passthrough report activeEntries" "$(field_value activeEntries "$stats_line")" 0 || return 1
  num_eq "passthrough report activeHandles" "$(field_value activeHandles "$stats_line")" 0 || return 1

  stats_line="$(grep -m1 '^STATS pid=' "$share/report.credentials" || true)"
  [ -n "$stats_line" ] || { echo "FAIL vm: credentials report has no STATS line" >&2; return 1; }
  num_eq "credentials report activeEntries" "$(field_value activeEntries "$stats_line")" 0 || return 1
  num_eq "credentials report activeHandles" "$(field_value activeHandles "$stats_line")" 0 || return 1
  num_ge "credentials report permissionRefusals" "$(field_value permissionRefusals "$stats_line")" 1 || return 1
  num_eq "credentials report registerFailures" "$(field_value registerFailures "$stats_line")" 0 || return 1
  num_eq "credentials report readsBacking" "$(field_value readsBacking "$stats_line")" 0 || return 1

  if grep -Eq '^FAIL |^ERROR ' "$guest_log"; then
    echo "FAIL vm: guest log contains a FAIL or ERROR line" >&2
    return 1
  fi

  echo "--- guest evidence ---"
  grep -E '^GUEST-KERNEL-CONFIG |^GUEST-DEVICE |^GUEST-MODULE |^GUEST-PREFLIGHT |^GUEST-LIBS |^GUEST-PASS ' "$guest_log" || true
  grep -E '^ok extended-vm[^:]*: ' "$guest_log" || true
  echo "--- report evidence ---"
  grep -E '^(READY|STATS|DONE) ' "$share/report.projection" "$share/report.passthrough" \
    "$share/report.credentials" || true

  echo "ok vm: guest status=0 elapsed=${elapsed}s"
  echo "ok vm: privileged projection kernel read passthrough opensBacking/kernelOpens asserted"
  echo "ok vm: privileged passthrough kernel write bytes exact and STATS asserted"
  echo "ok vm: multi-credential permissions owner/group/other transitions asserted"
  return 0
}

scope_audit_step() {
  local host_log_path guest_log_path report repo_status_after bytecode_hits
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
  host_log_path="$run_tmp/host.log"
  guest_log_path="$vm_root/s/guest.log"
  reports=(
    "$run_tmp/host-reports/report.projection"
    "$run_tmp/host-reports/report.passthrough"
    "$vm_root/s/report.projection"
    "$vm_root/s/report.passthrough"
    "$vm_root/s/report.credentials"
  )
  for report in "${reports[@]}"; do
    if [ ! -f "$report" ]; then
      echo "FAIL scope audit: server report is unavailable at $report" >&2
      return 1
    fi
  done
  repo_status_after="$(git -C "$root" status --porcelain=v1 -uall 2>/dev/null || true)"
  if [ "$repo_status_before" != "$repo_status_after" ]; then
    echo "FAIL scope audit: repository status changed during the gate" >&2
    return 1
  fi
  bytecode_hits="$(find "$script_dir" -path '*/.lake' -prune -o \( -name '__pycache__' -o -name '*.pyc' \) -print 2>/dev/null)"
  if [ -n "$bytecode_hits" ]; then
    echo "FAIL scope audit: Python bytecode present under $script_dir: $bytecode_hits" >&2
    return 1
  fi
  bash "$script_dir/scope_audit.sh" || return 1
  bash "$script_dir/scope_audit.sh" --runtime "$host_log_path" "$guest_log_path" "${reports[@]}"
}

run_step "build writable-projection example" build_writable_projection
run_step "build leanin-fuse-device package" build_device_package
run_step "build extended-mounted package" build_extended_mounted_package
run_step "host projection evidence" host_projection_evidence
run_step "host passthrough evidence" host_passthrough_evidence
run_step "privileged VM passthrough" vm_suite
run_step "scope audit" scope_audit_step

if [ "$failed" -ne 0 ]; then
  echo "FAIL tests/extended-mounted/run.sh"
  exit 1
fi
echo "ok tests/extended-mounted/run.sh"
exit 0
