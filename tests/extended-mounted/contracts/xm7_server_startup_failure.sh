#!/usr/bin/env bash
# XM7 contract: multi-mode CLI usage and server startup/mount failures exit explicitly with no
# leftover mount.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/extended-mounted/contracts/xm7_server_startup_failure.sh
#
# The script invokes the built server executable with invalid passthrough argument lists, the
# invalid projection/general argument classes, a nonexistent projection mountpoint, and a missing
# passthrough backing file under bounded watchdogs. It asserts exact usage lines and exit statuses,
# the exact startup failure report lines, absence of mounts and report leakage, cleanup, and
# repository status. Any failure exits nonzero; nothing is skipped.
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
  echo "ok xm7: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL xm7: $*"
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
regex_escape() {
  printf '%s' "$1" | sed 's/[][\.^$*+?(){}|]/\\&/g'
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/x5-contract-xm7.XXXXXX")" || {
  echo "FAIL xm7: cannot create temporary directory"
  echo "xm7 server startup failure: 0 passed, 1 failed, 1 total"
  exit 1
}

package_dir="$root/tests/extended-mounted"
server="$package_dir/.lake/build/bin/leanin-fuse-extended-mounted"
leanin_libs="$package_dir/.lake/packages/leanin/.lake/build/lib"
core_libs="$package_dir/.lake/packages/leanin/leanin-core/.lake/build/lib"
lib_dir="$leanin_libs"
if [ -d "$core_libs" ]; then
  lib_dir="$lib_dir:$core_libs"
fi

usage_passthrough="usage: leanin-fuse-extended-mounted passthrough <mountpoint> <backing-path> <report-path>"
usage_projection="usage: leanin-fuse-extended-mounted projection <mountpoint> <state-root> <report-path>"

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
if ! command -v timeout >/dev/null 2>&1; then
  failed "watchdog timeout command is required for server invocations"
fi

status_before="$(git -C "$root" status --porcelain=v1 -uall 2>&1)"

# --- 1 and 2. invalid usage preflight ----------------------------------------------------
invalid_tmp="$tmp/invalid-tmp"
mkdir -p "$invalid_tmp" || failed "cannot create isolated TMPDIR $invalid_tmp"

invoke_invalid() {
  local name="$1" expected_usage="$2" report_path="$3"
  shift 3
  local out="$tmp/${name}.out"
  local err="$tmp/${name}.err"
  local rc=1
  : > "$out"
  : > "$err"
  if [ -x "$server" ]; then
    ( cd "$root" && timeout 30 env LD_LIBRARY_PATH="$lib_dir" TMPDIR="$invalid_tmp" \
        PYTHONDONTWRITEBYTECODE=1 "$server" "$@" ) > "$out" 2> "$err"
    rc=$?
  else
    failed "$name: server executable unavailable for invocation"
  fi
  check_num_eq "$name exit status" "$rc" 2
  check_eq "$name stdout" "" "$(cat "$out" 2>/dev/null || true)"
  check_eq "$name stderr exact usage line" "$expected_usage" "$(cat "$err" 2>/dev/null || true)"
  local ready_hits
  ready_hits="$(grep -Eh '^READY ' "$out" "$err" 2>/dev/null || true)"
  check_eq "$name emits no READY line" "" "$ready_hits"
  if [ -n "$report_path" ]; then
    if [ -e "$report_path" ]; then
      failed "$name created report file at $report_path"
    else
      ok "$name created no report file at $report_path"
    fi
  fi
  local tmp_entries
  tmp_entries="$(find "$invalid_tmp" -mindepth 1 -print 2>/dev/null | sort)"
  check_eq "$name creates no TMPDIR entries" "" "$tmp_entries"
}

# Invalid passthrough arities.
invoke_invalid "passthrough-alone" "$usage_passthrough" "" \
  passthrough
invoke_invalid "passthrough-one-arg" "$usage_passthrough" "" \
  passthrough "$tmp/never-mnt"
invoke_invalid "passthrough-two-args" "$usage_passthrough" "" \
  passthrough "$tmp/never-mnt" "$tmp/never-backing"
invoke_invalid "passthrough-extra-arg" "$usage_passthrough" "$tmp/never-report" \
  passthrough "$tmp/never-mnt" "$tmp/never-backing" "$tmp/never-report" extra

# Pinned projection/general invalid classes.
invoke_invalid "no-args" "$usage_projection" ""
invoke_invalid "unknown-mode" "$usage_projection" "" \
  bogus-mode
invoke_invalid "incomplete-projection" "$usage_projection" "" \
  projection "$tmp/never-mnt"
invoke_invalid "incomplete-projection-two" "$usage_projection" "" \
  projection "$tmp/never-mnt" "$tmp/never-state"
invoke_invalid "overcomplete-projection" "$usage_projection" "$tmp/never-report-extra" \
  projection "$tmp/never-mnt" "$tmp/never-state" "$tmp/never-report-extra" extra

# --- 3. projection mount failure ---------------------------------------------------------
proj_mnt_abs="$tmp/nonexistent-projection-mountpoint"
proj_state="$tmp/projection-state-root"
proj_report="$tmp/projection-mount-failure.report"
mkdir -p "$proj_state" || failed "cannot create projection state root $proj_state"
escaped_proj_mnt="$(regex_escape "$proj_mnt_abs")"
proj_out="$tmp/proj-mount.out"
proj_err="$tmp/proj-mount.err"
: > "$proj_out"
: > "$proj_err"
proj_rc=1
if [ -x "$server" ]; then
  ( cd "$root" && timeout 30 env LD_LIBRARY_PATH="$lib_dir" TMPDIR="$tmp" \
      PYTHONDONTWRITEBYTECODE=1 "$server" projection "$proj_mnt_abs" "$proj_state" \
      "$proj_report" ) > "$proj_out" 2> "$proj_err"
  proj_rc=$?
  if [ "$proj_rc" -ne 1 ]; then
    echo "--- projection mount failure stdout ---" >&2
    cat "$proj_out" >&2 || true
    echo "--- projection mount failure stderr ---" >&2
    cat "$proj_err" >&2 || true
  fi
else
  failed "projection mount-failure invocation skipped because ineligible"
fi
check_num_eq "projection mount-failure exit status" "$proj_rc" 1

if [ -f "$proj_report" ]; then
  ok "projection mount-failure report exists at $proj_report"
  proj_blocked_count="$(grep -c '^BLOCKED ' "$proj_report" 2>/dev/null || true)"
  check_eq "projection mount-failure BLOCKED line count" "1" "$proj_blocked_count"
  proj_blocked_pattern="^BLOCKED phase=mount mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ mountpoint=${escaped_proj_mnt} detail=.+$"
  proj_blocked_matches="$(grep -Ec -- "$proj_blocked_pattern" "$proj_report" 2>/dev/null || true)"
  check_eq "projection mount-failure BLOCKED line matches exact shape" "1" "$proj_blocked_matches"
  proj_ready_lines="$(grep -Ec '^READY ' "$proj_report" 2>/dev/null || true)"
  check_eq "projection mount-failure report READY line count" "0" "$proj_ready_lines"
  proj_done_lines="$(grep -Ec '^DONE ' "$proj_report" 2>/dev/null || true)"
  check_eq "projection mount-failure report DONE line count" "0" "$proj_done_lines"
else
  failed "projection mount-failure report is absent at $proj_report"
fi
if grep -Fq -- "$proj_mnt_abs" /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo references nonexistent projection mountpoint $proj_mnt_abs"
else
  ok "mountinfo has no entry for the nonexistent projection mountpoint"
fi
if grep -Fq -- "$tmp" /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo references a temporary contract path under $tmp"
else
  ok "mountinfo has no entry for any temporary contract path"
fi

# --- 4. passthrough missing backing file -------------------------------------------------
pt_mnt="$tmp/passthrough-mountpoint"
pt_backing="$tmp/missing-backing/backing.txt"
pt_report="$tmp/passthrough-missing-backing.report"
mkdir -p "$pt_mnt" || failed "cannot create passthrough mountpoint $pt_mnt"
escaped_pt_mnt="$(regex_escape "$pt_mnt")"
pt_out="$tmp/pt-backing.out"
pt_err="$tmp/pt-backing.err"
: > "$pt_out"
: > "$pt_err"
pt_rc=1
if [ -x "$server" ]; then
  ( cd "$root" && timeout 30 env LD_LIBRARY_PATH="$lib_dir" TMPDIR="$tmp" \
      PYTHONDONTWRITEBYTECODE=1 "$server" passthrough "$pt_mnt" "$pt_backing" \
      "$pt_report" ) > "$pt_out" 2> "$pt_err"
  pt_rc=$?
  if [ "$pt_rc" -ne 1 ]; then
    echo "--- passthrough missing-backing stdout ---" >&2
    cat "$pt_out" >&2 || true
    echo "--- passthrough missing-backing stderr ---" >&2
    cat "$pt_err" >&2 || true
  fi
else
  failed "passthrough missing-backing invocation skipped because ineligible"
fi
check_num_eq "passthrough missing-backing exit status" "$pt_rc" 1

if [ -f "$pt_report" ]; then
  ok "passthrough missing-backing report exists at $pt_report"
  pt_error_count="$(grep -c '^ERROR ' "$pt_report" 2>/dev/null || true)"
  check_eq "passthrough missing-backing ERROR line count" "1" "$pt_error_count"
  pt_error_pattern="^ERROR phase=backing-file mountTool=fusermount3 mountpoint=${escaped_pt_mnt} detail=.+$"
  pt_error_matches="$(grep -Ec -- "$pt_error_pattern" "$pt_report" 2>/dev/null || true)"
  check_eq "passthrough missing-backing ERROR line matches exact shape" "1" "$pt_error_matches"
  pt_ready_lines="$(grep -Ec '^READY ' "$pt_report" 2>/dev/null || true)"
  check_eq "passthrough missing-backing report READY line count" "0" "$pt_ready_lines"
  pt_blocked_lines="$(grep -Ec '^BLOCKED ' "$pt_report" 2>/dev/null || true)"
  check_eq "passthrough missing-backing report BLOCKED line count" "0" "$pt_blocked_lines"
else
  failed "passthrough missing-backing report is absent at $pt_report"
fi
if grep -Fq -- "$pt_mnt" /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo references passthrough mountpoint $pt_mnt"
else
  ok "mountinfo has no entry for the passthrough mountpoint"
fi
if grep -Fq -- "$tmp" /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo references a temporary contract path under $tmp"
else
  ok "mountinfo has no entry for any temporary contract path"
fi

# --- 5. cleanup and no repository writes -------------------------------------------------
if grep -Fq -- "$tmp" /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references a temporary contract path under $tmp"
else
  ok "mountinfo has no temporary contract mount after the scenario"
fi
status_after="$(git -C "$root" status --porcelain=v1 -uall 2>&1)"
check_eq "git status unchanged by startup-failure scenario" "$status_before" "$status_after"
pycache_hits="$(find "$package_dir" \( -name '__pycache__' -o -name '*.pyc' \) -print 2>/dev/null | sort)"
check_eq "no __pycache__ or .pyc under tests/extended-mounted" "" "$pycache_hits"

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
  ok "no leftover server process naming the server or temporary path"
else
  failed "leftover server process: $leftover"
fi

total=$((pass + fail))
echo "xm7 server startup failure: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
