#!/usr/bin/env bash
# Device-package check runner: deterministic package/shim/pump checks plus the mounted read-only
# and writable smokes over `Fuse.Mem`. Usable from the worktree root inside the flake dev shell;
# if `lake` is not on PATH it re-executes itself through `nix develop "path:<worktree>"`.
#
# Usage: tests/device/run.sh [--deterministic-only]
# The default runs the mounted read-only smoke and the writable mounted smoke and exits nonzero
# with the exact blocker if the host cannot mount (after the `unshare -Urm` self-wrap attempt);
# `--deterministic-only` explicitly runs only the unmounted checks and says so.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"

if ! command -v lake >/dev/null 2>&1; then
  if command -v nix >/dev/null 2>&1; then
    exec nix develop "path:$root" -c bash "$script_dir/run.sh" "$@"
  fi
  echo "FAIL tests/device/run.sh: lake is unavailable and nix is unavailable" >&2
  exit 1
fi

mode="${1:-all}"
case "$mode" in
  all) ;;
  --deterministic-only) ;;
  *)
    echo "usage: tests/device/run.sh [--deterministic-only]" >&2
    exit 2
    ;;
esac

pkg="$root/packages/leanin-fuse-device"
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

package_build() {
  (cd "$pkg" && lake build)
}

device_check() {
  (cd "$pkg" && lake exe leanin-fuse-device-check)
}

shim_contract_check() {
  (cd "$pkg" && lake build leanin-fuse-shim-contract-check \
    && lake exe leanin-fuse-shim-contract-check)
}

pump_contract_check() {
  (cd "$pkg" && lake build leanin-fuse-pump-contract-check \
    && lake exe leanin-fuse-pump-contract-check)
}

mounted_smoke() {
  (cd "$pkg" && lake build leanin-fuse-mounted-smoke) || return 1
  LEANIN_FUSE_WORKTREE="$root" bash "$script_dir/mounted-smoke.sh"
}

writable_mounted_smoke() {
  (cd "$pkg" && lake build leanin-fuse-mounted-smoke) || return 1
  LEANIN_FUSE_WORKTREE="$root" bash "$script_dir/mounted-smoke.sh" --writable
}

run_step "package build" package_build
run_step "device deterministic check" device_check
run_step "shim contract check" shim_contract_check
run_step "pump contract check" pump_contract_check

if [ "$mode" = "--deterministic-only" ]; then
  echo "skip mounted smoke (--deterministic-only)"
  echo "skip writable mounted smoke (--deterministic-only)"
else
  run_step "mounted smoke" mounted_smoke
  run_step "writable mounted smoke" writable_mounted_smoke
fi

if [ "$failed" -ne 0 ]; then
  echo "FAIL tests/device/run.sh"
  exit 1
fi
echo "ok tests/device/run.sh"
exit 0
