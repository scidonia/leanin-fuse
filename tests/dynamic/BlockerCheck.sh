#!/usr/bin/env bash
# Deterministic blocker-path probe for the mounted dynamic projection verification slice.
#
# From the worktree root inside the flake dev shell, after tests/dynamic/run.sh has built the
# server executable:
#   nix develop "path:$PWD" -c bash tests/dynamic/BlockerCheck.sh
#
# Exercises the DYNMNT2 blocker branches without masking any failure:
#   1. `unshare` present but failing: run.sh prints the exact BLOCKED phase=unshare line, exits
#      nonzero, and prints neither READY nor `ok tests/dynamic/run.sh`;
#   2. `unshare` unavailable on PATH: run.sh prints BLOCKED phase=unshare errno=127, exits nonzero,
#      and prints neither READY nor `ok tests/dynamic/run.sh`;
#   3. `fusermount3` refusing the mount (the `Device.runMountedAsync` mount helper refused): the
#      server prints BLOCKED phase=mount with the exact helper detail, DONE status=error
#      cleanUnmount=ok, exits nonzero;
#   4. `fusermount3` unavailable on PATH: the server prints BLOCKED phase=mount errno=2, DONE
#      status=error cleanUnmount=ok, exits nonzero;
#   5. `/dev/fuse` unavailable in an isolated user/mount namespace: the server prints
#      BLOCKED phase=open-fuse errno=2 detail=/dev/fuse is unavailable, DONE status=error
#      cleanUnmount=ok, exits nonzero.
# Temporary directories live under ${TMPDIR:-/tmp} and are removed on every exit path.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../.." && pwd)}"
server="$root/tests/dynamic/.lake/build/bin/leanin-fuse-dynamic-mount"
libs="$root/tests/dynamic/.lake/packages/leanin/.lake/build/lib:$root/tests/dynamic/.lake/packages/leanin/leanin-core/.lake/build/lib"

fail() {
  echo "FAIL tests/dynamic/BlockerCheck.sh: $*" >&2
  exit 1
}

if [ ! -x "$server" ]; then
  fail "server executable is not built at $server; run tests/dynamic/run.sh first"
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-dynamic-blocker.XXXXXX")" || fail "mktemp failed"
cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  local mnt
  for mnt in "$tmp"/mnt*; do
    [ -d "$mnt" ] || continue
    if awk -v p="$mnt" '{ if ($5 == p) found=1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null; then
      fusermount3 -u -z -- "$mnt" >/dev/null 2>&1 || true
    fi
  done
  rm -rf "$tmp"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

assert_line() {
  local file="$1" pattern="$2" label="$3"
  if ! grep -qE -- "$pattern" "$file"; then
    echo "--- observed $label ---" >&2
    cat "$file" >&2 || true
    fail "$label line not found: $pattern"
  fi
}

assert_absent() {
  local file="$1" pattern="$2" label="$3"
  if grep -qE -- "$pattern" "$file"; then
    echo "--- observed $label ---" >&2
    cat "$file" >&2 || true
    fail "$label unexpectedly present: $pattern"
  fi
}

# --- 1. failing unshare ---------------------------------------------------------------------
mkdir -p "$tmp/failbin"
cat > "$tmp/failbin/unshare" <<'EOF'
#!/usr/bin/env bash
echo "stub unshare refuses user namespace" >&2
exit 125
EOF
chmod +x "$tmp/failbin/unshare"
unset LEANIN_FUSE_DYNAMIC_IN_USERNS
PATH="$tmp/failbin:$PATH" TMPDIR="$tmp" bash "$script_dir/run.sh" > "$tmp/unshare-fail.log" 2>&1
rc=$?
[ "$rc" -ne 0 ] || fail "run.sh exited 0 with failing unshare"
assert_line "$tmp/unshare-fail.log" \
  '^BLOCKED phase=unshare errno=125 detail=stub unshare refuses user namespace mountTool=fusermount3 protocol=unknown mountpoint=none$' \
  "failing unshare BLOCKED"
assert_absent "$tmp/unshare-fail.log" '^READY ' "failing unshare READY"
assert_absent "$tmp/unshare-fail.log" '^ok tests/dynamic/run\.sh$' "failing unshare ok"
[ -z "$(find "$tmp" -maxdepth 1 -name 'leanin-fuse-dynamic-run.*' -print -quit)" ] ||
  fail "failing unshare runner left its temporary tree behind"
echo "ok blocker unshare-fail errno=125"

# --- 2. unavailable unshare -----------------------------------------------------------------
mkdir -p "$tmp/no-unshare"
for tool in bash lake id sed head mktemp rm dirname tr cat env nix python3 mkdir cp mv chmod; do
  p="$(command -v "$tool" 2>/dev/null || true)"
  [ -n "$p" ] || continue
  target="$(realpath "$p" 2>/dev/null || printf '%s' "$p")"
  [ -x "$target" ] && ln -s "$target" "$tmp/no-unshare/$tool"
done
[ ! -e "$tmp/no-unshare/unshare" ] || fail "no-unshare PATH unexpectedly contains unshare"
env PATH="$tmp/no-unshare" TMPDIR="$tmp" "$root/tests/dynamic/run.sh" > "$tmp/unshare-unavail.log" 2>&1
rc=$?
[ "$rc" -ne 0 ] || fail "run.sh exited 0 with unavailable unshare"
assert_line "$tmp/unshare-unavail.log" \
  '^BLOCKED phase=unshare errno=127 detail=unshare is unavailable mountTool=fusermount3 protocol=unknown mountpoint=none$' \
  "unavailable unshare BLOCKED"
assert_absent "$tmp/unshare-unavail.log" '^READY ' "unavailable unshare READY"
assert_absent "$tmp/unshare-unavail.log" '^ok tests/dynamic/run\.sh$' "unavailable unshare ok"
echo "ok blocker unshare-unavailable errno=127"

# --- 3. fusermount3 refusing the mount (Device.runMountedAsync mount helper refused) --------
cat > "$tmp/failbin/fusermount3" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  echo "fusermount3 version: 3.18.2"
  exit 0
fi
echo "stub fusermount3 refuses mount" >&2
exit 1
EOF
chmod +x "$tmp/failbin/fusermount3"
mkdir -p "$tmp/mnt-refused"
: > "$tmp/control-refused"
: > "$tmp/report-refused"
unshare -Urm -- env PATH="$tmp/failbin:$PATH" LD_LIBRARY_PATH="$libs" \
  "$server" "$tmp/mnt-refused" "$tmp/control-refused" "$tmp/report-refused" \
  > "$tmp/mount-refused.log" 2>&1
rc=$?
[ "$rc" -ne 0 ] || fail "server exited 0 when fusermount3 refused the mount"
assert_line "$tmp/mount-refused.log" \
  '^BLOCKED phase=mount errno=none detail=helper failed \(exit some 1, signal none\): stub fusermount3 refuses mount mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=unknown mountpoint=.*/mnt-refused$' \
  "mount refused BLOCKED"
assert_line "$tmp/mount-refused.log" \
  '^DONE pid=[0-9]+ status=error cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=unknown mountpoint=.*/mnt-refused$' \
  "mount refused DONE"
assert_absent "$tmp/mount-refused.log" '^READY ' "mount refused READY"
echo "ok blocker mount-refused errno=none"

# --- 4. fusermount3 unavailable on PATH -----------------------------------------------------
mkdir -p "$tmp/empty"
mkdir -p "$tmp/mnt-unavailable"
: > "$tmp/control-unavailable"
: > "$tmp/report-unavailable"
unshare -Urm -- env PATH="$tmp/empty" LD_LIBRARY_PATH="$libs" \
  "$server" "$tmp/mnt-unavailable" "$tmp/control-unavailable" "$tmp/report-unavailable" \
  > "$tmp/mount-unavailable.log" 2>&1
rc=$?
[ "$rc" -ne 0 ] || fail "server exited 0 when fusermount3 was unavailable"
assert_line "$tmp/mount-unavailable.log" \
  '^BLOCKED phase=mount errno=2 detail=helper unavailable \(errno 2\): spawning fusermount3: No such file or directory \(errno 2\) mountTool=fusermount3 mountToolVersion=unavailable\(fusermount3 was not found on PATH\) protocol=unknown mountpoint=.*/mnt-unavailable$' \
  "mount unavailable BLOCKED"
assert_line "$tmp/mount-unavailable.log" \
  '^DONE pid=[0-9]+ status=error cleanUnmount=ok mountTool=fusermount3 mountToolVersion=unavailable\(fusermount3 was not found on PATH\) protocol=unknown mountpoint=.*/mnt-unavailable$' \
  "mount unavailable DONE"
assert_absent "$tmp/mount-unavailable.log" '^READY ' "mount unavailable READY"
echo "ok blocker mount-helper-unavailable errno=2"

# --- 5. /dev/fuse unavailable ---------------------------------------------------------------
mkdir -p "$tmp/mnt-nodevfuse"
: > "$tmp/control-nodevfuse"
: > "$tmp/report-nodevfuse"
unshare -Urm -- bash -c '
  exec 3</dev/urandom
  exec 4</dev/null
  mount -t tmpfs tmpfs /dev || exit 91
  ln -s /proc/self/fd/3 /dev/urandom || exit 92
  ln -s /proc/self/fd/4 /dev/null || exit 93
  exec env PATH=/nonexistent LD_LIBRARY_PATH="$1" "$2" "$3" "$4" "$5"
' _ "$libs" "$server" "$tmp/mnt-nodevfuse" "$tmp/control-nodevfuse" "$tmp/report-nodevfuse" \
  > "$tmp/open-fuse.log" 2>&1
rc=$?
[ "$rc" -ne 0 ] || fail "server exited 0 when /dev/fuse was unavailable"
assert_line "$tmp/open-fuse.log" \
  '^BLOCKED phase=open-fuse errno=2 detail=/dev/fuse is unavailable mountTool=fusermount3 mountToolVersion=unavailable\(fusermount3 was not found on PATH\) protocol=unknown mountpoint=.*/mnt-nodevfuse$' \
  "open-fuse BLOCKED"
assert_line "$tmp/open-fuse.log" \
  '^DONE pid=[0-9]+ status=error cleanUnmount=ok mountTool=fusermount3 mountToolVersion=unavailable\(fusermount3 was not found on PATH\) protocol=unknown mountpoint=.*/mnt-nodevfuse$' \
  "open-fuse DONE"
assert_absent "$tmp/open-fuse.log" '^READY ' "open-fuse READY"
echo "ok blocker open-fuse errno=2"

echo "ok tests/dynamic/BlockerCheck.sh"
exit 0
