#!/usr/bin/env bash
# Host projection suite wrapper for the extended-mounted server.
#
# When the caller is not root or lacks CAP_SYS_ADMIN in the initial namespace, the script
# re-executes itself inside `unshare -Urm` so the mount runs in a user namespace with a private
# mount namespace. Temporary mountpoints, state roots, and logs live outside the repository and
# are removed by the cleanup trap on every exit path. Any missing tool or prerequisite is an
# explicit FAIL, never a skip.
set -u
export PYTHONDONTWRITEBYTECODE=1

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../.." && pwd)}"

if [ "${LEANIN_FUSE_EXTENDED_MOUNTED_IN_USERNS:-0}" != "1" ]; then
  capeff=""
  if [ -r /proc/self/status ]; then
    capeff="$(sed -n 's/^CapEff:[[:space:]]*//p' /proc/self/status | head -n1)"
  fi
  has_cap_admin=0
  if [ -n "$capeff" ]; then
    if (( (16#$capeff & 0x200000) != 0 )); then
      has_cap_admin=1
    fi
  fi
  if [ "$(id -u)" -ne 0 ] || [ "$has_cap_admin" -eq 0 ]; then
    if ! command -v unshare >/dev/null 2>&1; then
      echo "FAIL extended-mounted-host: caller lacks root/CAP_SYS_ADMIN and unshare is unavailable" >&2
      exit 1
    fi
    exec unshare -Urm -- env PYTHONDONTWRITEBYTECODE=1 \
      LEANIN_FUSE_EXTENDED_MOUNTED_IN_USERNS=1 \
      LEANIN_FUSE_WORKTREE="$root" \
      LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR="${LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR:-}" \
      bash "$script_dir/host_suite.sh" "$@"
  fi
fi

if [ "$#" -ne 0 ]; then
  echo "usage: tests/extended-mounted/host_suite.sh" >&2
  exit 2
fi

fail() {
  echo "FAIL extended-mounted-host: $*" >&2
  exit 1
}

is_mounted() {
  local path="$1"
  local line fields
  while IFS= read -r line; do
    read -r -a fields <<< "$line"
    if [ "${fields[4]:-}" = "$path" ]; then
      return 0
    fi
  done < /proc/self/mountinfo
  return 1
}

field_value() {
  local key="$1" line="$2"
  printf '%s\n' "$line" | tr ' ' '\n' | sed -n "s/^${key}=//p" | head -n1
}

num_ge() {
  local name="$1" value="$2" min="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value >= min )); then
    return 0
  fi
  fail "STATS ${name}='${value}' (expected numeric >= ${min})"
}

num_eq() {
  local name="$1" value="$2" expected="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value == expected )); then
    return 0
  fi
  fail "STATS ${name}='${value}' (expected ${expected})"
}

tmp=""
driver_pid=""

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ -n "$driver_pid" ] && kill -0 "$driver_pid" 2>/dev/null; then
    kill -TERM "$driver_pid" 2>/dev/null || true
    wait "$driver_pid" 2>/dev/null || true
  fi
  if [ -n "$tmp" ]; then
    local line fields mp
    while IFS= read -r line; do
      read -r -a fields <<< "$line"
      mp="${fields[4]:-}"
      case "$mp" in
        "$tmp"/*)
          if [ -d "$mp" ]; then
            fusermount3 -u -z -- "$mp" >/dev/null 2>&1 || true
          fi
          ;;
      esac
    done < /proc/self/mountinfo
  fi
  if [ -n "$tmp" ] && [ -d "$tmp" ]; then
    rm -rf "$tmp"
  fi
  rm -rf "$script_dir/__pycache__"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

command -v python3 >/dev/null 2>&1 || fail "python3 is required for the host projection suite"
command -v fusermount3 >/dev/null 2>&1 || fail "fusermount3 is required for the host projection suite"
[ -e /dev/fuse ] || fail "/dev/fuse is missing; a FUSE device is required"

server="$root/tests/extended-mounted/.lake/build/bin/leanin-fuse-extended-mounted"
[ -x "$server" ] || fail "server executable is not built at $server; run (cd tests/extended-mounted && lake build) first"
leanin_libs="$root/tests/extended-mounted/.lake/packages/leanin/.lake/build/lib"
core_libs="$root/tests/extended-mounted/.lake/packages/leanin/leanin-core/.lake/build/lib"
[ -d "$leanin_libs" ] || fail "LeanIn shared library directory is missing at $leanin_libs"
lib_dir="$leanin_libs"
if [ -d "$core_libs" ]; then
  lib_dir="$lib_dir:$core_libs"
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-extended-mounted-host.XXXXXX")" || fail "mktemp failed"
mkdir -p "$tmp/run" || fail "cannot create work directory $tmp/run"
log="$tmp/client.log"
report="$tmp/report.projection"
label="extended-mounted-host-projection"

python3 "$script_dir/client_driver.py" \
  --mode projection \
  --server "$server" \
  --lib-dir "$lib_dir" \
  --workdir "$tmp/run" \
  --report-out "$report" \
  --label "$label" > "$log" 2>&1 &
driver_pid=$!
driver_rc=0
wait "$driver_pid" || driver_rc=$?
driver_pid=""
cat "$log"
if [ "$driver_rc" -ne 0 ]; then
  fail "projection suite exited $driver_rc"
fi

ready_count="$(grep -c "^ok ${label}: READY " "$log" 2>/dev/null || true)"
[ "$ready_count" = "1" ] || fail "projection READY evidence line count is $ready_count (expected 1)"
ready_line="$(grep -m1 "^ok ${label}: READY " "$log" || true)"
grep -Eq "^ok ${label}: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=.+$" "$log" ||
  fail "projection READY evidence line is malformed"
mnt="$(field_value mountpoint "$ready_line")"
protocol="$(field_value protocol "$ready_line")"
ready_version="$(field_value mountToolVersion "$ready_line")"
ready_flags="$(field_value flags "$ready_line")"
[[ "$mnt" =~ ^"$tmp"/run/mnt$ ]] ||
  fail "projection mountpoint '$mnt' is not under the temporary workdir $tmp/run/mnt"
[[ "$ready_flags" =~ ^[0-9]+$ ]] && (( (10#$ready_flags & 8192) != 0 )) ||
  fail "projection READY flags '$ready_flags' does not carry FUSE_DO_READDIRPLUS bit 8192"

for path in / /ext /data /cred; do
  grep -Fqx "ok ${label}: readdirplus path=${path} exact=1 attrs=exact" "$log" ||
    fail "readdirplus evidence line for ${path} is missing"
done
grep -Fqx "ok ${label}: fixture path=ext/mutable.txt bytes=25 exact=1" "$log" ||
  fail "fixture mutable evidence line is missing"
grep -Fqx "ok ${label}: fixture path=ext/readonly.txt bytes=26 exact=1" "$log" ||
  fail "fixture readonly evidence line is missing"
grep -Fqx "ok ${label}: fixture path=ext/perm-0444.txt bytes=25 exact=1" "$log" ||
  fail "fixture perm-0444 evidence line is missing"
grep -Fqx "ok ${label}: fixture path=ext/deny.txt size=27 mode=438 policy=deny-perm" "$log" ||
  fail "fixture deny evidence line is missing"
grep -Fqx "ok ${label}: fixture path=data/backing.bin size=262144 mode=438" "$log" ||
  fail "fixture backing evidence line is missing"
grep -Fqx "ok ${label}: fixture path=cred/owned.txt bytes=26 mode=420" "$log" ||
  fail "fixture cred/owned.txt evidence line is missing"
grep -Fqx "ok ${label}: fixture path=cred/policy.txt size=27 mode=438 policy=deny-perm" "$log" ||
  fail "fixture cred/policy.txt evidence line is missing"

grep -Fqx "ok ${label}: statx path=ext/mutable.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact" "$log" ||
  fail "statx normal evidence line is missing"
grep -Fqx "ok ${label}: statx path=cred/owned.txt attrs=exact" "$log" ||
  fail "statx credential entry evidence line is missing"
grep -Fqx "ok ${label}: statx path=ext/xe-missing errno=2" "$log" ||
  fail "statx missing-path evidence line is missing"

backing_open_count="$(grep -Ec "^ok ${label}: backing-read-open path=data/backing\\.bin mode=(blocked|privileged) " "$log" 2>/dev/null || true)"
[ "$backing_open_count" = "1" ] ||
  fail "backing-read-open evidence line count is $backing_open_count (expected 1)"
backing_open_line="$(grep -m1 "^ok ${label}: backing-read-open path=data/backing\\.bin mode=" "$log" || true)"
backing_mode="$(field_value mode "$backing_open_line")"

grep -Eq "^ok ${label}: perm-readonly path=ext/readonly\\.txt open-write=30 setxattr=30 removexattr=30 bytes=unchanged xattrs=unchanged$" "$log" ||
  fail "permission readonly evidence line is missing"
grep -Eq "^ok ${label}: perm-mode path=ext/perm-0444\\.txt open-write=13 setxattr=13 removexattr=13 bytes=unchanged xattrs=unchanged$" "$log" ||
  fail "permission mode evidence line is missing"
grep -Eq "^ok ${label}: perm-policy path=ext/deny\\.txt open=1 getxattr=1 listxattr=1 setxattr=1 removexattr=1 size=unchanged listing=unchanged$" "$log" ||
  fail "permission policy evidence line is missing"
grep -Eq "^ok ${label}: perm-dir path=ext/dir-0555 symlink=13 mknod=13 link=13 listing=unchanged$" "$log" ||
  fail "permission directory evidence line is missing"
grep -Eq "^ok ${label}: refusal-state ext-listing=unchanged dir0555-listing=unchanged bytes=unchanged xattrs=unchanged$" "$log" ||
  fail "refusal-state evidence line is missing"

grep -Eq "^ok ${label}: symlink path=ext/xe-link target=mutable\\.txt readlink=exact lstat=lnk read=exact einval=1 eloop=1 empty-target-errno=2 kernel-filtered=1 nofollow-statx=lnk$" "$log" ||
  fail "symlink evidence line is missing"
grep -Eq "^ok ${label}: hardlink path=ext/xe-hard source=ext/mutable\\.txt ino=shared nlink=2 bytes=exact write-shared=1 unlink-nlink=1 missing-enoent=1 dir-eperm=1 dir0555-eacces=1$" "$log" ||
  fail "hardlink evidence line is missing"
grep -Eq "^ok ${label}: mknod path=ext/xe-mknod kind=reg size=0 mode=384 readwrite=1 fifo-eopnotsupp=1 dir0555-eacces=1$" "$log" ||
  fail "mknod evidence line is missing"
grep -Eq "^ok ${label}: fsyncdir paths=root,ext ok=1$" "$log" ||
  fail "fsyncdir evidence line is missing"
grep -Eq "^ok ${label}: xattr path=ext/xt-xattr set=1 get=1 replace=1 list=1 create-eexist=1 replace-enodata=1 get-missing-enodata=1 size0=1 erange-get=1 erange-list=1 empty-name-errno=34 long-name-errno=34 long255=ok remove=1 remove-missing-enodata=1$" "$log" ||
  fail "xattr evidence line is missing"
grep -Eq "^ok ${label}: xattr-link path=ext/xt-xshare shared=1 replace=1 remove=1$" "$log" ||
  fail "xattr-link evidence line is missing"
grep -Eq "^ok ${label}: fallocate path=ext/xt-falloc\\.bin allocate=1 keep-size=1 punch-hole=1 zero-length-errno=22 kernel-filtered=1 unsupported-errno=95 size=4096 exact=1$" "$log" ||
  fail "fallocate evidence line is missing"
grep -Eq "^ok ${label}: copy-file-range exact=8 offset=6 zero=0 flags-errno=22 dest-readonly=30 dest-mode=13 src-unchanged=1 dest-bytes=exact$" "$log" ||
  fail "copy-file-range evidence line is missing"
grep -Eq "^ok ${label}: lseek path=ext/xt-lseek\\.bin data=0 hole=10 set=3 cur=5 end=6 end-neg=6 data-at-end=61 exact=1$" "$log" ||
  fail "lseek evidence line is missing"

[ -f "$report" ] || fail "projection server report copy is missing at $report"
stats_line="$(grep -m1 "^ok ${label}: STATS " "$log" || true)"
[ -n "$stats_line" ] || fail "projection STATS evidence line is missing"
for key in readdirplus readlink getxattr listxattr statx lseek fsyncdir symlink link mknod \
           setxattr removexattr fallocate copy_file_range; do
  num_ge "$key" "$(field_value "$key" "$stats_line")" 1
done
for key in openHandles activeEntries activeHandles releaseFailures closeFailures \
           writeThroughFailures fetchFailures readsBacking opensBackingWritable; do
  num_eq "$key" "$(field_value "$key" "$stats_line")" 0
done
for key in opensVirtual readsVirtual releases metadataRequests deniedOpens writeThroughs \
           permissionRefusals fetches; do
  num_ge "$key" "$(field_value "$key" "$stats_line")" 1
done

done_line="$(grep -m1 "^ok ${label}: DONE " "$log" || true)"
[ -n "$done_line" ] || fail "projection DONE evidence line is missing"
grep -Eq "^ok ${label}: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=.+$" "$log" ||
  fail "projection DONE evidence line is malformed"
[ "$(field_value mountpoint "$done_line")" = "$mnt" ] ||
  fail "DONE mountpoint differs from READY mountpoint"
[ "$(field_value protocol "$done_line")" = "$protocol" ] ||
  fail "DONE protocol differs from READY protocol"
[ "$(field_value mountToolVersion "$done_line")" = "$ready_version" ] ||
  fail "DONE mountToolVersion differs from READY mountToolVersion"
grep -Fqx "ok ${label}: clean-unmount mountpoint=${mnt} gone=1" "$log" ||
  fail "clean-unmount evidence line is missing"
grep -Fqx "ok ${label}: suite complete" "$log" ||
  fail "suite completion evidence line is missing"

case "$backing_mode" in
  blocked)
    grep -Fqx "ok ${label}: backing-read-open path=data/backing.bin mode=blocked errno=1 blocked-lines=1 cache=exact remote=exact" "$log" ||
      fail "blocked backing-read-open evidence line is missing"
    grep -Fqx "ok ${label}: blocker phase=backing-open errno=1 detail=registering backing file for logical id 1 failed: errno 1 mountTool=fusermount3 protocol=${protocol} mountpoint=${mnt} blocked-lines=1" "$log" ||
      fail "blocker evidence line is missing or not bound to READY protocol/mountpoint"
    blocked_count="$(grep -c '^BLOCKED ' "$report" 2>/dev/null || true)"
    [ "$blocked_count" = "1" ] ||
      fail "projection report has $blocked_count BLOCKED lines (expected 1)"
    blocked_line="$(grep -m1 '^BLOCKED ' "$report" || true)"
    [[ "$blocked_line" =~ ^BLOCKED\ phase=backing-open\ errno=1\ detail=registering\ backing\ file\ for\ logical\ id\ 1\ failed:\ errno\ 1\ mountTool=fusermount3\ protocol=([0-9]+\.[0-9]+)\ mountpoint=(.+)$ ]] ||
      fail "projection BLOCKED line does not match the exact expected shape: $blocked_line"
    [ "${BASH_REMATCH[1]}" = "$protocol" ] ||
      fail "BLOCKED protocol '${BASH_REMATCH[1]}' != READY protocol '$protocol'"
    [ "${BASH_REMATCH[2]}" = "$mnt" ] ||
      fail "BLOCKED mountpoint '${BASH_REMATCH[2]}' != READY mountpoint '$mnt'"
    if grep -Eq '^(ERROR|ERROR-DETAIL) ' "$report" 2>/dev/null; then
      fail "projection report contains an ERROR or ERROR-DETAIL line on the blocked host branch"
    fi
    num_eq registerFailures "$(field_value registerFailures "$stats_line")" 1
    num_eq opensBacking "$(field_value opensBacking "$stats_line")" 0
    num_eq kernelOpens "$(field_value kernelOpens "$stats_line")" 0
    num_eq kernelCloses "$(field_value kernelCloses "$stats_line")" 0
    num_eq adapterRegisterFailures "$(field_value adapterRegisterFailures "$stats_line")" 1
    ;;
  privileged)
    grep -Fqx "ok ${label}: backing-read-open path=data/backing.bin mode=privileged bytes=262144 exact=1 blocked-lines=0 cache=exact remote=exact" "$log" ||
      fail "privileged backing-read-open evidence line is missing"
    if grep -Eq '^ok .*: blocker ' "$log" 2>/dev/null; then
      fail "privileged projection session emitted a blocker evidence line"
    fi
    if grep -Eq '^BLOCKED ' "$report" 2>/dev/null; then
      fail "privileged projection report emitted a BLOCKED line"
    fi
    if grep -Eq '^(ERROR|ERROR-DETAIL) ' "$report" 2>/dev/null; then
      fail "privileged projection report emitted an ERROR or ERROR-DETAIL line"
    fi
    num_eq registerFailures "$(field_value registerFailures "$stats_line")" 0
    num_ge opensBacking "$(field_value opensBacking "$stats_line")" 1
    num_ge kernelOpens "$(field_value kernelOpens "$stats_line")" 1
    num_eq kernelCloses "$(field_value kernelCloses "$stats_line")" \
      "$(field_value kernelOpens "$stats_line")"
    num_eq adapterRegisterFailures "$(field_value adapterRegisterFailures "$stats_line")" 0
    ;;
  *)
    fail "backing-read-open mode '$backing_mode' is neither blocked nor privileged"
    ;;
esac

if grep -Eq '^FAIL ' "$log" 2>/dev/null; then
  fail "client driver reported a FAIL line"
fi
if grep -Eq '^(BLOCKED|ERROR) ' "$log" 2>/dev/null; then
  fail "raw BLOCKED or ERROR line leaked into the client log"
fi
if is_mounted "$mnt"; then
  fail "mountpoint $mnt is still mounted after the suite"
fi
if grep -Fq 'leanin-fuse-extended-mounted-host.' /proc/self/mountinfo 2>/dev/null; then
  fail "an extended-mounted host mount is still listed in /proc/self/mountinfo"
fi
if [ -n "${LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR:-}" ]; then
  mkdir -p "$LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR" ||
    fail "cannot create evidence directory $LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR"
  cp -f "$report" "$LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR/report.projection" ||
    fail "cannot copy projection server report"
fi
if [ -n "$tmp" ]; then
  rm -rf "$tmp"
  if [ -e "$tmp" ]; then
    fail "temporary host tree $tmp still exists after cleanup"
  fi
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
    *"leanin-fuse-extended-mounted"*"$tmp"*)
      leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
      ;;
  esac
done
if [ -n "$leftover" ]; then
  fail "leftover server process: $leftover"
fi

echo "ok extended-mounted-host: projection evidence verified"
exit 0
