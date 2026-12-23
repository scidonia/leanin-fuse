#!/usr/bin/env bash
# P7S6B contract: the top-level gate runs the runtime scope/absence audit after host/VM evidence.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s6_runtime.sh
#
# The script runs `timeout 900 bash tests/mounted/run.sh` from the worktree root, captures
# stdout and stderr, and asserts gate exit/summary lines, step ordering with the scope audit
# after the privileged VM step, all 18 runtime and required static audit labels, the 62-check
# summary relation, raw READY/STATS/DONE and guest kernel/device/module/PASS evidence, clean host
# state, and byte-identical git status before and after. The timeout is only a watchdog; no
# elapsed time is asserted.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../../.." && pwd)}"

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
  echo "ok p7s6b: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL p7s6b: $*"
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
check_num_eq() {
  local name="$1" value="$2" expected="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value == expected )); then
    ok "$name=$value"
  else
    failed "$name: expected numeric $expected, observed $(printf '%q' "$value")"
  fi
}
count_lines_exact() {
  local pattern="$1" file="$2"
  grep -Fxc -- "$pattern" "$file" 2>/dev/null || true
}
count_regex() {
  local pattern="$1" file="$2"
  grep -Ec -- "$pattern" "$file" 2>/dev/null || true
}
line_number_exact() {
  local pattern="$1" file="$2"
  grep -nFx -- "$pattern" "$file" 2>/dev/null | head -n 1 | cut -d: -f1
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s6b-runtime-contract.XXXXXX")" || {
  echo "FAIL p7s6b: cannot create temporary directory"
  echo "p7s6b runtime: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/run_gate.out"
err="$tmp/run_gate.err"
status_before="$tmp/status.before"
status_after="$tmp/status.after"
: > "$out"
: > "$err"
: > "$status_before"
: > "$status_after"

gate_exists=0
if [ -f "$root/tests/mounted/run.sh" ]; then
  ok "tests/mounted/run.sh present at $root/tests/mounted/run.sh"
  gate_exists=1
else
  failed "tests/mounted/run.sh is absent at $root/tests/mounted/run.sh"
fi

status_before_rc=1
if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git -C "$root" status --porcelain=v1 -uall > "$status_before" 2> "$tmp/status.before.err"
  status_before_rc=$?
fi
check_eq "git status before exit status" "0" "$status_before_rc"

gate_dispatched=0
gate_rc=1
if [ "$gate_exists" -eq 1 ]; then
  if ! command -v timeout >/dev/null 2>&1; then
    failed "watchdog timeout command is required to dispatch tests/mounted/run.sh"
  elif ! cd "$root"; then
    failed "cannot enter worktree root $root"
  else
    timeout 900 bash tests/mounted/run.sh > "$out" 2> "$err"
    gate_rc=$?
    gate_dispatched=1
  fi
else
  failed "gate dispatch not possible because tests/mounted/run.sh is absent"
fi

if [ "$gate_dispatched" -eq 1 ]; then
  check_eq "gate exit status" "0" "$gate_rc"
  if [ "$gate_rc" -ne 0 ]; then
    echo "--- tests/mounted/run.sh stdout (tail) ---" >&2
    tail -n 100 "$out" >&2 || true
    echo "--- tests/mounted/run.sh stderr (tail) ---" >&2
    tail -n 100 "$err" >&2 || true
  fi
else
  failed "gate invocation was not dispatched"
fi

last_line=""
if [ -s "$out" ]; then
  last_line="$(tail -n 1 "$out")"
fi
check_eq "stdout final line" "ok tests/mounted/run.sh" "$last_line"

fail_out_count="$(count_regex '^FAIL ' "$out")"
fail_err_count="$(count_regex '^FAIL ' "$err")"
check_num_eq "stdout FAIL line count" "$fail_out_count" 0
check_num_eq "stderr FAIL line count" "$fail_err_count" 0
fail_scope_out="$(count_regex 'FAIL SCOPE' "$out")"
fail_scope_err="$(count_regex 'FAIL SCOPE' "$err")"
check_num_eq "stdout FAIL SCOPE line count" "$fail_scope_out" 0
check_num_eq "stderr FAIL SCOPE line count" "$fail_scope_err" 0

# --- step ordering: the existing steps stay green before the final scope audit -----------
steps=(
  "build cached-projection example"
  "build leanin-fuse-device package"
  "build mounted projection server"
  "host evidence"
  "privileged VM passthrough"
  "scope audit"
)
prev_ok_line=""
for step in "${steps[@]}"; do
  hcount="$(count_lines_exact "== $step" "$out")"
  ocount="$(count_lines_exact "ok $step" "$out")"
  check_num_eq "step heading count: $step" "$hcount" 1
  check_num_eq "step ok line count: $step" "$ocount" 1
  hline="$(line_number_exact "== $step" "$out")"
  oline="$(line_number_exact "ok $step" "$out")"
  if [[ "$hline" =~ ^[0-9]+$ ]] && [[ "$oline" =~ ^[0-9]+$ ]] && (( oline > hline )); then
    ok "step $step heading before ok (line $hline < $oline)"
  else
    failed "step $step ordering: heading=$(printf '%q' "$hline") ok=$(printf '%q' "$oline")"
  fi
  if [ -n "$prev_ok_line" ]; then
    if [[ "$hline" =~ ^[0-9]+$ ]] && (( hline > prev_ok_line )); then
      ok "step $step starts after previous ok line $prev_ok_line"
    else
      failed "step $step heading line $(printf '%q' "$hline") not after previous ok line $prev_ok_line"
    fi
  fi
  if [[ "$oline" =~ ^[0-9]+$ ]]; then
    prev_ok_line="$oline"
  else
    prev_ok_line=""
  fi
done

scope_hline="$(line_number_exact "== scope audit" "$out")"
vm_ok_line="$(line_number_exact "ok privileged VM passthrough" "$out")"
if [[ "$scope_hline" =~ ^[0-9]+$ ]] && [[ "$vm_ok_line" =~ ^[0-9]+$ ]] \
   && (( scope_hline > vm_ok_line )); then
  ok "scope audit step after privileged VM passthrough (line $scope_hline > $vm_ok_line)"
else
  failed "scope audit step ordering: scope heading=$(printf '%q' "$scope_hline") vm ok=$(printf '%q' "$vm_ok_line")"
fi

# --- scope audit labels and 62-check summary relation -----------------------------------
runtime_labels=(
  "runtime-host-log-present"
  "runtime-host-outcome"
  "runtime-guest-log-present"
  "runtime-guest-kernel-config"
  "runtime-guest-device-module"
  "runtime-guest-ready-fields"
  "runtime-guest-ready-flags2-passthrough-bit"
  "runtime-guest-stats-safety"
  "runtime-metrics-control-delta-zero"
  "runtime-metrics-required-shapes"
  "runtime-measurement-control-seq"
  "runtime-guest-done-clean-unmount"
  "runtime-report-present"
  "runtime-report-ready-fields"
  "runtime-report-ready-flags2-passthrough-bit"
  "runtime-report-stats-safety"
  "runtime-report-stats-release-balance"
  "runtime-report-done-clean-unmount"
)
static_required_labels=(
  "scope-path-confinement"
  "shared-surface-unstaged-unchanged"
  "shared-surface-staged-unchanged"
  "shared-no-untracked-outside"
  "nixpkgs-lock-rev-equal"
  "no-server-thread-mechanisms"
  "no-memhandler-or-fallback-handler"
  "no-external-lock-token-in-runner-scripts"
  "run-sh-no-critical-mask"
  "server-composition-anchors"
  "readonly-git-status-unchanged"
  "handler-read-branch-async-service"
  "no-cached-projection-bridge-in-mounted-server-or-example"
  "no-control-executor-in-mounted-server-or-example"
  "no-runtime-handle-submit-in-mounted-server-or-example"
  "no-sched-executor-in-mounted-server-or-example"
  "no-start-carriers-in-mounted-server-or-example"
)
check_num_eq "required runtime label count" "${#runtime_labels[@]}" 18
check_num_eq "required static label count" "${#static_required_labels[@]}" 17

for label in "${runtime_labels[@]}"; do
  count="$(count_lines_exact "ok SCOPE/$label" "$out")"
  if [ "$count" = "1" ]; then
    ok "runtime label present once: $label"
  else
    failed "runtime label $label: expected exactly once, observed $count"
  fi
done
for label in "${static_required_labels[@]}"; do
  count="$(count_lines_exact "ok SCOPE/$label" "$out")"
  if [ "$count" = "1" ]; then
    ok "static label present once in runtime output: $label"
  else
    failed "static label $label in runtime output: expected exactly once, observed $count"
  fi
done

all_label_lines="$(count_regex '^ok SCOPE/' "$out")"
distinct_labels="$(grep '^ok SCOPE/' "$out" 2>/dev/null | sort -u | wc -l | tr -d ' ')"
runtime_label_lines=0
for label in "${runtime_labels[@]}"; do
  count="$(count_lines_exact "ok SCOPE/$label" "$out")"
  runtime_label_lines=$((runtime_label_lines + count))
done
static_label_lines=$((all_label_lines - runtime_label_lines))
summary_total_count="$(count_lines_exact 'ok SCOPE (62 checks)' "$out")"
summary_checks="$(sed -nE 's/^ok SCOPE \(([0-9]+) checks\)$/\1/p' "$out" 2>/dev/null | tail -n 1)"
summary_line="$(line_number_exact 'ok SCOPE (62 checks)' "$out")"
ok_scope_line="$(line_number_exact 'ok scope audit' "$out")"

check_eq "ok SCOPE (62 checks) summary line count" "1" "$summary_total_count"
check_num_eq "summary check count" "$summary_checks" 62
check_eq "distinct ok SCOPE labels equal summary count" "$summary_checks" "$distinct_labels"
check_num_eq "ok SCOPE label line count" "$all_label_lines" 62
check_num_eq "runtime ok SCOPE label line count" "$runtime_label_lines" 18
check_num_eq "static ok SCOPE label line count" "$static_label_lines" 44
if [[ "$scope_hline" =~ ^[0-9]+$ ]] && [[ "$summary_line" =~ ^[0-9]+$ ]] \
   && [[ "$ok_scope_line" =~ ^[0-9]+$ ]] \
   && (( scope_hline < summary_line && summary_line < ok_scope_line )); then
  ok "scope audit header, summary, and ok line ordered ($scope_hline < $summary_line < $ok_scope_line)"
else
  failed "scope audit output ordering: header=$(printf '%q' "$scope_hline") summary=$(printf '%q' "$summary_line") ok=$(printf '%q' "$ok_scope_line")"
fi

# --- raw report and guest evidence in the gate output -----------------------------------
raw_ready="$(count_regex '^READY ' "$out")"
raw_stats="$(count_regex '^STATS ' "$out")"
raw_done="$(count_regex '^DONE ' "$out")"
guest_pass="$(count_lines_exact 'GUEST-PASS mounted-vm' "$out")"
kernel_fs="$(count_regex '^GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)$' "$out")"
kernel_pt="$(count_regex '^GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y$' "$out")"
guest_dev="$(count_regex '^GUEST-DEVICE /dev/fuse char=1$' "$out")"
guest_mod="$(count_regex '^GUEST-MODULE fuse loaded=1$' "$out")"
check_num_eq "raw READY line count" "$raw_ready" 1
check_num_eq "raw STATS line count" "$raw_stats" 1
check_num_eq "raw DONE line count" "$raw_done" 1
check_eq "GUEST-PASS mounted-vm line count" "1" "$guest_pass"
check_eq "GUEST-KERNEL-CONFIG CONFIG_FUSE_FS line count" "1" "$kernel_fs"
check_eq "GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH line count" "1" "$kernel_pt"
check_eq "GUEST-DEVICE /dev/fuse char=1 line count" "1" "$guest_dev"
check_eq "GUEST-MODULE fuse loaded=1 line count" "1" "$guest_mod"

# --- clean host state and read-only gate -------------------------------------------------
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

status_after_rc=1
if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git -C "$root" status --porcelain=v1 -uall > "$status_after" 2> "$tmp/status.after.err"
  status_after_rc=$?
fi
check_eq "git status after exit status" "0" "$status_after_rc"
if cmp -s "$status_before" "$status_after"; then
  ok "git status before and after gate byte-identical"
else
  failed "git status changed during the gate run"
fi

total=$((pass + fail))
echo "p7s6b runtime: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
