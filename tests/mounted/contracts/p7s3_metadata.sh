#!/usr/bin/env bash
# P7S3B contract: per-user `.metadata.json` content and pinned virtual snapshots across
# updates and users.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s3_metadata.sh
#
# The script invokes `timeout 900 bash tests/mounted/run.sh` from the worktree root, captures
# stdout and stderr, and parses the guest evidence lines for per-user metadata, remap content,
# held-handle isolation, the metadata control acknowledgment, the pinned-snapshot relation, and
# per-user metadata cache entries. The timeout is only a watchdog; no elapsed time is asserted.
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
  echo "ok p7s3b: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL p7s3b: $*"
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
# Keys may contain hyphens (`generated-for`, `old-version`, ...).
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

check_exact_line_at_least() {
  local name="$1" expected="$2" min="$3" count
  count="$(grep -Fxc -- "$expected" "$out" 2>/dev/null || true)"
  check_num_ge "$name exact line count" "$count" "$min"
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s3b-metadata-contract.XXXXXX")" || {
  echo "FAIL p7s3b: cannot create temporary directory"
  echo "p7s3b metadata: 0 passed, 1 failed, 1 total"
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

# --- control acknowledgments ------------------------------------------------------------
declare -A kv=()
declare -A ctrl_count=()
ctrl_total="$(grep -c '^ok mounted-vm: control ' "$out" 2>/dev/null || true)"
ctrl_parsed=0
prev_seq=0
first_seq=1
metadata_ctrl_line_no=0
line_no=0
while IFS= read -r line; do
  line_no=$((line_no + 1))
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
    if [ "$detail" = "metadata" ] && [ "$metadata_ctrl_line_no" -eq 0 ]; then
      metadata_ctrl_line_no="$line_no"
    fi
  else
    failed "control line malformed: $line"
  fi
done < <(grep '^ok mounted-vm: control ' "$out" 2>/dev/null || true)
check_num_eq "control parsed line count" "$ctrl_parsed" "$ctrl_total"
check_num_ge "control detail metadata count" "${ctrl_count[metadata]:-0}" 1
if [ "$metadata_ctrl_line_no" -gt 0 ]; then
  ok "control metadata acknowledgment present"
else
  failed "control metadata acknowledgment missing"
fi

# --- per-user docs and alias metadata ---------------------------------------------------
meta_total="$(grep -c '^ok mounted-vm: user-metadata ' "$out" 2>/dev/null || true)"
meta_parsed=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  if ! parse_kv_payload "$line" "ok mounted-vm: user-metadata " kv; then
    failed "user-metadata line unparseable: $line"
    continue
  fi
  meta_parsed=$((meta_parsed + 1))
  u="${kv[user]:-}"
  uid="${kv[uid]:-}"
  gid="${kv[gid]:-}"
  path="${kv[path]:-}"
  version="${kv[version]:-}"
  genfor="${kv[generated-for]:-}"
  bytes="${kv[bytes]:-}"
  exact="${kv[exact]:-}"
  case "$u" in
    a) euid=1000; egid=100 ;;
    b) euid=2000; egid=200 ;;
    *) failed "user-metadata unexpected user=$(printf '%q' "$u") in: $line"; continue ;;
  esac
  check_num_eq "user-metadata $u uid" "$uid" "$euid"
  check_num_eq "user-metadata $u gid" "$gid" "$egid"
  check_eq "user-metadata $u generated-for" "uid=${euid},gid=${egid}" "$genfor"
  check_eq "user-metadata $u path" "docs/.metadata.json" "$path"
  check_eq "user-metadata $u exact" "1" "$exact"
  if [ "$u" = "b" ]; then
    check_eq "user-metadata b version unchanged" "1" "$version"
    check_num_eq "user-metadata b bytes unchanged" "$bytes" 108
  else
    case "$version" in
      1) check_num_eq "user-metadata a v1 bytes" "$bytes" 108 ;;
      10) check_num_eq "user-metadata a v10 bytes" "$bytes" 110 ;;
      *) failed "user-metadata a unexpected version=$(printf '%q' "$version")" ;;
    esac
  fi
done < <(grep '^ok mounted-vm: user-metadata ' "$out" 2>/dev/null || true)
check_num_eq "user-metadata parsed line count" "$meta_parsed" "$meta_total"
check_exact_line_once "user-metadata a v1" \
  "ok mounted-vm: user-metadata user=a uid=1000 gid=100 path=docs/.metadata.json version=1 generated-for=uid=1000,gid=100 bytes=108 exact=1"
check_exact_line_once "user-metadata b v1" \
  "ok mounted-vm: user-metadata user=b uid=2000 gid=200 path=docs/.metadata.json version=1 generated-for=uid=2000,gid=200 bytes=108 exact=1"
check_exact_line_once "user-metadata a v10" \
  "ok mounted-vm: user-metadata user=a uid=1000 gid=100 path=docs/.metadata.json version=10 generated-for=uid=1000,gid=100 bytes=110 exact=1"

meta_remap_total="$(grep -c '^ok mounted-vm: user-metadata-remap ' "$out" 2>/dev/null || true)"
meta_remap_parsed=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  if ! parse_kv_payload "$line" "ok mounted-vm: user-metadata-remap " kv; then
    failed "user-metadata-remap line unparseable: $line"
    continue
  fi
  meta_remap_parsed=$((meta_remap_parsed + 1))
  u="${kv[user]:-}"
  uid="${kv[uid]:-}"
  gid="${kv[gid]:-}"
  path="${kv[path]:-}"
  version="${kv[version]:-}"
  bytes="${kv[bytes]:-}"
  exact="${kv[exact]:-}"
  case "$u" in
    a) euid=1000; egid=100 ;;
    b) euid=2000; egid=200 ;;
    *) failed "user-metadata-remap unexpected user=$(printf '%q' "$u") in: $line"; continue ;;
  esac
  check_num_eq "user-metadata-remap $u uid" "$uid" "$euid"
  check_num_eq "user-metadata-remap $u gid" "$gid" "$egid"
  check_eq "user-metadata-remap $u path" "alias/.metadata.json" "$path"
  check_eq "user-metadata-remap $u exact" "1" "$exact"
  if [ "$u" = "b" ]; then
    check_eq "user-metadata-remap b version unchanged" "1" "$version"
    check_num_eq "user-metadata-remap b bytes unchanged" "$bytes" 108
  else
    case "$version" in
      1) check_num_eq "user-metadata-remap a v1 bytes" "$bytes" 108 ;;
      10) check_num_eq "user-metadata-remap a v10 bytes" "$bytes" 110 ;;
      *) failed "user-metadata-remap a unexpected version=$(printf '%q' "$version")" ;;
    esac
  fi
done < <(grep '^ok mounted-vm: user-metadata-remap ' "$out" 2>/dev/null || true)
check_num_eq "user-metadata-remap parsed line count" "$meta_remap_parsed" "$meta_remap_total"
check_exact_line_once "user-metadata-remap a v1" \
  "ok mounted-vm: user-metadata-remap user=a uid=1000 gid=100 path=alias/.metadata.json version=1 bytes=108 exact=1"
check_exact_line_once "user-metadata-remap b v1" \
  "ok mounted-vm: user-metadata-remap user=b uid=2000 gid=200 path=alias/.metadata.json version=1 bytes=108 exact=1"
check_exact_line_once "user-metadata-remap a v10" \
  "ok mounted-vm: user-metadata-remap user=a uid=1000 gid=100 path=alias/.metadata.json version=10 bytes=110 exact=1"

if [ "$(grep -c '^ok mounted-vm: user-metadata .*generated-for=uid=1000,gid=100 ' "$out" 2>/dev/null || true)" -gt 0 ] \
  && [ "$(grep -c '^ok mounted-vm: user-metadata .*generated-for=uid=2000,gid=200 ' "$out" 2>/dev/null || true)" -gt 0 ]; then
  ok "A and B metadata generated-for differ as bound"
else
  failed "A and B metadata generated-for bindings incomplete"
fi

# --- held-handle isolation before update ------------------------------------------------
check_exact_line_once "metadata-isolation-fd" \
  "ok mounted-vm: metadata-isolation-fd user=a uid=1000 gid=100 after-user=b pinned=1 bytes=108 exact=1"

# --- pinned snapshot relation -----------------------------------------------------------
snap_total="$(grep -c '^ok mounted-vm: metadata-snapshot ' "$out" 2>/dev/null || true)"
check_num_eq "metadata-snapshot line count" "$snap_total" 1
snap_line="$(grep -m1 '^ok mounted-vm: metadata-snapshot ' "$out" 2>/dev/null || true)"
snap_parsed=0
if [ "$snap_total" = "1" ] && parse_kv_payload "$snap_line" "ok mounted-vm: metadata-snapshot " kv; then
  ok "metadata-snapshot parsed"
  snap_parsed=1
else
  failed "metadata-snapshot: expected exactly one parseable line, observed count $snap_total"
fi
if [ "$snap_parsed" -eq 1 ]; then
  check_eq "metadata-snapshot user" "a" "${kv[user]:-}"
  check_num_eq "metadata-snapshot old-version" "${kv[old-version]:-}" 1
  check_num_eq "metadata-snapshot old-bytes" "${kv[old-bytes]:-}" 108
  check_eq "metadata-snapshot after-control" "1" "${kv[after-control]:-}"
  check_eq "metadata-snapshot after-new-open" "1" "${kv[after-new-open]:-}"
  check_eq "metadata-snapshot after-user-b" "1" "${kv[after-user-b]:-}"
  check_num_eq "metadata-snapshot new-version" "${kv[new-version]:-}" 10
  check_num_eq "metadata-snapshot new-bytes" "${kv[new-bytes]:-}" 110
  check_num_eq "metadata-snapshot b-version" "${kv[b-version]:-}" 1
  check_num_eq "metadata-snapshot b-bytes" "${kv[b-bytes]:-}" 108
  check_eq "metadata-snapshot pinned" "1" "${kv[pinned]:-}"
fi

# --- per-user persistent metadata cache -------------------------------------------------
cache_docs_total="$(grep -c '^ok mounted-vm: user-cache .*path=docs/.metadata.json ' "$out" 2>/dev/null || true)"
cache_docs_parsed=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  if ! parse_kv_payload "$line" "ok mounted-vm: user-cache " kv; then
    failed "user-cache line unparseable: $line"
    continue
  fi
  [ "${kv[path]:-}" = "docs/.metadata.json" ] || continue
  cache_docs_parsed=$((cache_docs_parsed + 1))
  u="${kv[user]:-}"
  uid="${kv[uid]:-}"
  gid="${kv[gid]:-}"
  version="${kv[version]:-}"
  bytes="${kv[bytes]:-}"
  exact="${kv[exact]:-}"
  case "$u" in
    a) euid=1000; egid=100 ;;
    b) euid=2000; egid=200 ;;
    *) failed "user-cache docs unexpected user=$(printf '%q' "$u") in: $line"; continue ;;
  esac
  check_num_eq "user-cache docs $u uid" "$uid" "$euid"
  check_num_eq "user-cache docs $u gid" "$gid" "$egid"
  check_eq "user-cache docs $u exact" "1" "$exact"
  if [ "$u" = "b" ]; then
    check_eq "user-cache docs b version unchanged" "1" "$version"
    check_num_eq "user-cache docs b bytes unchanged" "$bytes" 108
  else
    case "$version" in
      1) check_num_eq "user-cache docs a v1 bytes" "$bytes" 108 ;;
      10) check_num_eq "user-cache docs a v10 bytes" "$bytes" 110 ;;
      *) failed "user-cache docs a unexpected version=$(printf '%q' "$version")" ;;
    esac
  fi
done < <(grep '^ok mounted-vm: user-cache ' "$out" 2>/dev/null || true)
check_num_eq "user-cache docs parsed line count" "$cache_docs_parsed" "$cache_docs_total"
check_exact_line_once "user-cache docs a v1" \
  "ok mounted-vm: user-cache user=a uid=1000 gid=100 path=docs/.metadata.json version=1 bytes=108 exact=1"
check_exact_line_at_least "user-cache docs b v1" \
  "ok mounted-vm: user-cache user=b uid=2000 gid=200 path=docs/.metadata.json version=1 bytes=108 exact=1" 1
check_exact_line_once "user-cache docs a v10" \
  "ok mounted-vm: user-cache user=a uid=1000 gid=100 path=docs/.metadata.json version=10 bytes=110 exact=1"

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
echo "p7s3b metadata: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
