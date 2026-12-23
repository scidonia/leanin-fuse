#!/usr/bin/env bash
# P7S3C contract: shadowed and remapped entries stay in userspace; cache scope isolation.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s3_userspace.sh
#
# The script invokes `timeout 900 bash tests/mounted/run.sh` from the worktree root, captures
# stdout and stderr, and parses the guest evidence lines for shadow/remap reads, userspace
# content and counters, cache scope/content isolation, and the raw STATS/final relations. The
# timeout is only a watchdog; no elapsed time is asserted.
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
  echo "ok p7s3c: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL p7s3c: $*"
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
check_num_ge() {
  local name="$1" value="$2" min="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value >= min )); then
    ok "$name=$value (>=$min)"
  else
    failed "$name: expected numeric >=$min, observed $(printf '%q' "$value")"
  fi
}

# Parse a `key=value ...` token sequence after a fixed prefix into an associative array.
# Values must not contain spaces; duplicate keys or non key=value tokens are rejected.
# Keys may contain hyphens (`readsVirtual-delta`, `shadow-files`, ...).
parse_kv_payload() {
  local line="$1" prefix="$2" out_name="$3"
  local -n out="$out_name"
  out=()
  if [[ "$line" != "$prefix"* ]]; then
    return 1
  fi
  local rest="${line#"$prefix"}"
  local -a tokens=()
  read -r -a tokens <<< "$rest"
  if [ "${#tokens[@]}" -eq 0 ]; then
    return 1
  fi
  local token key value
  for token in "${tokens[@]}"; do
    if [[ "$token" =~ ^([A-Za-z0-9_-]+)=(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      value="${BASH_REMATCH[2]}"
      if [ -n "${out[$key]+x}" ]; then
        return 1
      fi
      out[$key]="$value"
    else
      return 1
    fi
  done
  return 0
}

check_exact_line_once() {
  local name="$1" expected="$2" count
  count="$(grep -Fxc -- "$expected" "$out" 2>/dev/null || true)"
  check_num_eq "$name exact line count" "$count" 1
}

check_numeric_field() {
  local name="$1" value="$2"
  if [[ "$value" =~ ^[0-9]+$ ]]; then
    ok "$name=$value"
  else
    failed "$name: expected numeric, observed $(printf '%q' "$value")"
  fi
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s3c-userspace-contract.XXXXXX")" || {
  echo "FAIL p7s3c: cannot create temporary directory"
  echo "p7s3c userspace: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/run_gate.out"
err="$tmp/run_gate.err"
: > "$out"
: > "$err"

gate_exists=0
if [ -f "$root/tests/mounted/run.sh" ]; then
  ok "tests/mounted/run.sh present at $root/tests/mounted/run.sh"
  gate_exists=1
else
  failed "tests/mounted/run.sh is absent at $root/tests/mounted/run.sh"
fi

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
  failed "gate dispatch skipped because tests/mounted/run.sh is absent"
fi

if [ "$gate_dispatched" -eq 1 ]; then
  if [ "$gate_rc" -eq 0 ]; then
    ok "gate exit status=0"
  else
    failed "gate exit status: expected 0, observed $gate_rc"
    echo "--- tests/mounted/run.sh stdout (tail) ---" >&2
    tail -n 80 "$out" >&2 || true
    echo "--- tests/mounted/run.sh stderr (tail) ---" >&2
    tail -n 120 "$err" >&2 || true
  fi
else
  failed "gate invocation was not dispatched"
fi

# --- gate output boundary lines ---------------------------------------------------------
if [ -f "$out" ] && [ -s "$out" ]; then
  last_line="$(tail -n 1 "$out")"
else
  last_line=""
fi
check_eq "stdout final line" "ok tests/mounted/run.sh" "$last_line"
check_num_eq "stdout ok host evidence line count" \
  "$(grep -c '^ok host evidence$' "$out" 2>/dev/null || true)" 1
check_num_eq "stdout ok privileged VM passthrough line count" \
  "$(grep -c '^ok privileged VM passthrough$' "$out" 2>/dev/null || true)" 1
check_num_eq "stdout FAIL line count" \
  "$(grep -c '^FAIL ' "$out" 2>/dev/null || true)" 0
check_num_eq "stderr FAIL line count" \
  "$(grep -c '^FAIL ' "$err" 2>/dev/null || true)" 0
check_num_eq "GUEST-PASS mounted-vm line count" \
  "$(grep -c '^GUEST-PASS mounted-vm$' "$out" 2>/dev/null || true)" 1
check_num_eq "raw READY line count" \
  "$(grep -c '^READY ' "$out" 2>/dev/null || true)" 1
check_num_eq "raw STATS line count" \
  "$(grep -c '^STATS ' "$out" 2>/dev/null || true)" 1
check_num_eq "raw DONE line count" \
  "$(grep -c '^DONE ' "$out" 2>/dev/null || true)" 1
check_num_eq "guest mounted READY line count" \
  "$(grep -c '^ok mounted-vm: READY ' "$out" 2>/dev/null || true)" 1

# --- shadowed/remapped userspace reads --------------------------------------------------
declare -A kv=()
declare -A shadow_seen=()
shadow_total="$(grep -c '^ok mounted-vm: user-shadow ' "$out" 2>/dev/null || true)"
check_num_eq "user-shadow line count" "$shadow_total" 3
while IFS= read -r line; do
  [ -n "$line" ] || continue
  if ! parse_kv_payload "$line" "ok mounted-vm: user-shadow " kv; then
    failed "user-shadow line unparseable: $line"
    continue
  fi
  u="${kv[user]:-}"
  uid="${kv[uid]:-}"
  gid="${kv[gid]:-}"
  case "$u" in
    a) euid=1000; egid=100 ;;
    b) euid=2000; egid=200 ;;
    c) euid=3001; egid=3001 ;;
    *) failed "user-shadow unexpected user=$(printf '%q' "$u") in: $line"; continue ;;
  esac
  if [ -n "${shadow_seen[$u]+x}" ]; then
    failed "user-shadow duplicate user=$u"
  fi
  shadow_seen[$u]=1
  check_num_eq "user-shadow $u uid" "$uid" "$euid"
  check_num_eq "user-shadow $u gid" "$gid" "$egid"
  check_eq "user-shadow $u path" "shadowed.txt" "${kv[path]:-}"
  check_num_eq "user-shadow $u bytes" "${kv[bytes]:-}" 25
  check_eq "user-shadow $u exact" "1" "${kv[exact]:-}"
done < <(grep '^ok mounted-vm: user-shadow ' "$out" 2>/dev/null || true)
for u in a b c; do
  if [ -n "${shadow_seen[$u]+x}" ]; then
    ok "user-shadow user=$u present"
  else
    failed "user-shadow user=$u missing"
  fi
done

declare -A remap_seen=()
remap_total="$(grep -c '^ok mounted-vm: user-remap ' "$out" 2>/dev/null || true)"
check_num_eq "user-remap line count" "$remap_total" 3
while IFS= read -r line; do
  [ -n "$line" ] || continue
  if ! parse_kv_payload "$line" "ok mounted-vm: user-remap " kv; then
    failed "user-remap line unparseable: $line"
    continue
  fi
  u="${kv[user]:-}"
  uid="${kv[uid]:-}"
  gid="${kv[gid]:-}"
  case "$u" in
    a) euid=1000; egid=100 ;;
    b) euid=2000; egid=200 ;;
    c) euid=3001; egid=3001 ;;
    *) failed "user-remap unexpected user=$(printf '%q' "$u") in: $line"; continue ;;
  esac
  if [ -n "${remap_seen[$u]+x}" ]; then
    failed "user-remap duplicate user=$u"
  fi
  remap_seen[$u]=1
  check_num_eq "user-remap $u uid" "$uid" "$euid"
  check_num_eq "user-remap $u gid" "$gid" "$egid"
  check_eq "user-remap $u path" "alias/readme.txt" "${kv[path]:-}"
  check_num_eq "user-remap $u bytes" "${kv[bytes]:-}" 31
  check_eq "user-remap $u exact" "1" "${kv[exact]:-}"
done < <(grep '^ok mounted-vm: user-remap ' "$out" 2>/dev/null || true)
for u in a b c; do
  if [ -n "${remap_seen[$u]+x}" ]; then
    ok "user-remap user=$u present"
  else
    failed "user-remap user=$u missing"
  fi
done

# --- userspace content and counters -----------------------------------------------------
check_exact_line_once "userspace-content" \
  "ok mounted-vm: userspace-content shadow-identical=1 remap-identical=1 users=3"

uc_total="$(grep -c '^ok mounted-vm: userspace-counters ' "$out" 2>/dev/null || true)"
check_num_eq "userspace-counters line count" "$uc_total" 1
uc_line="$(grep -m1 '^ok mounted-vm: userspace-counters ' "$out" 2>/dev/null || true)"
uc_parsed=0
if [ "$uc_total" = "1" ] && parse_kv_payload "$uc_line" "ok mounted-vm: userspace-counters " kv; then
  ok "userspace-counters parsed"
  uc_parsed=1
else
  failed "userspace-counters: expected exactly one parseable line, observed count $uc_total"
fi
if [ "$uc_parsed" -eq 1 ]; then
  for key in opensVirtual-delta readsVirtual-delta opensBacking-delta readsBacking-delta \
      kernelOpens-delta fetches-delta metadata-load-delta; do
    check_numeric_field "userspace-counters $key" "${kv[$key]:-}"
  done
  check_num_eq "userspace-counters opensVirtual-delta" "${kv[opensVirtual-delta]:-}" 6
  check_num_ge "userspace-counters readsVirtual-delta" "${kv[readsVirtual-delta]:-}" 6
  check_num_eq "userspace-counters opensBacking-delta" "${kv[opensBacking-delta]:-}" 0
  check_num_eq "userspace-counters readsBacking-delta" "${kv[readsBacking-delta]:-}" 0
  check_num_eq "userspace-counters kernelOpens-delta" "${kv[kernelOpens-delta]:-}" 0
  check_num_eq "userspace-counters fetches-delta" "${kv[fetches-delta]:-}" 0
  check_num_eq "userspace-counters metadata-load-delta" "${kv[metadata-load-delta]:-}" 0
fi

# --- cache scope and content isolation --------------------------------------------------
ci_total="$(grep -c '^ok mounted-vm: cache-isolation ' "$out" 2>/dev/null || true)"
check_num_eq "cache-isolation line count" "$ci_total" 1
ci_line="$(grep -m1 '^ok mounted-vm: cache-isolation ' "$out" 2>/dev/null || true)"
ci_parsed=0
if [ "$ci_total" = "1" ] && parse_kv_payload "$ci_line" "ok mounted-vm: cache-isolation " kv; then
  ok "cache-isolation parsed"
  ci_parsed=1
else
  failed "cache-isolation: expected exactly one parseable line, observed count $ci_total"
fi
if [ "$ci_parsed" -eq 1 ]; then
  check_num_ge "cache-isolation files" "${kv[files]:-}" 4
  check_num_eq "cache-isolation shadow-files" "${kv[shadow-files]:-}" 0
  check_num_eq "cache-isolation alias-files" "${kv[alias-files]:-}" 0
  check_eq "cache-isolation c-scope-absent" "1" "${kv[c-scope-absent]:-}"
  check_eq "cache-isolation exact" "1" "${kv[exact]:-}"
fi

check_exact_line_once "cache-content" \
  "ok mounted-vm: cache-content root-metadata-v1=1 a-metadata-v10=1 b-metadata-v1=1 a-small-exact=1 root-backing-exact=1"

# --- raw STATS and final relations ------------------------------------------------------
stats_total="$(grep -c '^STATS ' "$out" 2>/dev/null || true)"
check_num_eq "raw STATS line count (relations)" "$stats_total" 1
stats_line="$(grep -m1 '^STATS ' "$out" 2>/dev/null || true)"
stats_parsed=0
declare -A stats_kv=()
if [ "$stats_total" = "1" ] && parse_kv_payload "$stats_line" "STATS " stats_kv; then
  ok "raw STATS parsed"
  stats_parsed=1
else
  failed "raw STATS: expected exactly one parseable line, observed count $stats_total"
fi
if [ "$stats_parsed" -eq 1 ]; then
  check_numeric_field "raw STATS readsBacking" "${stats_kv[readsBacking]:-}"
  check_numeric_field "raw STATS kernelOpens" "${stats_kv[kernelOpens]:-}"
  check_numeric_field "raw STATS kernelCloses" "${stats_kv[kernelCloses]:-}"
  check_numeric_field "raw STATS activeEntries" "${stats_kv[activeEntries]:-}"
  check_numeric_field "raw STATS activeHandles" "${stats_kv[activeHandles]:-}"
  check_numeric_field "raw STATS registerFailures" "${stats_kv[registerFailures]:-}"
  check_numeric_field "raw STATS releaseFailures" "${stats_kv[releaseFailures]:-}"
  check_numeric_field "raw STATS closeFailures" "${stats_kv[closeFailures]:-}"
  check_numeric_field "raw STATS scopes" "${stats_kv[scopes]:-}"
  check_numeric_field "raw STATS scopesNegotiated" "${stats_kv[scopesNegotiated]:-}"
  check_num_eq "raw STATS readsBacking" "${stats_kv[readsBacking]:-}" 0
  check_num_eq "raw STATS activeEntries" "${stats_kv[activeEntries]:-}" 0
  check_num_eq "raw STATS activeHandles" "${stats_kv[activeHandles]:-}" 0
  check_num_eq "raw STATS registerFailures" "${stats_kv[registerFailures]:-}" 0
  check_num_eq "raw STATS releaseFailures" "${stats_kv[releaseFailures]:-}" 0
  check_num_eq "raw STATS closeFailures" "${stats_kv[closeFailures]:-}" 0
  check_num_ge "raw STATS scopes" "${stats_kv[scopes]:-}" 2
  check_num_ge "raw STATS scopesNegotiated" "${stats_kv[scopesNegotiated]:-}" 2
  ko="${stats_kv[kernelOpens]:-}"
  kc="${stats_kv[kernelCloses]:-}"
  if [[ "$ko" =~ ^[0-9]+$ ]] && [[ "$kc" =~ ^[0-9]+$ ]] && (( 10#$kc == 10#$ko )); then
    ok "raw STATS kernelCloses=$kc equals kernelOpens=$ko"
  else
    failed "raw STATS kernelCloses: observed $(printf '%q' "$kc"), kernelOpens $(printf '%q' "$ko")"
  fi
fi

fr_total="$(grep -c '^ok mounted-vm: final-relations ' "$out" 2>/dev/null || true)"
check_num_eq "final-relations line count" "$fr_total" 1
fr_line="$(grep -m1 '^ok mounted-vm: final-relations ' "$out" 2>/dev/null || true)"
fr_parsed=0
if [ "$fr_total" = "1" ] && parse_kv_payload "$fr_line" "ok mounted-vm: final-relations " kv; then
  ok "final-relations parsed"
  fr_parsed=1
else
  failed "final-relations: expected exactly one parseable line, observed count $fr_total"
fi
if [ "$fr_parsed" -eq 1 ]; then
  check_numeric_field "final-relations readsBacking" "${kv[readsBacking]:-}"
  check_numeric_field "final-relations kernelOpens" "${kv[kernelOpens]:-}"
  check_numeric_field "final-relations kernelCloses" "${kv[kernelCloses]:-}"
  check_numeric_field "final-relations scopes" "${kv[scopes]:-}"
  check_numeric_field "final-relations scopesNegotiated" "${kv[scopesNegotiated]:-}"
  check_num_eq "final-relations readsBacking" "${kv[readsBacking]:-}" 0
  check_num_ge "final-relations scopes" "${kv[scopes]:-}" 2
  check_num_ge "final-relations scopesNegotiated" "${kv[scopesNegotiated]:-}" 2
  ko="${kv[kernelOpens]:-}"
  kc="${kv[kernelCloses]:-}"
  if [[ "$ko" =~ ^[0-9]+$ ]] && [[ "$kc" =~ ^[0-9]+$ ]] && (( 10#$kc == 10#$ko )); then
    ok "final-relations kernelCloses=$kc equals kernelOpens=$ko"
  else
    failed "final-relations kernelCloses: observed $(printf '%q' "$kc"), kernelOpens $(printf '%q' "$ko")"
  fi
fi

# --- clean host state after the gate returns --------------------------------------------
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
echo "p7s3c userspace: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
