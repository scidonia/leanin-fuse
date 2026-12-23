#!/usr/bin/env bash
# P7S6A contract: the standalone static scope/absence audit is complete, green, and read-only.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s6_audit.sh
#
# The script records `git status --porcelain=v1 -uall`, runs the committed static audit under a
# bounded watchdog, and asserts its exit status, every required static check label exactly once,
# the 44-check summary relation, absence of runtime labels and failure/fatal output, and
# byte-identical git status before and after. The timeout is only a watchdog; no elapsed time is
# asserted.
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
  echo "ok p7s6a: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL p7s6a: $*"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s6a-audit-contract.XXXXXX")" || {
  echo "FAIL p7s6a: cannot create temporary directory"
  echo "p7s6a audit: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/audit.out"
err="$tmp/audit.err"
status_before="$tmp/status.before"
status_after="$tmp/status.after"
: > "$out"
: > "$err"
: > "$status_before"
: > "$status_after"

audit_exists=0
if [ -f "$root/tests/mounted/scope_audit.sh" ]; then
  ok "tests/mounted/scope_audit.sh present at $root/tests/mounted/scope_audit.sh"
  audit_exists=1
else
  failed "tests/mounted/scope_audit.sh is absent at $root/tests/mounted/scope_audit.sh"
fi

status_before_rc=1
if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git -C "$root" status --porcelain=v1 -uall > "$status_before" 2> "$tmp/status.before.err"
  status_before_rc=$?
fi
check_eq "git status before exit status" "0" "$status_before_rc"

audit_dispatched=0
audit_rc=1
if [ "$audit_exists" -eq 1 ]; then
  if ! command -v timeout >/dev/null 2>&1; then
    failed "watchdog timeout command is required to dispatch the static scope audit"
  elif ! cd "$root"; then
    failed "cannot enter worktree root $root"
  else
    timeout 120 bash tests/mounted/scope_audit.sh > "$out" 2> "$err"
    audit_rc=$?
    audit_dispatched=1
  fi
else
  failed "static scope audit dispatch not possible because tests/mounted/scope_audit.sh is absent"
fi

if [ "$audit_dispatched" -eq 1 ]; then
  check_eq "static scope audit exit status" "0" "$audit_rc"
  if [ "$audit_rc" -ne 0 ]; then
    echo "--- static scope audit stdout (tail) ---" >&2
    tail -n 80 "$out" >&2 || true
    echo "--- static scope audit stderr (tail) ---" >&2
    tail -n 80 "$err" >&2 || true
  fi
else
  failed "static scope audit was not dispatched"
fi

last_line=""
if [ -s "$out" ]; then
  last_line="$(tail -n 1 "$out")"
fi
check_eq "stdout final line" "ok SCOPE (44 checks)" "$last_line"

fail_scope_out="$(count_regex 'FAIL SCOPE' "$out")"
fail_scope_err="$(count_regex 'FAIL SCOPE' "$err")"
check_num_eq "stdout FAIL SCOPE line count" "$fail_scope_out" 0
check_num_eq "stderr FAIL SCOPE line count" "$fail_scope_err" 0

fatal_out="$(count_regex '(^fatal:|^error:|fatal:)' "$out")"
fatal_err="$(count_regex '(^fatal:|^error:|fatal:)' "$err")"
check_num_eq "stdout fatal/git error line count" "$fatal_out" 0
check_num_eq "stderr fatal/git error line count" "$fatal_err" 0

ep_word="epr""intln"
static_labels=(
  "base-reachable"
  "scope-path-confinement"
  "shared-surface-unstaged-unchanged"
  "shared-surface-staged-unchanged"
  "shared-no-untracked-outside"
  "nixpkgs-lock-rev-equal"
  "vm-flake-ref-equal-lock"
  "root-flake-ref-equal-original"
  "thread-detector-positive-control"
  "no-server-thread-mechanisms"
  "client-thread-allowlisted"
  "no-package-thread-mechanisms"
  "handler-passthrough-anchors"
  "openreadonly-platform-anchor"
  "openreadonly-no-outside-platform"
  "fallback-detector-positive-control"
  "no-memhandler-or-fallback-handler"
  "handler-read-branch-async-service"
  "cached-projection-bridge-detector-positive-control"
  "no-cached-projection-bridge-in-mounted-server-or-example"
  "control-executor-detector-positive-control"
  "no-control-executor-in-mounted-server-or-example"
  "runtime-handle-submit-detector-positive-control"
  "no-runtime-handle-submit-in-mounted-server-or-example"
  "sched-executor-detector-positive-control"
  "no-sched-executor-in-mounted-server-or-example"
  "start-carriers-detector-positive-control"
  "no-start-carriers-in-mounted-server-or-example"
  "packages-examples-no-p7-fallback"
  "eperm-not-masked-blocked-emit"
  "external-lock-detector-positive-control"
  "no-external-lock-token-in-runner-scripts"
  "skip-detector-positive-control"
  "runner-scripts-no-skip-commands"
  "critical-mask-detector-positive-control"
  "run-sh-no-critical-mask"
  "run-sh-nonzero-failure-exits"
  "${ep_word}-detector-positive-control"
  "runner-scripts-no-${ep_word}"
  "sleep-devfuse-detector-positive-control"
  "no-server-sleep-or-dev-fuse"
  "guest-runner-dev-fuse-allowlisted"
  "server-composition-anchors"
  "readonly-git-status-unchanged"
)
check_num_eq "required static label count" "${#static_labels[@]}" 44

for label in "${static_labels[@]}"; do
  count="$(count_lines_exact "ok SCOPE/$label" "$out")"
  if [ "$count" = "1" ]; then
    ok "static label present once: $label"
  else
    failed "static label $label: expected exactly once, observed $count"
  fi
done

runtime_evidence_labels=(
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
runtime_label_lines=0
for label in "${runtime_evidence_labels[@]}"; do
  count="$(count_lines_exact "ok SCOPE/$label" "$out")"
  runtime_label_lines=$((runtime_label_lines + count))
done
check_num_eq "static mode runtime label line count" "$runtime_label_lines" 0

all_label_lines="$(count_regex '^ok SCOPE/' "$out")"
distinct_labels="$(grep '^ok SCOPE/' "$out" 2>/dev/null | sort -u | wc -l | tr -d ' ')"
summary_checks="$(sed -nE 's/^ok SCOPE \(([0-9]+) checks\)$/\1/p' "$out" 2>/dev/null | tail -n 1)"
check_num_eq "summary check count" "$summary_checks" 44
check_eq "distinct ok SCOPE labels equal summary count" "$summary_checks" "$distinct_labels"
check_eq "ok SCOPE label lines equal distinct labels" "$distinct_labels" "$all_label_lines"

status_after_rc=1
if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git -C "$root" status --porcelain=v1 -uall > "$status_after" 2> "$tmp/status.after.err"
  status_after_rc=$?
fi
check_eq "git status after exit status" "0" "$status_after_rc"
if cmp -s "$status_before" "$status_after"; then
  ok "git status before and after byte-identical"
else
  failed "git status changed during the static audit"
fi

total=$((pass + fail))
echo "p7s6a audit: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
