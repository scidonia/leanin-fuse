#!/usr/bin/env bash
# XM1 contract: nested package build, CLI usage preflight, and explicit missing-server failure.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/extended-mounted/contracts/xm1_build_usage.sh
#
# The script builds tests/extended-mounted, invokes the built server executable with no arguments,
# with an unknown mode, and with incomplete/over-arity projection arguments under an isolated
# TMPDIR, and invokes host_suite.sh with a temporary worktree root that lacks the built server.
# It asserts the build artifact, exact exit statuses and usage line, the explicit FAIL line naming
# the missing server path, and clean temporary/process state. Any failure exits nonzero; nothing
# is skipped.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../../.." && pwd)}"
tmpbase="${TMPDIR:-/tmp}"

tmp=""
cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ -n "$tmp" ] && [ -d "$tmp" ]; then
    rm -rf "$tmp"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

pass=0
fail=0
ok() {
  echo "ok xm1: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL xm1: $*"
  fail=$((fail + 1))
}
check_eq() {
  local name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    ok "$name"
  else
    failed "$name: expected $(printf '%q' "$expected"), observed $(printf '%q' "$actual")"
  fi
}
check_num_eq() {
  local name="$1" value="$2" expected="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value == expected )); then
    ok "$name=$value"
  else
    failed "$name: expected numeric $expected, observed $(printf '%q' "$value")"
  fi
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/x5-contract-xm1.XXXXXX")" || {
  echo "FAIL xm1: cannot create temporary directory"
  echo "xm1 build usage preflight: 0 passed, 1 failed, 1 total"
  exit 1
}

usage_line="usage: leanin-fuse-extended-mounted projection <mountpoint> <state-root> <report-path>"
package_dir="$root/tests/extended-mounted"
server="$package_dir/.lake/build/bin/leanin-fuse-extended-mounted"
leanin_libs="$package_dir/.lake/packages/leanin/.lake/build/lib"
core_libs="$package_dir/.lake/packages/leanin/leanin-core/.lake/build/lib"
lib_dir="$leanin_libs"
if [ -d "$core_libs" ]; then
  lib_dir="$leanin_libs:$core_libs"
fi

host_trees_before="$(ls -d "${tmpbase}"/leanin-fuse-extended-mounted-host.* 2>/dev/null | sort | tr '\n' ' ')"

# --- 1. nested package build -------------------------------------------------------------
if [ -f "$package_dir/lakefile.lean" ]; then
  ok "tests/extended-mounted/lakefile.lean present at $package_dir/lakefile.lean"
else
  failed "tests/extended-mounted/lakefile.lean is absent at $package_dir/lakefile.lean"
fi

build_out="$tmp/lake-build.out"
build_err="$tmp/lake-build.err"
: > "$build_out"
: > "$build_err"
build_dispatched=0
build_rc=1
if [ -f "$package_dir/lakefile.lean" ]; then
  if ! command -v lake >/dev/null 2>&1; then
    failed "lake is unavailable in the invocation environment"
  elif ! cd "$root"; then
    failed "cannot enter worktree root $root"
  else
    ( cd "$package_dir" && timeout 900 lake build ) > "$build_out" 2> "$build_err"
    build_rc=$?
    build_dispatched=1
  fi
else
  failed "build dispatch skipped because the nested package is absent"
fi

if [ "$build_dispatched" -eq 1 ]; then
  check_num_eq "lake build exit status" "$build_rc" 0
  if [ "$build_rc" -ne 0 ]; then
    echo "--- lake build stdout (tail) ---" >&2
    tail -n 60 "$build_out" >&2 || true
    echo "--- lake build stderr (tail) ---" >&2
    tail -n 60 "$build_err" >&2 || true
  fi
else
  failed "lake build was not dispatched"
fi

if [ -f "$server" ]; then
  ok "server executable exists at $server"
else
  failed "server executable is absent at $server"
fi
if [ -x "$server" ]; then
  ok "server executable is executable at $server"
else
  failed "server executable is not executable at $server"
fi
if [ -d "$leanin_libs" ]; then
  ok "LeanIn shared library directory present at $leanin_libs"
else
  failed "LeanIn shared library directory is absent at $leanin_libs"
fi

# --- 2. server usage preflight on invalid argument lists --------------------------------
server_tmp="$tmp/server-tmp"
mkdir -p "$server_tmp" || failed "cannot create server invocation TMPDIR $server_tmp"

invoke_invalid() {
  local name="$1"
  shift
  local out="$tmp/${name}.out"
  local err="$tmp/${name}.err"
  local rc=1
  : > "$out"
  : > "$err"
  if [ -x "$server" ]; then
    ( cd "$root" && env LD_LIBRARY_PATH="$lib_dir" TMPDIR="$server_tmp" "$server" "$@" ) \
      > "$out" 2> "$err"
    rc=$?
  else
    failed "$name: server executable unavailable for invocation"
  fi
  check_num_eq "$name exit status" "$rc" 2
  check_eq "$name stdout" "" "$(cat "$out" 2>/dev/null || true)"
  check_eq "$name stderr exact usage line" "$usage_line" "$(cat "$err" 2>/dev/null || true)"
  local ready_hits
  ready_hits="$(grep -Eh '^READY ' "$out" "$err" 2>/dev/null || true)"
  check_eq "$name emits no READY line" "" "$ready_hits"
  local tmp_entries
  tmp_entries="$(find "$server_tmp" -mindepth 1 -print 2>/dev/null | sort)"
  check_eq "$name creates no temporary TMPDIR entry" "" "$tmp_entries"
}

invoke_invalid "no-args"
invoke_invalid "unknown-mode" bogus-mode
invoke_invalid "incomplete-projection" projection "$tmp/never-mnt"
invoke_invalid "incomplete-projection-two" projection "$tmp/never-mnt" "$tmp/never-state"
invoke_invalid "overcomplete-projection" projection "$tmp/never-mnt" "$tmp/never-state" \
  "$tmp/never-report" extra

if [ -e "$tmp/never-report" ]; then
  failed "overcomplete invocation created a report file at $tmp/never-report"
else
  ok "overcomplete invocation created no report file at passed report path"
fi

# --- 3. missing built-server prerequisite failure --------------------------------------
missing_root="$tmp/missing"
expected_server="$missing_root/tests/extended-mounted/.lake/build/bin/leanin-fuse-extended-mounted"
mkdir -p "$missing_root" || failed "cannot create missing-prereq worktree root $missing_root"
miss_out="$tmp/missing.out"
miss_err="$tmp/missing.err"
: > "$miss_out"
: > "$miss_err"
miss_dispatched=0
miss_rc=1
if [ -f "$root/tests/extended-mounted/host_suite.sh" ]; then
  if ! command -v timeout >/dev/null 2>&1; then
    failed "watchdog timeout command is required to invoke host_suite.sh"
  elif ! cd "$root"; then
    failed "cannot enter worktree root $root"
  else
    timeout 60 env LEANIN_FUSE_WORKTREE="$missing_root" \
      bash tests/extended-mounted/host_suite.sh > "$miss_out" 2> "$miss_err"
    miss_rc=$?
    miss_dispatched=1
  fi
else
  failed "tests/extended-mounted/host_suite.sh is absent at $root/tests/extended-mounted/host_suite.sh"
fi

if [ "$miss_dispatched" -eq 1 ]; then
  if [ "$miss_rc" -ne 0 ] && [ "$miss_rc" -ne 124 ]; then
    ok "missing-server host_suite exit status=$miss_rc (nonzero)"
  else
    failed "missing-server host_suite exit status: expected nonzero without watchdog expiry, observed $miss_rc"
  fi
else
  failed "missing-server invocation was not dispatched"
fi

if grep -Fq 'FAIL extended-mounted-host:' "$miss_err" 2>/dev/null; then
  ok "missing-server stderr has explicit FAIL line"
else
  failed "missing-server stderr lacks FAIL extended-mounted-host: line"
fi
if grep -Fq "$expected_server" "$miss_err" 2>/dev/null; then
  ok "missing-server FAIL line names missing server path $expected_server"
else
  failed "missing-server FAIL line does not name missing server path $expected_server"
fi
miss_ok_count="$(grep -Fxc 'ok extended-mounted-host: projection evidence verified' "$miss_out" 2>/dev/null || true)"
check_eq "missing-server stdout projection evidence line count" "0" "$miss_ok_count"
miss_proj_count="$(grep -Ec '^ok extended-mounted-host-projection:' "$miss_out" 2>/dev/null || true)"
check_eq "missing-server stdout projection session line count" "0" "$miss_proj_count"
if grep -Eiq '(^|[[:space:]])skip([[:space:]]|$)' "$miss_out" "$miss_err" 2>/dev/null; then
  failed "missing-server output contains a skip marker"
else
  ok "missing-server output has no skip marker"
fi
if grep -Fq "$tmp" /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo references temporary contract tree $tmp"
else
  ok "no mountinfo entry references temporary contract tree"
fi
missing_entries="$(find "$missing_root" -mindepth 1 -print 2>/dev/null | sort)"
check_eq "missing-server worktree root remains empty" "" "$missing_entries"

# --- 4. no leftover mount, temporary tree, or server process ---------------------------
if grep -Fq 'leanin-fuse-extended-mounted-host.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references an extended-mounted host mount"
else
  ok "no extended-mounted host mount in mountinfo"
fi
host_trees_after="$(ls -d "${tmpbase}"/leanin-fuse-extended-mounted-host.* 2>/dev/null | sort | tr '\n' ' ')"
check_eq "no new extended-mounted host temporary tree remains" "$host_trees_before" "$host_trees_after"

leftover=""
for proc in /proc/[0-9]*; do
  pid="${proc##*/}"
  [ "$pid" = "$$" ] && continue
  [ "$pid" = "$PPID" ] && continue
  [ -r "$proc/cmdline" ] || continue
  cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
  [ -n "$cmd" ] || continue
  case "$cmd" in
    *"$server"*|*"$tmp"*)
      leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
      ;;
  esac
done
if [ -z "$leftover" ]; then
  ok "no leftover server process"
else
  failed "leftover server process: $leftover"
fi

total=$((pass + fail))
echo "xm1 build usage preflight: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
