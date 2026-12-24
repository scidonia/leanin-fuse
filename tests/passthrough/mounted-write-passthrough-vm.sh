#!/usr/bin/env bash
# Host runner for the privileged mounted writable passthrough VM harness.
#
# Requires nix, accessible /dev/kvm, the built mounted passthrough server at
# packages/leanin-fuse-device/.lake/build/bin/leanin-fuse-mounted-passthrough, and the nested VM
# flake with its lock under tests/passthrough/vm. It builds the VM, stages the server, guest
# runner, and ldd-resolved shared libraries (including libnetuv.so and ld-linux-x86-64.so.2)
# into the shared directory, runs the generated VM runner under a timeout with LD_LIBRARY_PATH
# unset, and asserts guest status 0, the kernel config/device/module markers, the READY/STATS/DONE
# and clean-unmount evidence, and the copied report. Any missing tool, KVM, build, or guest
# failure exits nonzero with the exact reason; nothing is skipped. Temporary trees are removed by
# the EXIT trap.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../.." && pwd)}"

tmp=""
vm_process=""

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ -n "$vm_process" ] && kill -0 "$vm_process" 2>/dev/null; then
    kill -TERM "$vm_process" 2>/dev/null || true
    wait "$vm_process" 2>/dev/null || true
  fi
  if [ -n "$tmp" ] && [ -d "$tmp" ]; then
    rm -rf "$tmp"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
  echo "FAIL mounted-write-passthrough-vm: $*" >&2
  exit 1
}

if [ "$#" -ne 0 ]; then
  echo "usage: mounted-write-passthrough-vm.sh" >&2
  exit 2
fi

server="$root/packages/leanin-fuse-device/.lake/build/bin/leanin-fuse-mounted-passthrough"
flake_dir="$root/tests/passthrough/vm"
guest_test="$script_dir/vm/guest_test.sh"

command -v nix >/dev/null 2>&1 || fail "nix is required to build and run the NixOS VM"
if [ ! -e /dev/kvm ]; then
  fail "/dev/kvm is missing; privileged KVM is required (no TCG fallback)"
fi
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  fail "/dev/kvm is not accessible; privileged KVM is required"
fi
if [ ! -x "$server" ]; then
  fail "server executable is not built at $server"
fi
if [ ! -f "$flake_dir/flake.nix" ] || [ ! -f "$flake_dir/flake.lock" ]; then
  fail "nested flake or flake.lock is missing under $flake_dir"
fi
if [ ! -f "$guest_test" ]; then
  fail "guest_test.sh is missing at $guest_test"
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-mounted-write-vm.XXXXXX")" ||
  fail "mktemp failed"
share="$tmp/share"
vm_tmp="$tmp/vm_tmp"
vm_build_err="$tmp/vm_build.err"
vm_log="$tmp/vm.log"
mkdir -p "$share/lib" "$vm_tmp" || fail "cannot create temporary staging directories"

vm=""
if ! vm="$(nix build --no-link --print-out-paths "path:$flake_dir" 2> "$vm_build_err")"; then
  echo "FAIL vm: nix build of $flake_dir failed" >&2
  tail -n 120 "$vm_build_err" >&2 || true
  exit 1
fi
vm="$(printf '%s\n' "$vm" | tail -n1)"
if [ -z "$vm" ] || [ ! -d "$vm" ]; then
  fail "nix build returned no usable VM output path"
fi
vm_runner=""
for runner_glob in "$vm"/bin/run-*-vm; do
  if [ -x "$runner_glob" ]; then
    vm_runner="$runner_glob"
    break
  fi
done
if [ -z "$vm_runner" ]; then
  fail "no generated run-*-vm script under $vm/bin"
fi

cp -f "$server" "$share/leanin-fuse-mounted-passthrough" ||
  fail "copying server executable failed"
chmod +x "$share/leanin-fuse-mounted-passthrough" ||
  fail "chmod server executable failed"
cp -f "$guest_test" "$share/guest_test.sh" || fail "copying guest_test.sh failed"
chmod +x "$share/guest_test.sh" || fail "chmod guest_test.sh failed"

stage_shared_libs() {
  local server_path="$1"
  local dest="$2"
  local line name dest_name path found dir loader libc_path
  local leanin_lib="$root/packages/leanin-fuse-device/.lake/packages/leanin/.lake/build/lib"
  local core_lib="$root/packages/leanin-fuse-device/.lake/packages/leanin/leanin-core/.lake/build/lib"
  local seen=0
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
  done < <(ldd "$server_path" 2>&1 || true)
  if [ "$seen" -ne 1 ]; then
    echo "FAIL vm staging: no shared libraries discovered for $server_path" >&2
    return 1
  fi
  libc_path="$(ldd "$server_path" 2>&1 | awk '/libc\.so\.6 => \// {print $3; exit}')"
  if [ -z "$libc_path" ]; then
    echo "FAIL vm staging: libc.so.6 resolution not found for $server_path" >&2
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

stage_shared_libs "$server" "$share/lib" || exit 1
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
guest_log="$share/guest.log"
report="$share/report"

if [ "$vm_rc" -ne 0 ]; then
  echo "FAIL vm: VM runner exited $vm_rc after ${elapsed}s" >&2
  tail -n 120 "$vm_log" >&2 || true
  if [ -f "$guest_log" ]; then
    echo "--- guest log (tail) ---" >&2
    tail -n 160 "$guest_log" >&2 || true
  fi
  exit 1
fi

if [ ! -f "$share/status" ]; then
  echo "FAIL vm: guest status file $share/status is missing" >&2
  if [ -f "$guest_log" ]; then tail -n 160 "$guest_log" >&2 || true; fi
  exit 1
fi
status="$(tr -d ' \r\n' < "$share/status" || true)"
if [ "$status" != "0" ]; then
  echo "FAIL vm: guest status '$status' (expected 0)" >&2
  if [ -f "$guest_log" ]; then tail -n 160 "$guest_log" >&2 || true; fi
  exit 1
fi
if [ ! -f "$guest_log" ]; then
  fail "guest log $guest_log is missing"
fi

grep -Eq '^GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)$' "$guest_log" ||
  fail "guest kernel config line CONFIG_FUSE_FS=(m|y) missing"
grep -Eq '^GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y$' "$guest_log" ||
  fail "guest kernel config line CONFIG_FUSE_PASSTHROUGH=y missing"
grep -Eq '^GUEST-DEVICE /dev/fuse char=1$' "$guest_log" ||
  fail "guest /dev/fuse evidence missing"
grep -Eq '^GUEST-MODULE fuse loaded=1$' "$guest_log" ||
  fail "guest fuse module evidence missing"
grep -Eq '^GUEST-PASS mounted-write-vm$' "$guest_log" ||
  fail "guest PASS marker missing"
grep -Eq '^ok mounted-write-vm: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable mountpoint=/tmp/.*$' "$guest_log" ||
  fail "guest READY evidence line missing"
grep -Eq '^ok mounted-write-vm: STATS readsBacking=0 opensBacking=[1-9][0-9]* userspaceWrites=[1-9][0-9]* activeEntries=0 activeHandles=0 registerFailures=0 backingWriteRefusals=0$' "$guest_log" ||
  fail "guest STATS evidence line missing"
grep -Eq '^ok mounted-write-vm: DONE status=ok cleanUnmount=ok mountTool=fusermount3 protocol=7\.[0-9]+ mountpoint=/tmp/.*$' "$guest_log" ||
  fail "guest DONE evidence line missing"
grep -Eq '^ok mounted-write-vm: clean-unmount mountpoint=/tmp/.* gone=1$' "$guest_log" ||
  fail "guest clean-unmount evidence line missing"

if [ ! -f "$report" ]; then
  fail "guest report $report is missing"
fi
grep -Eq '^READY pid=[0-9]+ mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mountpoint=/tmp/.* mode=writable$' "$report" ||
  fail "report READY line missing or malformed"
grep -Eq '^STATS .*readsBacking=0 .*activeEntries=0 activeHandles=0 .*userspaceWrites=[1-9][0-9]* .*backingWriteRefusals=0' "$report" ||
  fail "report STATS line missing writable counter evidence"
grep -Eq '^DONE pid=[0-9]+ status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=/tmp/.*$' "$report" ||
  fail "report DONE line missing clean-unmount evidence"

echo "--- guest evidence ---"
grep -E '^GUEST-KERNEL-CONFIG |^GUEST-DEVICE |^GUEST-MODULE |^ok mounted-write-vm: |^GUEST-PASS ' "$guest_log" || true
echo "--- report evidence ---"
grep -E '^(READY|STATS|DONE) ' "$report" || true

echo "ok vm: guest status=0 elapsed=${elapsed}s"
echo "ok vm: kernel config CONFIG_FUSE_FS and CONFIG_FUSE_PASSTHROUGH asserted"
echo "ok vm: report READY/STATS/DONE cleanUnmount=ok readsBacking=0 writable"
exit 0
