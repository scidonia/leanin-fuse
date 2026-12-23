#!/usr/bin/env bash
# P7S3A contract: multiple users observe changing permissions between opens and denied opens
# perform no work.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s3_permissions.sh
#
# The script invokes `timeout 900 bash tests/mounted/run.sh` from the worktree root, captures
# stdout and stderr, and parses the guest evidence lines for per-user credentials, permission
# transitions, control acknowledgments, policy-deny/allow summaries, the per-user cache line,
# and the final counter relations. The timeout is only a watchdog; no elapsed time is asserted.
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
  echo "ok p7s3a: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL p7s3a: $*"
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
# Keys may contain hyphens (`metadata-load-delta`, `generated-for`, ...).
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s3a-permissions-contract.XXXXXX")" || {
  echo "FAIL p7s3a: cannot create temporary directory"
  echo "p7s3a permissions: 0 passed, 1 failed, 1 total"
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

# --- credentials ------------------------------------------------------------------------
declare -A kv=()
declare -A cred_seen=()
cred_total="$(grep -c '^ok mounted-vm: credentials ' "$out" 2>/dev/null || true)"
check_num_eq "credentials line count" "$cred_total" 3
while IFS= read -r line; do
  [ -n "$line" ] || continue
  if ! parse_kv_payload "$line" "ok mounted-vm: credentials " kv; then
    failed "credentials line unparseable: $line"
    continue
  fi
  u="${kv[user]:-}"
  uid="${kv[uid]:-}"
  gid="${kv[gid]:-}"
  fsuid="${kv[fsuid]:-}"
  fsgid="${kv[fsgid]:-}"
  case "$u" in
    a) euid=1000; egid=100 ;;
    b) euid=2000; egid=200 ;;
    c) euid=3001; egid=3001 ;;
    *) failed "credentials unexpected user=$(printf '%q' "$u")"; continue ;;
  esac
  if [ -n "${cred_seen[$u]+x}" ]; then
    failed "credentials duplicate user=$u"
  fi
  cred_seen[$u]=1
  check_num_eq "credentials $u uid" "$uid" "$euid"
  check_num_eq "credentials $u gid" "$gid" "$egid"
  check_num_eq "credentials $u fsuid" "$fsuid" "$euid"
  check_num_eq "credentials $u fsgid" "$fsgid" "$egid"
done < <(grep '^ok mounted-vm: credentials ' "$out" 2>/dev/null || true)
for u in a b c; do
  if [ -n "${cred_seen[$u]+x}" ]; then
    ok "credentials user=$u present"
  else
    failed "credentials user=$u missing"
  fi
done

# --- permission transitions on perm.txt -------------------------------------------------
declare -A perm_expected_result=(
  [base:a]=allowed [base:b]=denied [base:c]=denied
  [owner-b:a]=denied [owner-b:b]=allowed [owner-b:c]=denied
  [restored:a]=allowed [restored:b]=denied [restored:c]=denied
)
declare -A perm_seen=()
perm_total="$(grep -c '^ok mounted-vm: user-perm ' "$out" 2>/dev/null || true)"
check_num_eq "user-perm line count" "$perm_total" 9
while IFS= read -r line; do
  [ -n "$line" ] || continue
  if ! parse_kv_payload "$line" "ok mounted-vm: user-perm " kv; then
    failed "user-perm line unparseable: $line"
    continue
  fi
  u="${kv[user]:-}"
  uid="${kv[uid]:-}"
  gid="${kv[gid]:-}"
  stage="${kv[stage]:-}"
  result="${kv[result]:-}"
  case "$u" in
    a) euid=1000; egid=100 ;;
    b) euid=2000; egid=200 ;;
    c) euid=3001; egid=3001 ;;
    *) failed "user-perm unexpected user=$(printf '%q' "$u") in: $line"; continue ;;
  esac
  check_num_eq "user-perm $stage/$u uid" "$uid" "$euid"
  check_num_eq "user-perm $stage/$u gid" "$gid" "$egid"
  key="$stage:$u"
  if [ -z "${perm_expected_result[$key]+x}" ]; then
    failed "user-perm unexpected stage=$stage user=$u in: $line"
    continue
  fi
  if [ -n "${perm_seen[$key]+x}" ]; then
    failed "user-perm duplicate stage=$stage user=$u"
  fi
  perm_seen[$key]=1
  exp="${perm_expected_result[$key]}"
  check_eq "user-perm $stage/$u result" "$exp" "$result"
  if [ "$exp" = "allowed" ]; then
    check_num_eq "user-perm $stage/$u bytes" "${kv[bytes]:-}" 38
    check_eq "user-perm $stage/$u exact" "${kv[exact]:-}" "1"
    if [ -n "${kv[errno]+x}" ]; then
      failed "user-perm $stage/$u allowed line carries errno=${kv[errno]}"
    fi
  else
    check_num_eq "user-perm $stage/$u errno" "${kv[errno]:-}" 13
    if [ -n "${kv[bytes]+x}" ] || [ -n "${kv[exact]+x}" ]; then
      failed "user-perm $stage/$u denied line carries bytes/exact"
    fi
  fi
done < <(grep '^ok mounted-vm: user-perm ' "$out" 2>/dev/null || true)
for key in base:a base:b base:c owner-b:a owner-b:b owner-b:c restored:a restored:b restored:c; do
  if [ -n "${perm_seen[$key]+x}" ]; then
    ok "user-perm $key present"
  else
    failed "user-perm $key missing"
  fi
done

# --- control acknowledgments ------------------------------------------------------------
declare -A ctrl_count=()
ctrl_total="$(grep -c '^ok mounted-vm: control ' "$out" 2>/dev/null || true)"
ctrl_parsed=0
prev_seq=0
first_seq=1
while IFS= read -r line; do
  [ -n "$line" ] || continue
  if [[ "$line" =~ ^ok\ mounted-vm:\ control\ seq=([0-9]+)\ status=ok\ detail=([^[:space:]]+)$ ]]; then
    seq="${BASH_REMATCH[1]}"
    detail="${BASH_REMATCH[2]}"
    ctrl_parsed=$((ctrl_parsed + 1))
    ctrl_count[$detail]="$(( ${ctrl_count[$detail]:-0} + 1 ))"
    if (( 10#$seq <= 0 )); then
      failed "control seq must be positive: $line"
    fi
    if [ "$first_seq" -eq 0 ] && (( 10#$seq <= 10#$prev_seq )); then
      failed "control seq not strictly increasing: prev=$prev_seq seq=$seq line=$line"
    fi
    first_seq=0
    prev_seq="$seq"
  else
    failed "control line malformed: $line"
  fi
done < <(grep '^ok mounted-vm: control ' "$out" 2>/dev/null || true)
check_num_eq "control parsed line count" "$ctrl_parsed" "$ctrl_total"
check_num_eq "control detail shadow-perm count" "${ctrl_count[shadow-perm]:-0}" 2
check_num_ge "control detail policy-deny count" "${ctrl_count[policy-deny]:-0}" 2
check_num_ge "control detail policy-mode count" "${ctrl_count[policy-mode]:-0}" 2
check_num_ge "control detail counters count" "${ctrl_count[counters]:-0}" 6

# --- policy deny/mode on docs/readme.txt ------------------------------------------------
policy_docs_total="$(grep -c '^ok mounted-vm: policy path=docs/readme.txt ' "$out" 2>/dev/null || true)"
check_num_eq "policy docs/readme line count" "$policy_docs_total" 4
check_exact_line_once "policy docs/readme deny user=a" \
  "ok mounted-vm: policy path=docs/readme.txt stage=deny user=a result=denied errno=1"
check_exact_line_once "policy docs/readme deny user=b" \
  "ok mounted-vm: policy path=docs/readme.txt stage=deny user=b result=denied errno=1"
check_exact_line_once "policy docs/readme mode user=a" \
  "ok mounted-vm: policy path=docs/readme.txt stage=mode user=a result=allowed bytes=31 exact=1"
check_exact_line_once "policy docs/readme mode user=b" \
  "ok mounted-vm: policy path=docs/readme.txt stage=mode user=b result=allowed bytes=31 exact=1"
check_exact_line_once "policy-deny docs/readme summary" \
  "ok mounted-vm: policy-deny path=docs/readme.txt fetch-delta=0 metadata-load-delta=0 metadata-persist-delta=0 opensVirtual-delta=0 deniedOpens-delta=2"

# --- policy deny/mode on small.bin ------------------------------------------------------
policy_small_total="$(grep -c '^ok mounted-vm: policy-backing path=small.bin ' "$out" 2>/dev/null || true)"
check_num_eq "policy-backing small.bin line count" "$policy_small_total" 2
check_exact_line_once "policy-backing small.bin deny user=a" \
  "ok mounted-vm: policy-backing path=small.bin stage=deny user=a result=denied errno=1"
check_exact_line_once "policy-backing small.bin mode user=a" \
  "ok mounted-vm: policy-backing path=small.bin stage=mode user=a result=allowed bytes=64 exact=1"
check_exact_line_once "policy-backing-deny small.bin summary" \
  "ok mounted-vm: policy-backing-deny path=small.bin fetch-delta=0 opensBacking-delta=0 kernelOpens-delta=0 metadata-load-delta=0 deniedOpens-delta=1"
check_exact_line_once "policy-backing-allow small.bin summary" \
  "ok mounted-vm: policy-backing-allow path=small.bin fetch-delta=1 opensBacking-delta=1 kernelOpens-delta=1 metadata-load-delta=0"
check_exact_line_once "user-cache small.bin a" \
  "ok mounted-vm: user-cache user=a uid=1000 gid=100 path=small.bin bytes=64 exact=1"

# --- final relations --------------------------------------------------------------------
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
  for key in fetches opensBacking kernelOpens kernelCloses readsBacking scopes \
      scopesNegotiated metadataPersists deniedOpens; do
    check_numeric_field "final-relations $key" "${kv[$key]:-}"
  done
  check_num_eq "final-relations fetches" "${kv[fetches]:-}" 2
  check_num_eq "final-relations opensBacking" "${kv[opensBacking]:-}" 2
  check_num_eq "final-relations kernelOpens" "${kv[kernelOpens]:-}" 2
  check_num_eq "final-relations kernelCloses" "${kv[kernelCloses]:-}" 2
  check_num_eq "final-relations readsBacking" "${kv[readsBacking]:-}" 0
  check_num_ge "final-relations scopes" "${kv[scopes]:-}" 2
  check_num_ge "final-relations scopesNegotiated" "${kv[scopesNegotiated]:-}" 2
  check_num_ge "final-relations metadataPersists" "${kv[metadataPersists]:-}" 4
  check_num_ge "final-relations deniedOpens" "${kv[deniedOpens]:-}" 9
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
echo "p7s3a permissions: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
