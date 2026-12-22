#!/usr/bin/env bash
# Passthrough check runner: the deterministic passthrough contract check plus the mounted
# mixed-tree passthrough server check. Usable from the worktree root inside the flake dev shell;
# if `lake` is not on PATH it re-executes itself through `nix develop "path:<worktree>"`.
#
# Usage: tests/passthrough/run.sh [--deterministic-only|--mounted-only]
# The default runs both steps and exits nonzero if either fails (including the exact mounted
# blocker on a host that refuses FUSE_DEV_IOC_BACKING_OPEN); `--deterministic-only` explicitly
# runs only the unmounted check and prints a skip line for the mounted check.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"

if ! command -v lake >/dev/null 2>&1; then
  if command -v nix >/dev/null 2>&1; then
    exec nix develop "path:$root" -c bash "$script_dir/run.sh" "$@"
  fi
  echo "FAIL tests/passthrough/run.sh: lake is unavailable and nix is unavailable" >&2
  exit 1
fi

mode="${1:-all}"
case "$mode" in
  all | --deterministic-only | --mounted-only) ;;
  *)
    echo "usage: tests/passthrough/run.sh [--deterministic-only|--mounted-only]" >&2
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

deterministic_check() {
  (cd "$pkg" && lake build leanin-fuse-passthrough-contract-check \
    && lake exe leanin-fuse-passthrough-contract-check)
}

mounted_passthrough() {
  (cd "$pkg" && lake build leanin-fuse-mounted-passthrough) || return 1
  LEANIN_FUSE_WORKTREE="$root" bash "$script_dir/mounted-passthrough.sh"
}

case "$mode" in
  --deterministic-only)
    run_step "deterministic passthrough contract check" deterministic_check
    echo "skip mounted passthrough (--deterministic-only)"
    ;;
  --mounted-only)
    run_step "mounted passthrough" mounted_passthrough
    ;;
  all)
    run_step "deterministic passthrough contract check" deterministic_check
    run_step "mounted passthrough" mounted_passthrough
    ;;
esac

if [ "$failed" -ne 0 ]; then
  echo "FAIL tests/passthrough/run.sh"
  exit 1
fi
echo "ok tests/passthrough/run.sh"
exit 0
