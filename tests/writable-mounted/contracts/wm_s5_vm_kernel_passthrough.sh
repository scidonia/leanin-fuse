#!/usr/bin/env bash
# WM16 contract: privileged kernel read passthrough and kernel write passthrough with exact
# backing bytes.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/writable-mounted/contracts/wm_s5_vm_kernel_passthrough.sh
#
# The script invokes `timeout 1200 bash tests/writable-mounted/run.sh` from the worktree root,
# captures stdout and stderr, and asserts the privileged backing read-open and passthrough
# backing-write-open evidence lines, the kernel passthrough summary lines, gate completion,
# guest markers, and cleanup. Any mismatch exits nonzero; nothing is skipped.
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
  echo "ok wm16: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL wm16: $*"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/wm16-vm-kernel-passthrough-contract.XXXXXX")" || {
  echo "FAIL wm16: cannot create temporary directory"
  echo "wm16 vm kernel passthrough: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/run.out"
err="$tmp/run.err"
preexist="$tmp/wmvm.preexist"
: > "$out"
: > "$err"
: > "$preexist"
for d in /tmp/wmvm.*; do
  [ -e "$d" ] && printf '%s\n' "$d" >> "$preexist"
done

gate_exists=0
if [ -f "$root/tests/writable-mounted/run.sh" ]; then
  ok "tests/writable-mounted/run.sh present at $root/tests/writable-mounted/run.sh"
  gate_exists=1
else
  failed "tests/writable-mounted/run.sh is absent at $root/tests/writable-mounted/run.sh"
fi

gate_dispatched=0
gate_rc=1
if [ "$gate_exists" -eq 1 ]; then
  if ! command -v timeout >/dev/null 2>&1; then
    failed "watchdog timeout command is required to dispatch tests/writable-mounted/run.sh"
  elif ! cd "$root"; then
    failed "cannot enter worktree root $root"
  else
    timeout 1200 bash tests/writable-mounted/run.sh > "$out" 2> "$err"
    gate_rc=$?
    gate_dispatched=1
  fi
else
  failed "gate dispatch skipped because tests/writable-mounted/run.sh is absent"
fi

if [ "$gate_dispatched" -eq 1 ]; then
  if [ "$gate_rc" -eq 0 ]; then
    ok "gate exit status=0"
  else
    failed "gate exit status: expected 0, observed $gate_rc"
    echo "--- tests/writable-mounted/run.sh stdout (tail) ---" >&2
    tail -n 120 "$out" >&2 || true
    echo "--- tests/writable-mounted/run.sh stderr (tail) ---" >&2
    tail -n 160 "$err" >&2 || true
  fi
else
  failed "gate invocation was not dispatched"
fi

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

# --- 1. privileged projection read passthrough -------------------------------------------
check_regex_count "privileged backing read-open" \
  '^vm-session writable-vm-backing backing-read-open path=data/blob mode=privileged bytes=64 exact=1 opensBacking-delta=2 kernelOpens-delta=2 kernelCloses-delta=2 registerFailures-delta=0 readsBacking-delta=0 cache=exact remote=exact$' 1
check_regex_count "no blocked backing read-open" \
  '^vm-session writable-vm-backing backing-read-open .*mode=blocked' 0
check_regex_count "no raw BLOCKED in stdout" '^BLOCKED ' 0
check_exact_line "vm projection read-passthrough summary" \
  "ok vm: privileged projection kernel read passthrough opensBacking/kernelOpens asserted"

# --- 2. privileged passthrough kernel write bytes ----------------------------------------
check_regex_count "privileged backing write-open" \
  '^vm-session writable-vm-passthrough backing-write-open path=backing\.txt mode=privileged patch=12 host-exact=1 mounted-exact=1$' 1
check_regex_count "no blocked passthrough backing write-open" \
  '^vm-session writable-vm-passthrough backing-write-open .*mode=blocked' 0
check_exact_line "vm passthrough write summary" \
  "ok vm: privileged passthrough kernel write bytes exact and STATS asserted"

# --- 3. continued virtual service in VM and gate completion ------------------------------
check_regex_count "vm guest status summary" '^ok vm: guest status=0 elapsed=[0-9]+s$' 1
if [ -s "$out" ]; then
  last_line="$(tail -n 1 "$out")"
else
  last_line=""
fi
check_eq "stdout final line" "ok tests/writable-mounted/run.sh" "$last_line"
for step in "ok build writable-projection example" "ok build leanin-fuse-device package" \
            "ok build writable-mounted package" "ok host projection evidence" \
            "ok host passthrough evidence" "ok privileged VM passthrough"; do
  check_exact_line "gate step $step" "$step"
done
fail_out_count="$(grep -c '^FAIL ' "$out" 2>/dev/null || true)"
fail_err_count="$(grep -c '^FAIL ' "$err" 2>/dev/null || true)"
check_eq "stdout FAIL line count" "0" "$fail_out_count"
check_eq "stderr FAIL line count" "0" "$fail_err_count"
if grep -Eq '^ERROR ' "$out" "$err" 2>/dev/null; then
  failed "ERROR line present in captured gate output"
else
  ok "no ERROR line in captured gate output"
fi
if grep -Eiq '(^|[[:space:]])skip([[:space:]]|$)' "$out" "$err" 2>/dev/null; then
  failed "skip marker present in captured gate output"
else
  ok "no skip marker in captured gate output"
fi

# --- 4. cleanup and markers --------------------------------------------------------------
check_regex_count "guest marker FUSE_FS" '^GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)$' 1
check_regex_count "guest marker FUSE_PASSTHROUGH" '^GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y$' 1
check_regex_count "guest marker /dev/fuse" '^GUEST-DEVICE /dev/fuse char=1$' 1
check_regex_count "guest marker fuse module" '^GUEST-MODULE fuse loaded=1$' 1
check_regex_count "guest marker preflight" '^GUEST-PREFLIGHT server-usage-rc=2$' 1
check_regex_count "guest marker libs" '^GUEST-LIBS staged=[0-9]+ loader=/tmp/.*/ld-linux-x86-64\.so\.2$' 1
check_regex_count "guest marker pass" '^GUEST-PASS writable-vm$' 1

if grep -Eq '(/tmp/wmvm\.|leanin-fuse-writable-mounted-host\.)' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references a /tmp/wmvm. or leanin-fuse-writable-mounted-host. tree"
else
  ok "no /tmp/wmvm. or leanin-fuse-writable-mounted-host. entry in mountinfo"
fi

leftover=""
for proc in /proc/[0-9]*; do
  pid="${proc##*/}"
  [ "$pid" = "$$" ] && continue
  [ "$pid" = "$PPID" ] && continue
  [ -r "$proc/cmdline" ] || continue
  cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
  [ -n "$cmd" ] || continue
  if [[ "$cmd" == *"/tmp/wmvm."* ]] || \
     [[ "$cmd" == *"leanin-fuse-writable-mounted projection"* ]] || \
     [[ "$cmd" == *"leanin-fuse-writable-mounted passthrough"* ]]; then
    leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
  fi
done
if [ -z "$leftover" ]; then
  ok "no leftover qemu/VM/server process naming staging or server invocation"
else
  failed "leftover qemu/VM/server process: $leftover"
fi

new_vm_trees=""
for d in /tmp/wmvm.*; do
  [ -e "$d" ] || continue
  if ! grep -Fxq -- "$d" "$preexist"; then
    new_vm_trees="${new_vm_trees}${new_vm_trees:+ }$d"
  fi
done
if [ -z "$new_vm_trees" ]; then
  ok "no new /tmp/wmvm.* temporary staging tree remains"
else
  failed "temporary staging tree remains: $new_vm_trees"
fi

total=$((pass + fail))
echo "wm16 vm kernel passthrough: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
