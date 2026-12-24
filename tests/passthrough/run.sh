#!/usr/bin/env bash
# Passthrough check runner: the deterministic passthrough contract check plus the mounted
# mixed-tree passthrough server checks (read-only and writable) and the privileged writable VM
# harness. Usable from the worktree root inside the flake dev shell; if `lake` is not on PATH it
# re-executes itself through `nix develop "path:<worktree>"`.
#
# Usage: tests/passthrough/run.sh
#        [--deterministic-only|--mounted-only|--writable-only|--vm-only]
# The default runs every step: deterministic contract check, mounted read-only host check,
# mounted writable host check (fails honestly with the exact blocker on an unprivileged host),
# and the privileged writable VM harness. `--deterministic-only` explicitly runs only the
# unmounted check and prints a skip line for the mounted checks; `--mounted-only` runs only the
# mounted read-only host check; `--writable-only` runs only the mounted writable host check; and
# `--vm-only` runs only the writable VM harness.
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
  all | --deterministic-only | --mounted-only | --writable-only | --vm-only) ;;
  *)
    echo "usage: tests/passthrough/run.sh [--deterministic-only|--mounted-only|--writable-only|--vm-only]" >&2
    exit 2
    ;;
esac
if [ "$#" -gt 1 ]; then
  echo "usage: tests/passthrough/run.sh [--deterministic-only|--mounted-only|--writable-only|--vm-only]" >&2
  exit 2
fi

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

mounted_passthrough_writable() {
  (cd "$pkg" && lake build leanin-fuse-mounted-passthrough) || return 1
  LEANIN_FUSE_WORKTREE="$root" bash "$script_dir/mounted-passthrough.sh" --writable
}

mounted_passthrough_vm() {
  (cd "$pkg" && lake build leanin-fuse-mounted-passthrough) || return 1
  LEANIN_FUSE_WORKTREE="$root" bash "$script_dir/mounted-write-passthrough-vm.sh"
}

case "$mode" in
  --deterministic-only)
    run_step "deterministic passthrough contract check" deterministic_check
    echo "skip mounted passthrough (--deterministic-only)"
    ;;
  --mounted-only)
    run_step "mounted passthrough" mounted_passthrough
    ;;
  --writable-only)
    run_step "mounted writable passthrough" mounted_passthrough_writable
    ;;
  --vm-only)
    run_step "mounted writable passthrough VM" mounted_passthrough_vm
    ;;
  all)
    run_step "deterministic passthrough contract check" deterministic_check
    run_step "mounted passthrough" mounted_passthrough
    run_step "mounted writable passthrough" mounted_passthrough_writable
    run_step "mounted writable passthrough VM" mounted_passthrough_vm
    ;;
esac

if [ "$failed" -ne 0 ]; then
  echo "FAIL tests/passthrough/run.sh"
  exit 1
fi
echo "ok tests/passthrough/run.sh"
exit 0
