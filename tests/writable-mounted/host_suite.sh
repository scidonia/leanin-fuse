#!/usr/bin/env bash
# Host projection suite wrapper for the writable-mounted server.
#
# When the caller is not root or lacks CAP_SYS_ADMIN in the initial namespace, the script
# re-executes itself inside `unshare -Urm` so the mount runs in a user namespace with a private
# mount namespace. Temporary mountpoints, state roots, and logs live outside the repository and
# are removed by the cleanup trap on every exit path. Any missing tool or prerequisite is an
# explicit FAIL, never a skip.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../.." && pwd)}"

if [ "${LEANIN_FUSE_WRITABLE_MOUNTED_IN_USERNS:-0}" != "1" ]; then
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
      echo "FAIL writable-mounted-host: caller lacks root/CAP_SYS_ADMIN and unshare is unavailable" >&2
      exit 1
    fi
    exec unshare -Urm -- env LEANIN_FUSE_WRITABLE_MOUNTED_IN_USERNS=1 \
      LEANIN_FUSE_WORKTREE="$root" \
      LEANIN_FUSE_WRITABLE_MOUNTED_EVIDENCE_DIR="${LEANIN_FUSE_WRITABLE_MOUNTED_EVIDENCE_DIR:-}" \
      bash "$script_dir/host_suite.sh" "$@"
  fi
fi

if [ "$#" -ne 0 ]; then
  echo "usage: tests/writable-mounted/host_suite.sh" >&2
  exit 2
fi

fail() {
  echo "FAIL writable-mounted-host: $*" >&2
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

tmp=""
driver_pid=""
mnt=""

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
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

command -v python3 >/dev/null 2>&1 || fail "python3 is required for the host projection suite"
command -v fusermount3 >/dev/null 2>&1 || fail "fusermount3 is required for the host projection suite"
[ -e /dev/fuse ] || fail "/dev/fuse is missing; a FUSE device is required"

server="$root/tests/writable-mounted/.lake/build/bin/leanin-fuse-writable-mounted"
[ -x "$server" ] || fail "server executable is not built at $server; run (cd tests/writable-mounted && lake build) first"
leanin_libs="$root/tests/writable-mounted/.lake/packages/leanin/.lake/build/lib"
core_libs="$root/tests/writable-mounted/.lake/packages/leanin/leanin-core/.lake/build/lib"
[ -d "$leanin_libs" ] || fail "LeanIn shared library directory is missing at $leanin_libs"
lib_dir="$leanin_libs"
if [ -d "$core_libs" ]; then
  lib_dir="$leanin_libs:$core_libs"
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-writable-mounted-host.XXXXXX")" || fail "mktemp failed"
mnt="$tmp/run/mnt"
log="$tmp/client.log"
mkdir -p "$tmp/run" || fail "cannot create work directory $tmp/run"

python3 "$script_dir/client_driver.py" \
  --mode projection \
  --server "$server" \
  --lib-dir "$lib_dir" \
  --workdir "$tmp/run" \
  --report-out "$tmp/report" \
  --label writable-mounted-host > "$log" 2>&1 &
driver_pid=$!
driver_rc=0
wait "$driver_pid" || driver_rc=$?
driver_pid=""
cat "$log"
if [ "$driver_rc" -ne 0 ]; then
  fail "projection suite exited $driver_rc"
fi

grep -Eq '^ok writable-mounted-host: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=.+$' "$log" ||
  fail "READY evidence line missing"
grep -Eq '^ok writable-mounted-host: virtual path=virtual\.txt bytes=[0-9]+ exact=1$' "$log" ||
  fail "virtual read evidence line missing"
grep -Eq '^ok writable-mounted-host: write-through op=(overwrite|append|fsync|truncate) path=notes\.txt bytes=[0-9]+ remote=exact cache=exact$' "$log" ||
  fail "write-through evidence line missing"
for op in overwrite append fsync truncate; do
  grep -Eq "^ok writable-mounted-host: write-through op=${op} path=notes\\.txt bytes=[0-9]+ remote=exact cache=exact$" "$log" ||
    fail "write-through op=${op} evidence line missing"
done
grep -Eq '^ok writable-mounted-host: STATS .*activeEntries=0 activeHandles=0 ' "$log" ||
  fail "STATS active entries/handles evidence line missing"
grep -Eq '^ok writable-mounted-host: STATS .*writeThroughs=[1-9][0-9]* ' "$log" ||
  fail "STATS write-through evidence line missing"
grep -Eq '^ok writable-mounted-host: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=.+$' "$log" ||
  fail "DONE evidence line missing"
grep -Eq '^ok writable-mounted-host: clean-unmount mountpoint=.+ gone=1$' "$log" ||
  fail "clean-unmount evidence line missing"

grep -Eq '^ok writable-mounted-host: fixture root=9 docs=2 data=2$' "$log" ||
  fail "fixture tree evidence line missing"
grep -Eq '^ok writable-mounted-host: fixture path=docs/readme\.txt bytes=40 exact=1$' "$log" ||
  fail "docs/readme.txt evidence line missing"
grep -Eq '^ok writable-mounted-host: fixture path=data/blob size=64 kind=file$' "$log" ||
  fail "data/blob evidence line missing"

grep -Eq '^ok writable-mounted-host: namespace op=create path=ns-create\.txt bytes=16 remote=exact cache=exact$' "$log" ||
  fail "namespace create evidence line missing"
grep -Eq '^ok writable-mounted-host: namespace op=mkdir path=ns-dir dir=1$' "$log" ||
  fail "namespace mkdir evidence line missing"
grep -Eq '^ok writable-mounted-host: namespace op=create path=ns-dir/inside\.txt bytes=15 remote=exact cache=exact$' "$log" ||
  fail "namespace create inside directory evidence line missing"
grep -Eq '^ok writable-mounted-host: namespace op=unlink path=ns-dir/inside\.txt remote=absent cache=absent mount=absent$' "$log" ||
  fail "namespace unlink evidence line missing"
grep -Eq '^ok writable-mounted-host: namespace op=rmdir path=ns-dir mount=absent$' "$log" ||
  fail "namespace rmdir evidence line missing"
grep -Eq '^ok writable-mounted-host: namespace op=rename path=ns-rename-dst\.txt bytes=15 old-remote=absent new-remote=exact cache=exact$' "$log" ||
  fail "namespace rename evidence line missing"
grep -Eq '^ok writable-mounted-host: namespace op=rename2 path=ns-rename2-dst\.txt bytes=16 old-remote=absent new-remote=exact cache=exact$' "$log" ||
  fail "namespace rename2 evidence line missing"

grep -Eq '^ok writable-mounted-host: metadata-readdir path=docs entries=2 has-metadata=1$' "$log" ||
  fail "metadata readdir evidence line missing"
grep -Eq '^ok writable-mounted-host: metadata path=docs/\.metadata\.json version=1 bytes=103 cache=exact$' "$log" ||
  fail "metadata read evidence line missing"
grep -Eq '^ok writable-mounted-host: metadata-snapshot path=docs/\.metadata\.json old-version=1 old-bytes=103 pinned=1 new-version=2 new-bytes=103 cache=exact$' "$log" ||
  fail "metadata snapshot evidence line missing"
grep -Eq '^ok writable-mounted-host: metadata-refusal path=docs/\.metadata\.json write-errno=30 unlink-errno=30 metadataRefusals-delta=1 cache=unchanged$' "$log" ||
  fail "metadata refusal evidence line missing"
grep -Eq '^ok writable-mounted-host: metadata-fault path=docs/\.metadata\.json errno=5 loads-delta=[0-9]+ persists-delta=0 recovered=1$' "$log" ||
  fail "metadata fault evidence line missing"
grep -Eq '^ok writable-mounted-host: metadata-policy path=docs/\.metadata\.json deny-errno=1 loads-delta=0 recovered=1$' "$log" ||
  fail "metadata policy evidence line missing"

grep -Eq '^ok writable-mounted-host: perm path=perm\.txt base-bytes=36 exact=1$' "$log" ||
  fail "permission base evidence line missing"
grep -Eq '^ok writable-mounted-host: perm-mode path=perm\.txt mode=292 read=ok write-errno=13 deniedOpens-delta=[1-9][0-9]* permissionRefusals-delta=[1-9][0-9]* remote=unchanged cache=unchanged$' "$log" ||
  fail "permission mode evidence line missing"
grep -Eq '^ok writable-mounted-host: perm-policy path=perm\.txt deny-errno=1 pinned=1 remote=unchanged cache=unchanged$' "$log" ||
  fail "permission policy evidence line missing"
grep -Eq '^ok writable-mounted-host: perm-allow path=perm\.txt write=ok bytes=36 remote=exact cache=exact pinned=1$' "$log" ||
  fail "permission allow evidence line missing"
grep -Eq '^ok writable-mounted-host: perm-restore path=perm\.txt mode=420 read-exact=1$' "$log" ||
  fail "permission restore evidence line missing"

grep -Eq '^ok writable-mounted-host: error op=fetch-missing path=missing-fetch\.bin errno=2 fetches-delta=1 fetchFailures-delta=1 cache=absent$' "$log" ||
  fail "missing fetch error evidence line missing"
grep -Eq '^ok writable-mounted-host: concurrent writers=6 files=6 remote=exact cache=exact no-temp=1$' "$log" ||
  fail "concurrent writers evidence line missing"
grep -Eq '^ok writable-mounted-host: invalidate path=inval\.txt cache=removed remote=present model=exact$' "$log" ||
  fail "invalidate evidence line missing"
grep -Eq '^ok writable-mounted-host: invalidate-scope scope=[0-9]+/[0-9]+ cache-tree=removed remote=present model=exact$' "$log" ||
  fail "invalidate-scope evidence line missing"

grep -Eq '^ok writable-mounted-host: STATS .*controlApplied=[1-9][0-9]* activeEntries=0 activeHandles=0 .*fetches=[1-9][0-9]* .*fetchFailures=[1-9][0-9]* .*writeThroughs=[1-9][0-9]* writeThroughFailures=0 .*metadataLoads=[1-9][0-9]* metadataPersists=[1-9][0-9]* invalidations=[1-9][0-9]* permissionRefusals=[1-9][0-9]* metadataRefusals=1$' "$log" ||
  fail "STATS service counter evidence line missing"

grep -Eq '^ok writable-mounted-host-faults: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=.+$' "$log" ||
  fail "fault session READY evidence line missing"
grep -Eq '^ok writable-mounted-host-faults: fault op=put path=faultable\.txt errno=28 writeThroughFailures-delta=1 writeThroughs-delta=0 remote=absent cache=absent recovered=1 remote=exact cache=exact$' "$log" ||
  fail "put fault evidence line missing"
grep -Eq '^ok writable-mounted-host-faults: fault op=cache-dir path=cachefault\.txt errno=5 writeThroughFailures-delta=1 writeThroughs-delta=0 remote=written cache=dir temp=absent recovered=1 remote=exact cache=exact$' "$log" ||
  fail "cache directory fault evidence line missing"
grep -Eq '^ok writable-mounted-host-faults: fault op=delete path=fault-del\.txt errno=5 writeThroughFailures-delta=1 writeThroughs-delta=0 remote=present cache=present model=removed$' "$log" ||
  fail "delete fault evidence line missing"
grep -Eq '^ok writable-mounted-host-faults: fault op=move path=fault-mv-old\.txt errno=5 writeThroughFailures-delta=1 writeThroughs-delta=0 old-remote=present new-remote=absent old-cache=present new-cache=absent$' "$log" ||
  fail "move fault evidence line missing"
grep -Eq '^ok writable-mounted-host-faults: fault-recovery write path=health\.txt bytes=8 remote=exact cache=exact$' "$log" ||
  fail "fault recovery evidence line missing"
grep -Eq '^ok writable-mounted-host-faults: STATS .*activeEntries=0 activeHandles=0 .*writeThroughFailures=[4-9][0-9]* ' "$log" ||
  fail "fault session STATS evidence line missing"
grep -Eq '^ok writable-mounted-host-faults: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=.+$' "$log" ||
  fail "fault session DONE evidence line missing"
grep -Eq '^ok writable-mounted-host-faults: clean-unmount mountpoint=.+ gone=1$' "$log" ||
  fail "fault session clean-unmount evidence line missing"
grep -Eq '^ok writable-mounted-host-faults: suite complete$' "$log" ||
  fail "fault session completion evidence line missing"

field_value() {
  local key="$1" line="$2"
  printf '%s\n' "$line" | tr ' ' '\n' | sed -n "s/^${key}=//p" | head -n1
}
num_ge() {
  local name="$1" value="$2" min="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value >= min )); then
    return 0
  fi
  fail "backing STATS ${name}='${value}' (expected numeric >= ${min})"
}

backing_ready_line="$(grep -m1 '^ok writable-mounted-host-backing: READY ' "$log" || true)"
[ -n "$backing_ready_line" ] || fail "backing READY evidence line missing"
grep -Eq '^ok writable-mounted-host-backing: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=.+$' "$log" ||
  fail "backing READY evidence line malformed"
backing_mountpoint="$(field_value mountpoint "$backing_ready_line")"
backing_protocol="$(field_value protocol "$backing_ready_line")"
[[ "$backing_mountpoint" =~ ^.*/leanin-fuse-writable-mounted-host\.[^/]+/run/backing/mnt$ ]] ||
  fail "backing mountpoint '$backing_mountpoint' is not under the temporary backing workdir"

backing_open_line="$(grep -m1 '^ok writable-mounted-host-backing: backing-read-open path=data/blob mode=' "$log" || true)"
[ -n "$backing_open_line" ] || fail "backing read-open evidence line missing"
backing_mode="$(field_value mode "$backing_open_line")"
case "$backing_mode" in
  blocked)
    grep -Eq '^ok writable-mounted-host-backing: backing-read-open path=data/blob mode=blocked errno=1 blocked-lines=1 registerFailures-delta=2 opensBacking-delta=0 kernelOpens-delta=0 readsBacking-delta=0 cache=exact remote=exact$' "$log" ||
      fail "backing read-open blocked evidence line missing"
    report_backing="$tmp/report.backing"
    [ -f "$report_backing" ] || fail "backing server report copy is missing"
    blocked_count="$(grep -c '^BLOCKED ' "$report_backing" 2>/dev/null || true)"
    [ "$blocked_count" = "1" ] || fail "backing report has $blocked_count BLOCKED lines (expected 1)"
    blocked_line="$(grep -m1 '^BLOCKED ' "$report_backing" || true)"
    [[ "$blocked_line" =~ ^BLOCKED\ phase=backing-open\ errno=1\ detail=registering\ backing\ file\ for\ logical\ id\ 1\ failed:\ errno\ 1\ mountTool=fusermount3\ protocol=([0-9]+\.[0-9]+)\ mountpoint=(.+)$ ]] ||
      fail "backing BLOCKED line does not match the exact expected shape: $blocked_line"
    [ "${BASH_REMATCH[1]}" = "$backing_protocol" ] ||
      fail "backing BLOCKED protocol '${BASH_REMATCH[1]}' != READY protocol '$backing_protocol'"
    [ "${BASH_REMATCH[2]}" = "$backing_mountpoint" ] ||
      fail "backing BLOCKED mountpoint '${BASH_REMATCH[2]}' != READY mountpoint '$backing_mountpoint'"
    if grep -Eq '^ERROR ' "$report_backing" 2>/dev/null; then
      fail "backing server report contains an ERROR line on the blocked host branch"
    fi
    ;;
  privileged)
    grep -Eq '^ok writable-mounted-host-backing: backing-read-open path=data/blob mode=privileged bytes=64 exact=1 opensBacking-delta=2 kernelOpens-delta=2 kernelCloses-delta=2 registerFailures-delta=0 readsBacking-delta=0 cache=exact remote=exact$' "$log" ||
      fail "backing read-open privileged evidence line missing"
    if [ -f "$tmp/report.backing" ] && grep -Eq '^BLOCKED ' "$tmp/report.backing" 2>/dev/null; then
      fail "privileged backing session emitted a BLOCKED line"
    fi
    ;;
  *)
    fail "backing read-open mode '$backing_mode' is neither blocked nor privileged"
    ;;
esac

grep -Eq '^ok writable-mounted-host-backing: backing-invalidate path=data/blob cache=removed remote=present$' "$log" ||
  fail "backing invalidation evidence line missing"
grep -Eq '^ok writable-mounted-host-backing: backing-open path=data/blob mode=write-intent bytes=64 remote=exact cache=exact fetches-delta=1 cacheHits-delta=0$' "$log" ||
  fail "backing write-intent open evidence line missing"
check_backing_write() {
  local op="$1" bytes="$2"
  grep -Eq "^ok writable-mounted-host-backing: backing-write op=${op} path=data/blob bytes=${bytes} remote=exact cache=exact writeThroughs-delta=1$" "$log" ||
    fail "backing write-through op=${op} bytes=${bytes} evidence line missing"
}
check_backing_write overwrite 64
check_backing_write append 79
check_backing_write truncate 32
grep -Eq '^ok writable-mounted-host-backing: backing-continued op=userspace-write path=backing-after\.txt bytes=14 remote=exact cache=exact$' "$log" ||
  fail "backing continued userspace write evidence line missing"
grep -Eq '^ok writable-mounted-host-backing: backing-continued op=namespace path=backing-ns-dir item-bytes=8 mount=absent remote=absent cache=absent$' "$log" ||
  fail "backing continued namespace evidence line missing"

backing_stats_line="$(grep -m1 '^ok writable-mounted-host-backing: STATS ' "$log" || true)"
[ -n "$backing_stats_line" ] || fail "backing STATS evidence line missing"
for key in activeEntries activeHandles releaseFailures readsBacking writeThroughFailures fetchFailures; do
  value="$(field_value "$key" "$backing_stats_line")"
  [ "$value" = "0" ] || fail "backing STATS ${key}='${value}' (expected 0)"
done
num_ge writeThroughs "$(field_value writeThroughs "$backing_stats_line")" 5
num_ge fetches "$(field_value fetches "$backing_stats_line")" 2
num_ge cacheHits "$(field_value cacheHits "$backing_stats_line")" 1
num_ge invalidations "$(field_value invalidations "$backing_stats_line")" 1
num_ge opensVirtual "$(field_value opensVirtual "$backing_stats_line")" 1
num_ge readsVirtual "$(field_value readsVirtual "$backing_stats_line")" 1
num_ge releases "$(field_value releases "$backing_stats_line")" 1
if [ "$backing_mode" = "blocked" ]; then
  [ "$(field_value opensBacking "$backing_stats_line")" = "0" ] ||
    fail "backing STATS opensBacking is not 0 on the blocked host branch"
  num_ge registerFailures "$(field_value registerFailures "$backing_stats_line")" 1
  [ "$(field_value kernelOpens "$backing_stats_line")" = "0" ] ||
    fail "backing STATS kernelOpens is not 0 on the blocked host branch"
  [ "$(field_value kernelCloses "$backing_stats_line")" = "0" ] ||
    fail "backing STATS kernelCloses is not 0 on the blocked host branch"
else
  num_ge opensBacking "$(field_value opensBacking "$backing_stats_line")" 1
  num_ge kernelOpens "$(field_value kernelOpens "$backing_stats_line")" 1
  [ "$(field_value kernelCloses "$backing_stats_line")" = "$(field_value kernelOpens "$backing_stats_line")" ] ||
    fail "backing STATS kernelCloses != kernelOpens on the privileged branch"
  [ "$(field_value registerFailures "$backing_stats_line")" = "0" ] ||
    fail "backing STATS registerFailures is not 0 on the privileged branch"
fi

backing_done_line="$(grep -m1 '^ok writable-mounted-host-backing: DONE ' "$log" || true)"
[ -n "$backing_done_line" ] || fail "backing DONE evidence line missing"
grep -Eq '^ok writable-mounted-host-backing: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=.+$' "$log" ||
  fail "backing DONE evidence line malformed"
[ "$(field_value mountpoint "$backing_done_line")" = "$backing_mountpoint" ] ||
  fail "backing DONE mountpoint differs from READY mountpoint"
grep -Eq '^ok writable-mounted-host-backing: clean-unmount mountpoint=.+ gone=1$' "$log" ||
  fail "backing clean-unmount evidence line missing"
grep -Eq '^ok writable-mounted-host-backing: suite complete$' "$log" ||
  fail "backing session completion evidence line missing"

pt_label="writable-mounted-host-passthrough"
pt_ready_count="$(grep -c "^ok ${pt_label}: READY " "$log" 2>/dev/null || true)"
pt_ready_line="$(grep -m1 "^ok ${pt_label}: READY " "$log" || true)"
[ "$pt_ready_count" = "1" ] || fail "passthrough READY evidence line count is $pt_ready_count (expected 1)"
[ -n "$pt_ready_line" ] || fail "passthrough READY evidence line missing"
grep -Eq "^ok ${pt_label}: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=.+$" "$log" ||
  fail "passthrough READY evidence line malformed"
pt_mountpoint="$(field_value mountpoint "$pt_ready_line")"
pt_protocol="$(field_value protocol "$pt_ready_line")"
[[ "$pt_mountpoint" =~ ^.*/leanin-fuse-writable-mounted-host\.[^/]+/run/passthrough/mnt$ ]] ||
  fail "passthrough mountpoint '$pt_mountpoint' is not under the temporary passthrough workdir"

grep -Eq "^ok ${pt_label}: virtual-read path=virtual\.txt bytes=[0-9]+ exact=1$" "$log" ||
  fail "passthrough virtual read evidence line missing"
grep -Eq "^ok ${pt_label}: virtual-write op=overwrite path=virtual\.txt bytes=[0-9]+ exact=1$" "$log" ||
  fail "passthrough virtual overwrite evidence line missing"
grep -Eq "^ok ${pt_label}: virtual-write op=append path=virtual\.txt bytes=[0-9]+ exact=1$" "$log" ||
  fail "passthrough virtual append evidence line missing"
grep -Eq "^ok ${pt_label}: virtual-write op=truncate path=virtual\.txt bytes=8 exact=1$" "$log" ||
  fail "passthrough virtual truncate evidence line missing"
grep -Eq "^ok ${pt_label}: virtual-write op=fsync path=passthrough-fsync\.bin bytes=4096 exact=1$" "$log" ||
  fail "passthrough virtual fsync evidence line missing"
grep -Eq "^ok ${pt_label}: virtual-namespace op=mkdir path=pt-dir file=pt-file\.txt bytes=[0-9]+ exact=1$" "$log" ||
  fail "passthrough virtual mkdir evidence line missing"
grep -Eq "^ok ${pt_label}: virtual-namespace op=rename path=pt-dir/moved\.txt bytes=[0-9]+ old-absent=1 exact=1$" "$log" ||
  fail "passthrough virtual rename evidence line missing"
grep -Eq "^ok ${pt_label}: virtual-namespace op=unlink path=pt-dir/moved\.txt absent=1$" "$log" ||
  fail "passthrough virtual unlink evidence line missing"
grep -Eq "^ok ${pt_label}: virtual-namespace op=rmdir path=pt-dir absent=1$" "$log" ||
  fail "passthrough virtual rmdir evidence line missing"

pt_open_line="$(grep -m1 "^ok ${pt_label}: backing-write-open path=backing\\.txt mode=" "$log" || true)"
[ -n "$pt_open_line" ] || fail "passthrough backing-write-open evidence line missing"
pt_mode="$(field_value mode "$pt_open_line")"
pt_backing_file="$tmp/run/passthrough/backing.txt"
[ -f "$pt_backing_file" ] || fail "passthrough host backing file is missing at $pt_backing_file"
pt_initial=$'backing payload for kernel passthrough\n'
pt_patch='KERNEL-PATCH'
case "$pt_mode" in
  blocked)
    grep -Eq "^ok ${pt_label}: backing-write-open path=backing\.txt mode=blocked errno=1 blocked-lines=1 backing=unchanged$" "$log" ||
      fail "passthrough blocked backing-write-open evidence line missing"
    printf '%s' "$pt_initial" > "$tmp/pt_expected_backing"
    cmp -s "$tmp/pt_expected_backing" "$pt_backing_file" ||
      fail "passthrough host backing bytes changed on the blocked branch"
    pt_report="$tmp/report.passthrough"
    [ -f "$pt_report" ] || fail "passthrough server report copy is missing"
    pt_blocked_count="$(grep -c '^BLOCKED ' "$pt_report" 2>/dev/null || true)"
    [ "$pt_blocked_count" = "1" ] ||
      fail "passthrough report has $pt_blocked_count BLOCKED lines (expected 1)"
    pt_blocked_line="$(grep -m1 '^BLOCKED ' "$pt_report" || true)"
    [[ "$pt_blocked_line" =~ ^BLOCKED\ phase=backing-open\ errno=1\ detail=registering\ backing\ file\ for\ logical\ id\ 1\ failed:\ errno\ 1\ mountTool=fusermount3\ protocol=([0-9]+\.[0-9]+)\ mountpoint=(.+)$ ]] ||
      fail "passthrough BLOCKED line does not match the exact expected shape: $pt_blocked_line"
    [ "${BASH_REMATCH[1]}" = "$pt_protocol" ] ||
      fail "passthrough BLOCKED protocol '${BASH_REMATCH[1]}' != READY protocol '$pt_protocol'"
    [ "${BASH_REMATCH[2]}" = "$pt_mountpoint" ] ||
      fail "passthrough BLOCKED mountpoint '${BASH_REMATCH[2]}' != READY mountpoint '$pt_mountpoint'"
    if grep -Eq '^ERROR ' "$pt_report" 2>/dev/null; then
      fail "passthrough server report contains an ERROR line on the blocked host branch"
    fi
    ;;
  privileged)
    grep -Eq "^ok ${pt_label}: backing-write-open path=backing\.txt mode=privileged patch=12 host-exact=1 mounted-exact=1$" "$log" ||
      fail "passthrough privileged backing-write-open evidence line missing"
    printf '%s%s' "$pt_patch" "${pt_initial:12}" > "$tmp/pt_expected_backing"
    cmp -s "$tmp/pt_expected_backing" "$pt_backing_file" ||
      fail "passthrough host backing bytes differ from expected patched bytes on the privileged branch"
    if [ -f "$tmp/report.passthrough" ] && grep -Eq '^BLOCKED ' "$tmp/report.passthrough" 2>/dev/null; then
      fail "privileged passthrough session emitted a BLOCKED line"
    fi
    ;;
  *)
    fail "passthrough backing-write-open mode '$pt_mode' is neither blocked nor privileged"
    ;;
esac

pt_stats_line="$(grep -m1 "^ok ${pt_label}: STATS " "$log" || true)"
[ -n "$pt_stats_line" ] || fail "passthrough STATS evidence line missing"
for key in activeEntries activeHandles releaseFailures closeFailures readsBacking backingWriteRefusals; do
  value="$(field_value "$key" "$pt_stats_line")"
  [ "$value" = "0" ] || fail "passthrough STATS ${key}='${value}' (expected 0)"
done
for key in opensBacking opensBackingWritable opensVirtual readsVirtual metadataRequests \
           releases deniedOpens registerFailures writeRequests userspaceWrites \
           kernelOpens reuses kernelCloses closeFailures; do
  value="$(field_value "$key" "$pt_stats_line")"
  [[ "$value" =~ ^[0-9]+$ ]] || fail "passthrough STATS ${key}='${value}' is not numeric"
done
num_ge userspaceWrites "$(field_value userspaceWrites "$pt_stats_line")" 1
num_ge writeRequests "$(field_value writeRequests "$pt_stats_line")" 1
num_ge opensVirtual "$(field_value opensVirtual "$pt_stats_line")" 1
num_ge readsVirtual "$(field_value readsVirtual "$pt_stats_line")" 1
num_ge releases "$(field_value releases "$pt_stats_line")" 1
if [ "$pt_mode" = "blocked" ]; then
  [ "$(field_value opensBacking "$pt_stats_line")" = "0" ] ||
    fail "passthrough STATS opensBacking is not 0 on the blocked host branch"
  [ "$(field_value opensBackingWritable "$pt_stats_line")" = "0" ] ||
    fail "passthrough STATS opensBackingWritable is not 0 on the blocked host branch"
  num_ge registerFailures "$(field_value registerFailures "$pt_stats_line")" 1
  [ "$(field_value kernelOpens "$pt_stats_line")" = "0" ] ||
    fail "passthrough STATS kernelOpens is not 0 on the blocked host branch"
  [ "$(field_value kernelCloses "$pt_stats_line")" = "0" ] ||
    fail "passthrough STATS kernelCloses is not 0 on the blocked host branch"
else
  num_ge opensBacking "$(field_value opensBacking "$pt_stats_line")" 1
  num_ge opensBackingWritable "$(field_value opensBackingWritable "$pt_stats_line")" 1
  num_ge kernelOpens "$(field_value kernelOpens "$pt_stats_line")" 1
  [ "$(field_value kernelCloses "$pt_stats_line")" = "$(field_value kernelOpens "$pt_stats_line")" ] ||
    fail "passthrough STATS kernelCloses != kernelOpens on the privileged branch"
  [ "$(field_value registerFailures "$pt_stats_line")" = "0" ] ||
    fail "passthrough STATS registerFailures is not 0 on the privileged branch"
fi

pt_done_line="$(grep -m1 "^ok ${pt_label}: DONE " "$log" || true)"
[ -n "$pt_done_line" ] || fail "passthrough DONE evidence line missing"
grep -Eq "^ok ${pt_label}: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=.+$" "$log" ||
  fail "passthrough DONE evidence line malformed"
[ "$(field_value mountpoint "$pt_done_line")" = "$pt_mountpoint" ] ||
  fail "passthrough DONE mountpoint differs from READY mountpoint"
[ "$(field_value protocol "$pt_done_line")" = "$pt_protocol" ] ||
  fail "passthrough DONE protocol differs from READY protocol"
grep -Eq "^ok ${pt_label}: clean-unmount mountpoint=.+ gone=1$" "$log" ||
  fail "passthrough clean-unmount evidence line missing"
grep -Eq "^ok ${pt_label}: suite complete$" "$log" ||
  fail "passthrough suite completion evidence line missing"

check_metric_line() {
  local label="$1" scope="$2" phase="$3" pattern count
  if [ "$phase" = "latency" ]; then
    pattern="^ok ${label}: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+(\\.[0-9]+)+ protocol=7\\.[0-9]+ pump=leanin-iosource scope=${scope} op=write phase=latency count=[0-9]+ bytes=[0-9]+ elapsedNs=[0-9]+ minNs=[0-9]+ p50Ns=[0-9]+ p95Ns=[0-9]+ p99Ns=[0-9]+ maxNs=[0-9]+\$"
  else
    pattern="^ok ${label}: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+(\\.[0-9]+)+ protocol=7\\.[0-9]+ pump=leanin-iosource scope=${scope} op=write phase=throughput count=[0-9]+ bytes=[0-9]+ elapsedNs=[0-9]+ rateMiBps=[0-9]+\\.[0-9]{3}\$"
  fi
  count="$(grep -Ec -- "$pattern" "$log" 2>/dev/null || true)"
  [ "$count" = "1" ] ||
    fail "METRIC evidence ${label} scope=${scope} phase=${phase} count=${count} (expected 1)"
}
check_metric_line "writable-mounted-host" "projection-userspace" "latency"
check_metric_line "writable-mounted-host" "projection-userspace" "throughput"
check_metric_line "$pt_label" "passthrough-virtual" "latency"
check_metric_line "$pt_label" "passthrough-virtual" "throughput"
if [ "$pt_mode" = "blocked" ]; then
  kernel_metric_count="$(grep -Ec '^ok [^:]*: METRIC .* scope=kernel-passthrough ' "$log" 2>/dev/null || true)"
  [ "$kernel_metric_count" = "0" ] ||
    fail "blocked host path emitted ${kernel_metric_count} kernel-passthrough METRIC lines"
else
  check_metric_line "$pt_label" "kernel-passthrough" "latency"
  check_metric_line "$pt_label" "kernel-passthrough" "throughput"
fi

if grep -Eq '^FAIL ' "$log" 2>/dev/null; then
  fail "client driver reported a FAIL line"
fi
if grep -Eq '^(BLOCKED|ERROR) ' "$log" 2>/dev/null; then
  fail "raw BLOCKED or ERROR line leaked into the client log"
fi
if is_mounted "$mnt"; then
  fail "mountpoint $mnt is still mounted after the suite"
fi
if grep -Fq 'leanin-fuse-writable-mounted-host.' /proc/self/mountinfo 2>/dev/null; then
  fail "a writable-mounted host mount is still listed in /proc/self/mountinfo"
fi
if [ -n "${LEANIN_FUSE_WRITABLE_MOUNTED_EVIDENCE_DIR:-}" ]; then
  mkdir -p "$LEANIN_FUSE_WRITABLE_MOUNTED_EVIDENCE_DIR" ||
    fail "cannot create evidence directory $LEANIN_FUSE_WRITABLE_MOUNTED_EVIDENCE_DIR"
  for report in report report.faults report.backing report.passthrough; do
    [ -f "$tmp/$report" ] || fail "host server report $tmp/$report is missing"
    cp -f "$tmp/$report" "$LEANIN_FUSE_WRITABLE_MOUNTED_EVIDENCE_DIR/$report" ||
      fail "cannot copy host server report $report"
  done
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
    *"leanin-fuse-writable-mounted"*"$tmp"*)
      leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
      ;;
  esac
done
if [ -n "$leftover" ]; then
  fail "leftover server process: $leftover"
fi

echo "ok writable-mounted-host: projection evidence verified"
echo "ok writable-mounted-host: passthrough evidence verified"
exit 0
