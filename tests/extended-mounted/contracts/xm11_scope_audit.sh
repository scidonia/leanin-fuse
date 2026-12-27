#!/usr/bin/env bash
# XM11 contract: static/runtime scope audit and final gate completion pin ownership,
# audit detectors, README, and cleanup.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/extended-mounted/contracts/xm11_scope_audit.sh
#
# The script runs the full gate under a bounded watchdog and the static scope audit separately,
# asserting the seven gate steps, static and runtime audit outcomes, independent ownership and
# VM flake/lock identity, README presence, and unchanged repository/temp/mount/process state.
# Any failure exits nonzero; nothing is skipped.
set -u
export PYTHONDONTWRITEBYTECODE=1

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../../.." && pwd)}"
tmpbase="${TMPDIR:-/tmp}"
package_dir="$root/tests/extended-mounted"
server_path="$package_dir/.lake/build/bin/leanin-fuse-extended-mounted"
base="3d59fabf5316d789837286c8fbbd9b61e8086fec"
allowed_excludes=(
  ':(exclude)tests/extended-mounted'
  ':(exclude)Fuse/Mem.lean'
  ':(exclude)Fuse/Provider.lean'
  ':(exclude)packages/leanin-fuse/LeanInFuse/Adapter.lean'
  ':(exclude)packages/leanin-fuse/README.md'
  ':(exclude)packages/leanin-fuse/tests'
  ':(exclude)packages/leanin-fuse-device/LeanInFuseDevice.lean'
  ':(exclude)packages/leanin-fuse-device/LeanInFuseDevice'
  ':(exclude)packages/leanin-fuse-device/README.md'
  ':(exclude)packages/leanin-fuse-device/tests'
  ':(exclude)examples/cached-projection/README.md'
  ':(exclude)examples/writable-projection/README.md'
  ':(exclude)tests/device'
  ':(exclude)tests/integration'
  ':(exclude)tests/integration.contract.md'
  ':(exclude)tests/passthrough'
  ':(exclude)tests/dynamic-example'
  ':(exclude)tests/mounted'
  ':(exclude)tests/writable-mounted'
  ':(exclude)tests/dynamic'
  ':(exclude)README.md'
  ':(exclude)AGENTS.md'
  ':(exclude)ROADMAP.md'
  ':(exclude)tests/FuseMemCheck.lean'
  ':(exclude)tests/FuseDynamicCheck.lean'
  ':(exclude)tests/mem.contract.md'
  ':(exclude)tests/dynamic.contract.md'
  ':(exclude)tests/example/CachedProjectionCheck.lean'
)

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
  echo "ok xm11: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL xm11: $*"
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
  if [[ "$value" =~ ^[0-9]+$ ]] && [[ "$expected" =~ ^[0-9]+$ ]] &&
     (( 10#$value == 10#$expected )); then
    ok "$name=$value"
  else
    failed "$name: expected numeric $expected, observed $(printf '%q' "$value")"
  fi
}
check_uint_ge() {
  local name="$1" value="$2" min="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value >= min )); then
    ok "$name=$value (>=$min)"
  else
    failed "$name: expected numeric >=$min, observed $(printf '%q' "$value")"
  fi
}
check_line_once() {
  local name="$1" line="$2" file="$3"
  local count
  count="$(grep -Fxc -- "$line" "$file" 2>/dev/null || true)"
  if [ "$count" = "1" ]; then
    ok "$name present exactly once"
  else
    failed "$name: expected exactly one occurrence, observed $count: $(printf '%q' "$line")"
  fi
}
check_no_line_prefix() {
  local name="$1" pattern="$2" file1="$3" file2="$4"
  local hits
  hits="$(grep -Eh -- "$pattern" "$file1" "$file2" 2>/dev/null || true)"
  check_eq "$name" "" "$hits"
}
check_scope_line_exact() {
  local ctx="$1" file="$2" check="$3"
  if grep -Fqx "ok SCOPE/$check" "$file" 2>/dev/null; then
    ok "$ctx static check ok SCOPE/$check present"
  else
    failed "$ctx static check ok SCOPE/$check missing"
  fi
}
check_static_audit_lines() {
  local ctx="$1" file="$2"
  local -a exact_checks=(
    "base-reachable"
    "non-owned-surfaces-unchanged"
    "non-owned-untracked-absent"
    "package-files-present"
    "package-requirements-and-pins"
    "lean-toolchain-pin-v4.35.0"
    "executable-link-args"
    "vm-flake-lock-byte-identical"
    "vm-nixpkgs-pin"
    "single-pump-no-extra-executor-or-carrier"
    "server-entry-runtime-anchors"
    "no-server-post-run-stop-close"
    "forbidden-detector-negative-control"
    "composition-detector-positive-control"
    "composition-detector-negative-control"
    "handler-backing-read-refusal-no-userspace-fallback"
    "handler-fallback-detector-positive-control"
    "handler-fallback-detector-negative-control"
    "metrics-emission-wiring"
    "metrics-assertion-wiring"
    "runner-audit-wiring"
    "guest-runner-wiring"
    "vm-flake-wiring"
    "cleanup-traps-wiring"
    "report-protocol-wiring"
    "scope-audit-runtime-wiring"
    "external-lock-detector-positive-control"
    "no-external-lock-token-in-owned-files"
    "host-lock-path-detector-positive-control"
    "no-host-lock-path-in-owned-files"
    "silent-exit-dialect-detector-positive-control"
    "no-silent-exit-dialect-in-owned-runners"
    "owned-readme-content-anchors"
    "process-vocabulary-detector-positive-control"
    "process-vocabulary-detector-negative-control"
    "no-process-vocabulary-in-owned-files"
  )
  local -a forbidden_labels=(
    "pthread-create"
    "std-thread"
    "std-jthread"
    "std-thread-lean"
    "thread-create"
    "io-process-spawn"
    "control-executor"
    "handle-submit"
    "start-carriers"
    "old-device-mount"
    "old-device-sources"
    "old-device-descriptors"
    "old-pump-run"
    "old-adapter-run"
    "direct-shim-mount"
    "direct-shim-mount-writable"
    "direct-shim-unmount"
  )
  local -a composition_labels=(
    "device-run-mounted-async"
    "mount-options"
    "entry-executor"
    "carrier-loop"
    "run-on"
    "io-stop"
    "service-handle-request-async"
    "passthrough-handler-with-stats"
    "shim-open-read-only"
    "shim-open-writable"
  )
  local item label
  for item in "${exact_checks[@]}"; do
    check_scope_line_exact "$ctx" "$file" "$item"
  done
  if grep -Eq '^ok SCOPE/scope-path-confinement changed=[0-9]+$' "$file" 2>/dev/null; then
    ok "$ctx static check ok SCOPE/scope-path-confinement changed=<n> present"
  else
    failed "$ctx static check ok SCOPE/scope-path-confinement changed=<n> missing"
  fi
  for label in "${forbidden_labels[@]}"; do
    check_scope_line_exact "$ctx" "$file" "no-server-$label"
  done
  for label in "${composition_labels[@]}"; do
    check_scope_line_exact "$ctx" "$file" "composition-$label"
  done
}
check_runtime_audit_lines() {
  local ctx="$1" file="$2"
  local -a runtime_checks=(
    "runtime-host-log-present"
    "runtime-host-metrics-schema-arithmetic"
    "runtime-host-metrics-required-scopes"
    "runtime-host-session-lifecycle"
    "runtime-host-blocked-evidence"
    "runtime-host-no-failure-or-silent-exit-lines"
    "runtime-guest-log-present"
    "runtime-guest-metrics-schema-arithmetic"
    "runtime-guest-metrics-required-scopes"
    "runtime-guest-session-lifecycle"
    "runtime-guest-markers-status-zero"
    "runtime-guest-privileged-kernel-evidence"
    "runtime-guest-privileged-stats"
    "runtime-guest-no-failure-or-silent-exit-lines"
    "runtime-reports-clean-and-exact-blocked"
    "runtime-reports-supplied"
    "readonly-git-status-unchanged"
    "no-bytecode-under-owned-tree"
  )
  local item
  for item in "${runtime_checks[@]}"; do
    check_scope_line_exact "$ctx" "$file" "$item"
  done
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/x5-contract-xm11.XXXXXX")" || {
  echo "FAIL xm11: cannot create temporary directory"
  echo "xm11 static/runtime scope audit and final gate: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/run.out"
err="$tmp/run.err"
sout="$tmp/static.out"
serr="$tmp/static.err"
: > "$out"
: > "$err"
: > "$sout"
: > "$serr"

gate="$root/tests/extended-mounted/run.sh"
static_audit="$root/tests/extended-mounted/scope_audit.sh"
if [ -f "$gate" ]; then
  ok "full gate exists at $gate"
else
  failed "full gate is absent at $gate"
fi
if [ -f "$static_audit" ]; then
  ok "scope audit exists at $static_audit"
else
  failed "scope audit is absent at $static_audit"
fi
if ! command -v timeout >/dev/null 2>&1; then
  failed "watchdog timeout command is required to invoke the full gate"
fi

status_before="$(git -C "$root" status --porcelain=v1 -uall 2>&1)"
gate_trees_before="$(ls -d "${tmpbase}"/leanin-fuse-extended-mounted-gate.* 2>/dev/null | sort || true)"
xmvm_trees_before="$(ls -d "${tmpbase}"/xmvm.* 2>/dev/null | sort || true)"

# --- full gate ---------------------------------------------------------------------------
run_dispatched=0
run_rc=1
if [ -f "$gate" ] && command -v timeout >/dev/null 2>&1; then
  if cd "$root"; then
    timeout 420 bash tests/extended-mounted/run.sh > "$out" 2> "$err"
    run_rc=$?
    run_dispatched=1
  else
    failed "cannot enter worktree root $root"
  fi
else
  failed "full gate invocation was not dispatched"
fi
status_after_gate="$(git -C "$root" status --porcelain=v1 -uall 2>&1)"

if [ "$run_dispatched" -eq 1 ]; then
  check_num_eq "full gate exit status" "$run_rc" 0
  if [ "$run_rc" -ne 0 ]; then
    echo "--- full gate stdout (tail) ---" >&2
    tail -n 80 "$out" >&2 || true
    echo "--- full gate stderr (tail) ---" >&2
    tail -n 80 "$err" >&2 || true
  fi
fi

last_line="$(tail -n 1 "$out" 2>/dev/null || true)"
check_eq "gate stdout final line" "ok tests/extended-mounted/run.sh" "$last_line"
check_line_once "step build writable-projection example" \
  "ok build writable-projection example" "$out"
check_line_once "step build leanin-fuse-device package" \
  "ok build leanin-fuse-device package" "$out"
check_line_once "step build extended-mounted package" \
  "ok build extended-mounted package" "$out"
check_line_once "step host projection evidence" \
  "ok host projection evidence" "$out"
check_line_once "step host passthrough evidence" \
  "ok host passthrough evidence" "$out"
check_line_once "step privileged VM passthrough" \
  "ok privileged VM passthrough" "$out"
check_line_once "step scope audit" \
  "ok scope audit" "$out"
check_no_line_prefix "no FAIL line in gate stdout or stderr" '^FAIL ' "$out" "$err"
skip_hits="$(grep -Eih '(^|[[:space:]])skip([[:space:]]|$)' "$out" "$err" 2>/dev/null || true)"
check_eq "no skip marker in gate stdout or stderr" "" "$skip_hits"
check_no_line_prefix "no raw BLOCKED or ERROR line in gate output" '^(BLOCKED|ERROR) ' "$out" "$err"

scope_summary_count="$(grep -Ec '^ok SCOPE \([0-9]+ checks\)$' "$out" 2>/dev/null || true)"
check_uint_ge "gate contains at least two SCOPE summary lines" "$scope_summary_count" 2
scope_fail_hits="$(grep -E '^FAIL SCOPE/' "$out" "$err" 2>/dev/null || true)"
check_eq "no FAIL SCOPE line in gate output" "" "$scope_fail_hits"
check_static_audit_lines "gate" "$out"
check_runtime_audit_lines "gate" "$out"
if grep -Eq '^ok SCOPE/runtime-' "$out" 2>/dev/null; then
  ok "gate runtime audit emitted runtime check lines"
else
  failed "gate output lacks any ok SCOPE/runtime- line"
fi

# --- static audit alone ------------------------------------------------------------------
static_dispatched=0
static_rc=1
if [ -f "$static_audit" ] && command -v timeout >/dev/null 2>&1; then
  if cd "$root"; then
    timeout 120 bash tests/extended-mounted/scope_audit.sh > "$sout" 2> "$serr"
    static_rc=$?
    static_dispatched=1
  else
    failed "cannot enter worktree root $root for static audit"
  fi
else
  failed "static audit invocation was not dispatched"
fi
status_after_static="$(git -C "$root" status --porcelain=v1 -uall 2>&1)"

if [ "$static_dispatched" -eq 1 ]; then
  check_num_eq "static scope audit exit status" "$static_rc" 0
  if [ "$static_rc" -ne 0 ]; then
    echo "--- static audit stdout (tail) ---" >&2
    tail -n 60 "$sout" >&2 || true
    echo "--- static audit stderr (tail) ---" >&2
    tail -n 60 "$serr" >&2 || true
  fi
fi

static_summary_count="$(grep -Ec '^ok SCOPE \([0-9]+ checks\)$' "$sout" 2>/dev/null || true)"
check_num_eq "static audit prints exactly one SCOPE summary line" "$static_summary_count" 1
static_fail_hits="$(grep -E '^FAIL SCOPE/' "$sout" "$serr" 2>/dev/null || true)"
check_eq "no FAIL SCOPE line in static audit output" "" "$static_fail_hits"
check_static_audit_lines "static" "$sout"
static_runtime_hits="$(grep -E '^ok SCOPE/runtime-' "$sout" "$serr" 2>/dev/null || true)"
check_eq "static audit contains no runtime check line" "" "$static_runtime_hits"

# --- independent ownership and VM flake/lock checks -------------------------------------
outside_diff="$(git -C "$root" diff --name-only "$base" -- . "${allowed_excludes[@]}" 2>&1)"
check_eq "no changed non-owned path relative to base" "" "$outside_diff"
outside_untracked="$(git -C "$root" ls-files --others --exclude-standard -- . "${allowed_excludes[@]}" 2>&1)"
check_eq "no untracked path outside tests/extended-mounted" "" "$outside_untracked"
cmp_rc=1
if cmp -s "$package_dir/vm/flake.nix" "$root/tests/writable-mounted/vm/flake.nix"; then
  cmp_rc=0
fi
check_num_eq "vm flake byte-identical to writable-mounted" "$cmp_rc" 0
cmp_rc=1
if cmp -s "$package_dir/vm/flake.lock" "$root/tests/writable-mounted/vm/flake.lock"; then
  cmp_rc=0
fi
check_num_eq "vm flake.lock byte-identical to writable-mounted" "$cmp_rc" 0
if [ -s "$package_dir/README.md" ]; then
  ok "owned README.md exists and is non-empty"
else
  failed "owned README.md is absent or empty"
fi

# --- no repository writes and cleanup ----------------------------------------------------
check_eq "git status unchanged by full gate" "$status_before" "$status_after_gate"
check_eq "git status unchanged by static audit" "$status_before" "$status_after_static"
pycache_hits="$(find "$package_dir" \( -name '__pycache__' -o -name '*.pyc' \) -print 2>/dev/null | sort)"
check_eq "no __pycache__ or .pyc under tests/extended-mounted" "" "$pycache_hits"
gate_trees_after="$(ls -d "${tmpbase}"/leanin-fuse-extended-mounted-gate.* 2>/dev/null | sort || true)"
xmvm_trees_after="$(ls -d "${tmpbase}"/xmvm.* 2>/dev/null | sort || true)"
check_eq "no new gate temp tree remains" "$gate_trees_before" "$gate_trees_after"
check_eq "no new xmvm temp tree remains" "$xmvm_trees_before" "$xmvm_trees_after"
mount_hits="$(grep -E 'leanin-fuse-extended-mounted-gate\.|xmvm\.' /proc/self/mountinfo 2>/dev/null || true)"
check_eq "no mounts under gate or xmvm temp prefixes" "" "$mount_hits"

leftover=""
for proc in /proc/[0-9]*; do
  pid="${proc##*/}"
  [ "$pid" = "$$" ] && continue
  [ "$pid" = "$PPID" ] && continue
  [ -r "$proc/cmdline" ] || continue
  cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
  [ -n "$cmd" ] || continue
  case "$cmd" in
    *"$server_path"*|*"leanin-fuse-extended-mounted-gate."*|*"xmvm."*)
      leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
      ;;
  esac
done
if [ -z "$leftover" ]; then
  ok "no leftover server or VM process naming the server or temp prefixes"
else
  failed "leftover server or VM process: $leftover"
fi

total=$((pass + fail))
echo "xm11 static/runtime scope audit and final gate: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
