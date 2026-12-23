#!/usr/bin/env bash
# P7S2B contract: the top-level gate fails explicitly when lake and nix are unavailable.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s2_missing_prereq.sh
#
# The script builds an isolated temporary PATH directory containing only a symlink to the host
# `dirname` (no `lake`, no `nix`), invokes the current shell's bash on `tests/mounted/run.sh`
# from the worktree root with `env -i PATH=<isolated>` under a bounded watchdog, and asserts:
# nonzero exit status, the exact explicit-failure line on stderr, no mounted/VM success claim
# on stdout, and no temporary gate directory, mount, or VM process left behind.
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
  echo "ok p7s2b: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL p7s2b: $*"
  fail=$((fail + 1))
}
check_eq() {
  local name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    ok "$name=$actual"
  else
    failed "$name: expected $(printf '%q' "$expected"), observed $(printf '%q' "$actual")"
  fi
}

check_absent() {
  local name="$1" file="$2" needle="$3"
  if grep -Fq -- "$needle" "$file" 2>/dev/null; then
    failed "$name: unexpected $(printf '%q' "$needle") in $file"
  else
    ok "$name: no $(printf '%q' "$needle")"
  fi
}

gate_dirs_snapshot() {
  local out_name="$1"
  local -n out_arr="$out_name"
  out_arr=()
  local -A seen=()
  local base dir
  for base in "$tmpbase" /tmp; do
    [ -d "$base" ] || continue
    shopt -s nullglob
    for dir in "$base"/leanin-fuse-mounted-gate.*; do
      if [ -z "${seen[$dir]+x}" ]; then
        seen[$dir]=1
        out_arr+=("$dir")
      fi
    done
    shopt -u nullglob
  done
}

gate_dirs_before=()
gate_dirs_snapshot gate_dirs_before

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s2b-missing-prereq-contract.XXXXXX")" || {
  echo "FAIL p7s2b: cannot create temporary directory"
  echo "p7s2b missing prereq: 0 passed, 1 failed, 1 total"
  exit 1
}
isolated="$tmp/path"
out="$tmp/run.out"
err="$tmp/run.err"
: > "$out"
: > "$err"

mkdir -p "$isolated" || failed "cannot create isolated PATH directory $isolated"
dirname_bin="$(command -v dirname 2>/dev/null || true)"
if [ -n "$dirname_bin" ] && [ -x "$dirname_bin" ]; then
  if ln -s "$dirname_bin" "$isolated/dirname"; then
    ok "isolated PATH contains only dirname symlink -> $dirname_bin"
  else
    failed "cannot link dirname into isolated PATH $isolated/dirname"
  fi
else
  failed "dirname command is unavailable for the isolated PATH"
fi

bash_bin="${BASH:-$(command -v bash 2>/dev/null || true)}"
if [ -z "$bash_bin" ] || [ ! -x "$bash_bin" ]; then
  failed "current shell bash is unavailable (BASH=$(printf '%q' "$bash_bin"))"
fi

gate_exists=0
if [ -f "$root/tests/mounted/run.sh" ]; then
  ok "tests/mounted/run.sh present at $root/tests/mounted/run.sh"
  gate_exists=1
else
  failed "tests/mounted/run.sh is absent at $root/tests/mounted/run.sh"
fi

invoked=0
rc=1
if [ "$gate_exists" -eq 1 ]; then
  if [ -z "$bash_bin" ] || [ ! -x "$bash_bin" ]; then
    failed "gate dispatch skipped because current shell bash is unavailable"
  elif ! command -v timeout >/dev/null 2>&1; then
    failed "watchdog timeout command is required for tests/mounted/run.sh dispatch"
  elif ! cd "$root"; then
    failed "cannot enter worktree root $root"
  else
    timeout 60 env -i PATH="$isolated" "$bash_bin" tests/mounted/run.sh > "$out" 2> "$err"
    rc=$?
    invoked=1
  fi
else
  failed "gate dispatch skipped because tests/mounted/run.sh is absent"
fi

if [ "$invoked" -eq 1 ]; then
  if [ "$rc" -ne 0 ]; then
    ok "invocation exit status=$rc (nonzero)"
  else
    failed "invocation exit status: expected nonzero, observed 0"
  fi
else
  failed "invocation was not dispatched"
fi

expected_err="FAIL tests/mounted/run.sh: lake is unavailable and nix is unavailable"
actual_err="$(cat "$err" 2>/dev/null || true)"
check_eq "stderr exact failure line" "$expected_err" "$actual_err"

check_absent "stdout" "$out" "ok tests/mounted/run.sh"
check_absent "stdout" "$out" "READY "
check_absent "stdout" "$out" "DONE "
check_absent "stdout" "$out" "GUEST-PASS"
check_absent "stdout" "$out" "ok host evidence"
check_absent "stdout" "$out" "ok privileged VM passthrough"

gate_dirs_after=()
gate_dirs_snapshot gate_dirs_after
new_dirs=()
for dir in "${gate_dirs_after[@]}"; do
  known=0
  for prev in "${gate_dirs_before[@]}"; do
    if [ "$prev" = "$dir" ]; then
      known=1
      break
    fi
  done
  if [ "$known" -eq 0 ]; then
    new_dirs+=("$dir")
  fi
done
if [ "${#new_dirs[@]}" -eq 0 ]; then
  ok "no new temporary gate directory left behind"
else
  failed "leftover temporary gate directories: ${new_dirs[*]}"
fi

if grep -Fq '/leanin-fuse-mounted-gate.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references /leanin-fuse-mounted-gate."
else
  ok "no mountinfo entry references /leanin-fuse-mounted-gate."
fi

leftover=""
for proc in /proc/[0-9]*; do
  pid="${proc##*/}"
  [ "$pid" = "$$" ] && continue
  [ "$pid" = "$PPID" ] && continue
  [ -r "$proc/cmdline" ] || continue
  cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
  [ -n "$cmd" ] || continue
  case "$cmd" in
    *"/leanin-fuse-mounted-gate."*|*"/bin/run-"*"-vm"*)
      leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
      ;;
  esac
done
if [ -z "$leftover" ]; then
  ok "no leftover gate or VM process"
else
  failed "leftover gate or VM process: $leftover"
fi

total=$((pass + fail))
echo "p7s2b missing prereq: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
