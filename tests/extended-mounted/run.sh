#!/usr/bin/env bash
# Self-contained mounted extended-operation verification gate.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/extended-mounted/run.sh
# If `lake` is absent the script re-executes itself through `nix develop "path:<root>"`.
#
# Steps (each prints `ok <step>` or `FAIL <step>`; the script exits 0 only when every step passes):
#   1. build prerequisites and the mounted server (`examples/writable-projection`,
#      `packages/leanin-fuse-device`, `tests/extended-mounted`);
#   2. host projection evidence: run `host_suite.sh` (which wraps itself in `unshare -Urm` when
#      unprivileged and requires the projection suite evidence lines);
#   3. host passthrough evidence: check the relayed passthrough suite evidence lines and report
#      from the same host run.
# Any missing tool, build failure, host failure, or missing evidence is an explicit FAIL, never a
# skip. Temporary trees live outside the repository and are removed by the cleanup trap.
set -u
export PYTHONDONTWRITEBYTECODE=1

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"

run_tmp=""
host_log=""
host_reports=""

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ -n "$run_tmp" ]; then
    local line fields mp
    while IFS= read -r line; do
      read -r -a fields <<< "$line"
      mp="${fields[4]:-}"
      case "$mp" in
        "$run_tmp"/*)
          if [ -d "$mp" ]; then
            fusermount3 -u -z -- "$mp" >/dev/null 2>&1 || true
          fi
          ;;
      esac
    done < /proc/self/mountinfo
  fi
  if [ -n "$run_tmp" ] && [ -d "$run_tmp" ]; then
    rm -rf "$run_tmp"
  fi
  rm -rf "$script_dir/__pycache__"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if ! command -v lake >/dev/null 2>&1; then
  if command -v nix >/dev/null 2>&1; then
    exec env PYTHONDONTWRITEBYTECODE=1 nix develop "path:$root" -c bash "$script_dir/run.sh" "$@"
  fi
  echo "FAIL tests/extended-mounted/run.sh: lake is unavailable and nix is unavailable" >&2
  exit 1
fi

if [ "$#" -ne 0 ]; then
  echo "usage: tests/extended-mounted/run.sh" >&2
  exit 2
fi

failed=0
run_step() {
  local name="$1"
  shift
  echo "== $name"
  if "$@"; then
    echo "ok $name"
  else
    echo "FAIL $name"
    failed=1
  fi
}

build_writable_projection() {
  (cd "$root/examples/writable-projection" && lake build)
}

build_device_package() {
  (cd "$root/packages/leanin-fuse-device" && lake build)
}

build_extended_mounted_package() {
  (cd "$root/tests/extended-mounted" && lake build)
}

host_projection_evidence() {
  local log rc report pattern
  run_tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-extended-mounted-gate.XXXXXX")" ||
    {
      echo "FAIL host projection evidence: mktemp failed" >&2
      return 1
    }
  host_log="$run_tmp/host.log"
  host_reports="$run_tmp/host-reports"
  mkdir -p "$host_reports" ||
    {
      echo "FAIL host projection evidence: cannot create $host_reports" >&2
      return 1
    }
  LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR="$host_reports" \
    bash "$script_dir/host_suite.sh" > "$host_log" 2>&1
  rc=$?
  cat "$host_log"
  if [ "$rc" -ne 0 ]; then
    echo "FAIL host projection evidence: host_suite.sh exited $rc" >&2
    return 1
  fi
  log="$host_log"
  report="$host_reports/report.projection"
  if [ ! -f "$report" ]; then
    echo "FAIL host projection evidence: projection server report is missing at $report" >&2
    return 1
  fi
  for pattern in \
    '^ok extended-mounted-host: projection evidence verified$' \
    '^ok extended-mounted-host-projection: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=.+$' \
    '^ok extended-mounted-host-projection: readdirplus path=/ext exact=1 attrs=exact$' \
    '^ok extended-mounted-host-projection: fixture path=data/backing\.bin size=262144 mode=438$' \
    '^ok extended-mounted-host-projection: statx path=ext/mutable\.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact$' \
    '^ok extended-mounted-host-projection: backing-read-open path=data/backing\.bin mode=(blocked|privileged) ' \
    '^ok extended-mounted-host-projection: perm-readonly path=ext/readonly\.txt ' \
    '^ok extended-mounted-host-projection: perm-mode path=ext/perm-0444\.txt ' \
    '^ok extended-mounted-host-projection: perm-policy path=ext/deny\.txt ' \
    '^ok extended-mounted-host-projection: perm-dir path=ext/dir-0555 ' \
    '^ok extended-mounted-host-projection: refusal-state ' \
    '^ok extended-mounted-host-projection: symlink path=ext/xe-link ' \
    '^ok extended-mounted-host-projection: hardlink path=ext/xe-hard ' \
    '^ok extended-mounted-host-projection: mknod path=ext/xe-mknod ' \
    '^ok extended-mounted-host-projection: fsyncdir paths=root,ext ok=1$' \
    '^ok extended-mounted-host-projection: xattr path=ext/xt-xattr ' \
    '^ok extended-mounted-host-projection: xattr-link path=ext/xt-xshare ' \
    '^ok extended-mounted-host-projection: fallocate path=ext/xt-falloc\.bin ' \
    '^ok extended-mounted-host-projection: copy-file-range ' \
    '^ok extended-mounted-host-projection: lseek path=ext/xt-lseek\.bin ' \
    '^ok extended-mounted-host-projection: STATS .*readdirplus=[1-9][0-9]* .*readlink=[1-9][0-9]* .*getxattr=[1-9][0-9]* .*listxattr=[1-9][0-9]* .*statx=[1-9][0-9]* .*lseek=[1-9][0-9]* .*fsyncdir=[1-9][0-9]* .*symlink=[1-9][0-9]* .*link=[1-9][0-9]* .*mknod=[1-9][0-9]* .*setxattr=[1-9][0-9]* .*removexattr=[1-9][0-9]* .*fallocate=[1-9][0-9]* .*copy_file_range=[1-9][0-9]* ' \
    '^ok extended-mounted-host-projection: STATS .*activeEntries=0 activeHandles=0 ' \
    '^ok extended-mounted-host-projection: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=.+$' \
    '^ok extended-mounted-host-projection: clean-unmount mountpoint=.+ gone=1$' \
    '^ok extended-mounted-host-projection: suite complete$'; do
    if ! grep -Eq -- "$pattern" "$log"; then
      echo "FAIL host projection evidence: missing required evidence matching ${pattern}" >&2
      return 1
    fi
  done
  if grep -Eq '^FAIL ' "$log"; then
    echo "FAIL host projection evidence: host log contains a FAIL line" >&2
    return 1
  fi
  if grep -Eq '^(BLOCKED|ERROR) ' "$log"; then
    echo "FAIL host projection evidence: host log contains a raw BLOCKED or ERROR line" >&2
    return 1
  fi
  if ! grep -Eq '^READY ' "$report" || ! grep -Eq '^STATS ' "$report" ||
     ! grep -Eq '^DONE pid=[0-9]+ status=ok cleanUnmount=ok ' "$report"; then
    echo "FAIL host projection evidence: report $report lacks READY/STATS/DONE(status=ok cleanUnmount=ok)" >&2
    return 1
  fi
  return 0
}

host_passthrough_evidence() {
  local log report pattern
  log="$host_log"
  if [ -z "$log" ] || [ ! -f "$log" ]; then
    echo "FAIL host passthrough evidence: host log is missing from the projection step" >&2
    return 1
  fi
  report="$host_reports/report.passthrough"
  if [ ! -f "$report" ]; then
    echo "FAIL host passthrough evidence: passthrough server report is missing at $report" >&2
    return 1
  fi
  for pattern in \
    '^ok extended-mounted-host: passthrough evidence verified$' \
    '^ok extended-mounted-host-passthrough: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=.+$' \
    '^ok extended-mounted-host-passthrough: readdirplus path=/ext exact=1 attrs=exact$' \
    '^ok extended-mounted-host-passthrough: fixture path=backing\.txt size=262144 mode=438$' \
    '^ok extended-mounted-host-passthrough: statx path=ext/mutable\.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact$' \
    '^ok extended-mounted-host-passthrough: backing-write-open path=backing\.txt mode=(blocked|privileged) ' \
    '^ok extended-mounted-host-passthrough: perm-readonly path=ext/readonly\.txt ' \
    '^ok extended-mounted-host-passthrough: perm-mode path=ext/perm-0444\.txt ' \
    '^ok extended-mounted-host-passthrough: perm-policy path=ext/deny\.txt ' \
    '^ok extended-mounted-host-passthrough: perm-dir path=ext/dir-0555 ' \
    '^ok extended-mounted-host-passthrough: refusal-state ' \
    '^ok extended-mounted-host-passthrough: symlink path=ext/xe-link ' \
    '^ok extended-mounted-host-passthrough: hardlink path=ext/xe-hard ' \
    '^ok extended-mounted-host-passthrough: mknod path=ext/xe-mknod ' \
    '^ok extended-mounted-host-passthrough: fsyncdir paths=root,ext ok=1$' \
    '^ok extended-mounted-host-passthrough: xattr path=ext/xt-xattr ' \
    '^ok extended-mounted-host-passthrough: xattr-link path=ext/xt-xshare ' \
    '^ok extended-mounted-host-passthrough: fallocate path=ext/xt-falloc\.bin ' \
    '^ok extended-mounted-host-passthrough: copy-file-range ' \
    '^ok extended-mounted-host-passthrough: lseek path=ext/xt-lseek\.bin ' \
    '^ok extended-mounted-host-passthrough: STATS .*readdirplus=[1-9][0-9]* .*readlink=[1-9][0-9]* .*getxattr=[1-9][0-9]* .*listxattr=[1-9][0-9]* .*statx=[1-9][0-9]* .*lseek=[1-9][0-9]* .*fsyncdir=[1-9][0-9]* .*symlink=[1-9][0-9]* .*link=[1-9][0-9]* .*mknod=[1-9][0-9]* .*setxattr=[1-9][0-9]* .*removexattr=[1-9][0-9]* .*fallocate=[1-9][0-9]* .*copy_file_range=[1-9][0-9]* ' \
    '^ok extended-mounted-host-passthrough: STATS .*activeEntries=0 activeHandles=0 ' \
    '^ok extended-mounted-host-passthrough: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=.+$' \
    '^ok extended-mounted-host-passthrough: clean-unmount mountpoint=.+ gone=1$' \
    '^ok extended-mounted-host-passthrough: suite complete$'; do
    if ! grep -Eq -- "$pattern" "$log"; then
      echo "FAIL host passthrough evidence: missing required evidence matching ${pattern}" >&2
      return 1
    fi
  done
  if grep -Eq '^FAIL ' "$log"; then
    echo "FAIL host passthrough evidence: host log contains a FAIL line" >&2
    return 1
  fi
  if grep -Eq '^(BLOCKED|ERROR) ' "$log"; then
    echo "FAIL host passthrough evidence: host log contains a raw BLOCKED or ERROR line" >&2
    return 1
  fi
  if ! grep -Eq '^READY ' "$report" || ! grep -Eq '^STATS ' "$report" ||
     ! grep -Eq '^DONE pid=[0-9]+ status=ok cleanUnmount=ok ' "$report"; then
    echo "FAIL host passthrough evidence: report $report lacks READY/STATS/DONE(status=ok cleanUnmount=ok)" >&2
    return 1
  fi
  return 0
}

run_step "build writable-projection example" build_writable_projection
run_step "build leanin-fuse-device package" build_device_package
run_step "build extended-mounted package" build_extended_mounted_package
run_step "host projection evidence" host_projection_evidence
run_step "host passthrough evidence" host_passthrough_evidence

if [ "$failed" -ne 0 ]; then
  echo "FAIL tests/extended-mounted/run.sh"
  exit 1
fi
echo "ok tests/extended-mounted/run.sh"
exit 0
