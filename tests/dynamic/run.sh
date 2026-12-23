#!/usr/bin/env bash
# Mounted dynamic projection verification runner.
#
# From the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/dynamic/run.sh
# If `lake` is absent the script re-executes itself through `nix develop "path:<root>"`.
# If the caller lacks root/CAP_SYS_ADMIN it re-executes itself inside `unshare -Urm`, reporting an
# exact `BLOCKED phase=unshare ...` line and exiting nonzero when unshare is unavailable or fails.
#
# Steps (each prints `ok <step>` or `FAIL <step>`):
#   1. build packages/leanin-fuse, packages/leanin-fuse-device, and tests/dynamic;
#   2. run the deterministic dynamic contract check executable;
#   3. run client_driver.py against the built mounted dynamic server (live mount, control
#      refreshes, pinned handles, cache/generation checks, concurrent listings, clean unmount).
# A blocker before READY is printed verbatim by the client driver and the run exits nonzero; no
# mount failure is skipped or masked.
set -u
export PYTHONDONTWRITEBYTECODE=1

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../.." && pwd)}"

if ! command -v lake >/dev/null 2>&1; then
  if command -v nix >/dev/null 2>&1; then
    exec nix develop "path:$root" -c bash "$script_dir/run.sh" "$@"
  fi
  echo "FAIL tests/dynamic/run.sh: lake is unavailable and nix is unavailable" >&2
  exit 1
fi

if [ "${LEANIN_FUSE_DYNAMIC_IN_USERNS:-0}" != "1" ]; then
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
      echo "BLOCKED phase=unshare errno=127 detail=unshare is unavailable mountTool=fusermount3 protocol=unknown mountpoint=none"
      echo "FAIL tests/dynamic/run.sh: no CAP_SYS_ADMIN/root and unshare is unavailable" >&2
      exit 1
    fi
    probe_out="$(mktemp "${TMPDIR:-/tmp}/leanin-fuse-dynamic-unshare.XXXXXX")"
    if unshare -Urm -- true > /dev/null 2>"$probe_out"; then
      rm -f "$probe_out"
    else
      rc=$?
      detail="$(tr '\n' ' ' < "$probe_out" | sed 's/[[:space:]]*$//')"
      rm -f "$probe_out"
      echo "BLOCKED phase=unshare errno=$rc detail=${detail:-unshare failed} mountTool=fusermount3 protocol=unknown mountpoint=none"
      echo "FAIL tests/dynamic/run.sh: unshare -Urm failed" >&2
      exit 1
    fi
    exec unshare -Urm -- env LEANIN_FUSE_DYNAMIC_IN_USERNS=1 \
      LEANIN_FUSE_WORKTREE="$root" bash "$script_dir/run.sh" "$@"
  fi
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-dynamic-run.XXXXXX")" || {
  echo "FAIL tests/dynamic/run.sh: mktemp failed" >&2
  exit 1
}
cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  rm -rf "$tmp"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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

build_leanin_fuse() {
  (cd "$root/packages/leanin-fuse" && lake build)
}

build_device_package() {
  (cd "$root/packages/leanin-fuse-device" && lake build)
}

build_dynamic_package() {
  (cd "$root/tests/dynamic" && lake build)
}

deterministic_check() {
  (cd "$root/packages/leanin-fuse-device" && lake build leanin-fuse-dynamic-contract-check \
    && lake exe leanin-fuse-dynamic-contract-check)
}

mounted_driver() {
  local server="$root/tests/dynamic/.lake/build/bin/leanin-fuse-dynamic-mount"
  if [ ! -x "$server" ]; then
    echo "FAIL mounted driver: server executable is not built at $server" >&2
    return 1
  fi
  python3 "$script_dir/client_driver.py" \
    --server "$server" \
    --lib-dir "$root/tests/dynamic/.lake/packages/leanin/.lake/build/lib:$root/tests/dynamic/.lake/packages/leanin/leanin-core/.lake/build/lib" \
    --workdir "$tmp/run" \
    --report-out "$tmp/report" \
    --label dynamic-mounted
}

run_step "build leanin-fuse package" build_leanin_fuse
run_step "build leanin-fuse-device package" build_device_package
run_step "build dynamic mounted package" build_dynamic_package
run_step "deterministic dynamic check" deterministic_check
run_step "mounted dynamic driver" mounted_driver

if [ "$failed" -ne 0 ]; then
  echo "FAIL tests/dynamic/run.sh"
  exit 1
fi
echo "ok tests/dynamic/run.sh"
exit 0
