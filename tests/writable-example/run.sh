#!/usr/bin/env bash
# Writable-projection example check runner: builds the example package and its deterministic
# check target, runs the check executable with a temporary cache root supplied through
# `WRITABLE_PROJECTION_CACHE_ROOT`, and removes the root on every exit path. Usable from the
# worktree root inside the flake dev shell; if `lake` is not on PATH it re-executes itself
# through `nix develop "path:<worktree>"`.
#
# Usage: tests/writable-example/run.sh
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"

if ! command -v lake >/dev/null 2>&1; then
  if command -v nix >/dev/null 2>&1; then
    exec nix develop "path:$root" -c bash "$script_dir/run.sh" "$@"
  fi
  echo "FAIL tests/writable-example/run.sh: lake is unavailable and nix is unavailable" >&2
  exit 1
fi

pkg="$root/examples/writable-projection"

cache_root="$(mktemp -d)"
cleanup() {
  rm -rf "$cache_root"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

export WRITABLE_PROJECTION_CACHE_ROOT="$cache_root"

package_build() {
  (cd "$pkg" && lake build)
}

check_build() {
  (cd "$pkg" && lake build writable-projection-check)
}

contract_check() {
  (cd "$pkg" && lake exe writable-projection-check)
}

run_step() {
  local name="$1"
  shift
  echo "== $name"
  if "$@"; then
    echo "ok $name"
  else
    echo "FAIL $name"
    return 1
  fi
}

run_step "package build" package_build || { echo "FAIL tests/writable-example/run.sh"; exit 1; }
run_step "check target build" check_build || { echo "FAIL tests/writable-example/run.sh"; exit 1; }
run_step "writable-projection check" contract_check || { echo "FAIL tests/writable-example/run.sh"; exit 1; }

echo "ok tests/writable-example/run.sh"
exit 0
