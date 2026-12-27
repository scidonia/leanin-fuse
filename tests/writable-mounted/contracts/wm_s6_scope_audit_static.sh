#!/usr/bin/env bash
# WM19 contract: static scope audit boundary — confinement, pins, detector controls,
# composition, wiring, README anchors, and read-only behavior.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/writable-mounted/contracts/wm_s6_scope_audit_static.sh
#
# The script invokes `timeout 120 bash tests/writable-mounted/scope_audit.sh` from the
# worktree root, captures stdout and stderr and the git status before and after, and asserts
# the audit summary, required check lines, absence of FAIL SCOPE lines, and byte-identical
# git status. Any mismatch exits nonzero; nothing is skipped.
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
  echo "ok wm19: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL wm19: $*"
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
check_exact_line() {
  local name="$1" line="$2"
  local count
  count="$(grep -Fxc -- "$line" "$out" 2>/dev/null || true)"
  if [ "$count" = "1" ]; then
    ok "$name line count=1"
  else
    failed "$name: expected exactly one line $(printf '%q' "$line"), observed count $count"
  fi
}
check_regex_count() {
  local name="$1" regex="$2" expected="$3"
  local count
  count="$(grep -Ec -- "$regex" "$out" 2>/dev/null || true)"
  if [ "$count" = "$expected" ]; then
    ok "$name count=$count"
  else
    failed "$name: expected $expected line(s) matching /$regex/, observed $count"
  fi
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/wm19-scope-audit-static-contract.XXXXXX")" || {
  echo "FAIL wm19: cannot create temporary directory"
  echo "wm19 scope audit static: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/audit.out"
err="$tmp/audit.err"
status_before="$tmp/status.before"
status_after="$tmp/status.after"
preexist="$tmp/audit-tmp.preexist"
: > "$out"
: > "$err"
: > "$status_before"
: > "$status_after"
: > "$preexist"
for d in /tmp/leanin-fuse-writable-mounted-audit.*; do
  [ -e "$d" ] && printf '%s\n' "$d" >> "$preexist"
done

audit_exists=0
if [ -f "$root/tests/writable-mounted/scope_audit.sh" ]; then
  ok "tests/writable-mounted/scope_audit.sh present at $root/tests/writable-mounted/scope_audit.sh"
  audit_exists=1
else
  failed "tests/writable-mounted/scope_audit.sh is absent at $root/tests/writable-mounted/scope_audit.sh"
fi

audit_dispatched=0
audit_rc=1
if [ "$audit_exists" -eq 1 ]; then
  if ! command -v timeout >/dev/null 2>&1; then
    failed "watchdog timeout command is required to dispatch tests/writable-mounted/scope_audit.sh"
  elif ! cd "$root"; then
    failed "cannot enter worktree root $root"
  else
    git -C "$root" status --porcelain=v1 -uall > "$status_before" 2>&1 || true
    timeout 120 bash tests/writable-mounted/scope_audit.sh > "$out" 2> "$err"
    audit_rc=$?
    git -C "$root" status --porcelain=v1 -uall > "$status_after" 2>&1 || true
    audit_dispatched=1
  fi
else
  failed "audit dispatch skipped because tests/writable-mounted/scope_audit.sh is absent"
fi

if [ "$audit_dispatched" -eq 1 ]; then
  if [ "$audit_rc" -eq 0 ]; then
    ok "scope audit exit status=0"
  else
    failed "scope audit exit status: expected 0, observed $audit_rc"
    echo "--- tests/writable-mounted/scope_audit.sh stdout (tail) ---" >&2
    tail -n 120 "$out" >&2 || true
    echo "--- tests/writable-mounted/scope_audit.sh stderr (tail) ---" >&2
    tail -n 160 "$err" >&2 || true
  fi
else
  failed "scope audit invocation was not dispatched"
fi

# --- 1. exit/summary ---------------------------------------------------------------------
if [ -s "$out" ]; then
  last_line="$(tail -n 1 "$out")"
else
  last_line=""
fi
if [[ "$last_line" =~ ^ok\ SCOPE\ \(([0-9]+)\ checks\)$ ]]; then
  summary_count="${BASH_REMATCH[1]}"
  if (( 10#$summary_count > 0 )); then
    ok "final stdout summary line ok SCOPE (${summary_count} checks) positive"
  else
    failed "final stdout summary check count must be positive, observed ${summary_count}"
  fi
else
  failed "final stdout line: expected /^ok SCOPE \\([0-9]+ checks\\)$/, observed $(printf '%q' "$last_line")"
fi
fail_scope_out="$(grep -c '^FAIL SCOPE/' "$out" 2>/dev/null || true)"
fail_scope_err="$(grep -c '^FAIL SCOPE/' "$err" 2>/dev/null || true)"
check_eq "stdout FAIL SCOPE/ line count" "0" "$fail_scope_out"
check_eq "stderr FAIL SCOPE/ line count" "0" "$fail_scope_err"

# --- 2. confinement/pins/protected surfaces ----------------------------------------------
check_exact_line "base-reachable" "ok SCOPE/base-reachable"
check_regex_count "scope-path-confinement changed=<n>" \
  '^ok SCOPE/scope-path-confinement changed=[0-9]+$' 1
changed_line="$(grep -m1 -E '^ok SCOPE/scope-path-confinement changed=[0-9]+$' "$out" 2>/dev/null || true)"
if [ -n "$changed_line" ]; then
  changed_n="${changed_line##*changed=}"
  if (( 10#$changed_n >= 1 )); then
    ok "scope-path-confinement changed=${changed_n} >= 1"
  else
    failed "scope-path-confinement changed=${changed_n} (expected >= 1)"
  fi
fi
check_exact_line "non-owned-surfaces-unchanged" "ok SCOPE/non-owned-surfaces-unchanged"
check_exact_line "non-owned-untracked-absent" "ok SCOPE/non-owned-untracked-absent"
check_exact_line "package-files-present" "ok SCOPE/package-files-present"
check_exact_line "lean-toolchain-pin-v4.35.0" "ok SCOPE/lean-toolchain-pin-v4.35.0"
check_exact_line "package-requirements-and-pins" "ok SCOPE/package-requirements-and-pins"
check_exact_line "vm-nixpkgs-pin" "ok SCOPE/vm-nixpkgs-pin"
check_regex_count "server-sources-present count=<n>" \
  '^ok SCOPE/server-sources-present count=[0-9]+$' 1
sources_line="$(grep -m1 -E '^ok SCOPE/server-sources-present count=[0-9]+$' "$out" 2>/dev/null || true)"
if [ -n "$sources_line" ]; then
  sources_n="${sources_line##*count=}"
  if (( 10#$sources_n >= 1 )); then
    ok "server-sources-present count=${sources_n} >= 1"
  else
    failed "server-sources-present count=${sources_n} (expected >= 1)"
  fi
fi

# --- 3. forbidden-token controls and composition -----------------------------------------
check_exact_line "forbidden-detector-negative-control" "ok SCOPE/forbidden-detector-negative-control"
check_exact_line "single-pump-no-extra-executor-or-carrier" "ok SCOPE/single-pump-no-extra-executor-or-carrier"
check_exact_line "composition-detector-positive-control" "ok SCOPE/composition-detector-positive-control"
check_exact_line "composition-detector-negative-control" "ok SCOPE/composition-detector-negative-control"
for label in pthread-create std-thread std-thread-lean thread-create io-process-spawn \
             control-executor handle-submit start-carriers old-device-mount \
             old-device-sources old-device-descriptors old-pump-run old-adapter-run \
             direct-shim-mount direct-shim-mount-writable direct-shim-unmount; do
  check_exact_line "forbidden-${label}-detector-positive-control" \
    "ok SCOPE/forbidden-${label}-detector-positive-control"
  check_exact_line "no-server-${label}" "ok SCOPE/no-server-${label}"
done
for label in device-run-mounted-async mount-options entry-executor carrier-loop run-on \
             io-stop service-handle-request-async passthrough-handler-with-stats \
             shim-open-writable; do
  check_exact_line "composition-${label}" "ok SCOPE/composition-${label}"
done
check_exact_line "server-entry-runtime-anchors" "ok SCOPE/server-entry-runtime-anchors"
check_exact_line "post-run-stop-close-detector-positive-control" \
  "ok SCOPE/post-run-stop-close-detector-positive-control"
check_exact_line "post-run-stop-close-detector-negative-control" \
  "ok SCOPE/post-run-stop-close-detector-negative-control"
check_exact_line "no-server-post-run-stop-close" "ok SCOPE/no-server-post-run-stop-close"
check_exact_line "handler-backing-read-refusal-no-userspace-fallback" \
  "ok SCOPE/handler-backing-read-refusal-no-userspace-fallback"
check_exact_line "handler-fallback-detector-positive-control" \
  "ok SCOPE/handler-fallback-detector-positive-control"
check_exact_line "handler-fallback-detector-negative-control" \
  "ok SCOPE/handler-fallback-detector-negative-control"
check_exact_line "platform-openreadonly-cache-anchor" \
  "ok SCOPE/platform-openreadonly-cache-anchor"
check_exact_line "openreadonly-detector-positive-control" \
  "ok SCOPE/openreadonly-detector-positive-control"
check_exact_line "openreadonly-platform-only" "ok SCOPE/openreadonly-platform-only"
check_exact_line "passthrough-openwritable-and-handler-anchor" \
  "ok SCOPE/passthrough-openwritable-and-handler-anchor"
check_exact_line "projection-server-single-handler-anchor" \
  "ok SCOPE/projection-server-single-handler-anchor"

# --- 4. wiring/audit/readme/failure honesty ----------------------------------------------
for label in metrics-emission-wiring metrics-assertion-wiring runner-audit-wiring \
             guest-runner-wiring vm-flake-wiring scope-audit-runtime-wiring \
             external-lock-detector-positive-control no-external-lock-token-in-owned-runners \
             host-lock-path-detector-positive-control no-host-lock-path-in-owned-files \
             silent-exit-dialect-detector-positive-control no-silent-exit-dialect-in-owned-runners \
             critical-mask-detector-positive-control run-sh-no-critical-mask \
             explicit-nonzero-failure-anchors owned-readme-content-anchors \
             readonly-git-status-unchanged; do
  check_exact_line "${label}" "ok SCOPE/${label}"
done

# --- 5. read-only ------------------------------------------------------------------------
if [ "$audit_dispatched" -eq 1 ] && cmp -s "$status_before" "$status_after"; then
  ok "git status --porcelain=v1 -uall byte-identical before and after"
else
  failed "git status --porcelain=v1 -uall changed during scope audit"
fi

new_audit_trees=""
for d in /tmp/leanin-fuse-writable-mounted-audit.*; do
  [ -e "$d" ] || continue
  if ! grep -Fxq -- "$d" "$preexist"; then
    new_audit_trees="${new_audit_trees}${new_audit_trees:+ }$d"
  fi
done
if [ -z "$new_audit_trees" ]; then
  ok "no new /tmp/leanin-fuse-writable-mounted-audit.* temporary tree remains"
else
  failed "temporary audit tree remains: $new_audit_trees"
fi

total=$((pass + fail))
echo "wm19 scope audit static: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
