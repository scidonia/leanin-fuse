#!/usr/bin/env bash
# P7S7 contract: deterministic single-runtime composition and blocking-placement anchors.
#
# Run from the worktree root:
#   bash tests/mounted/contracts/p7s7_composition.sh
#
# Optional: set LEANIN_FUSE_WORKTREE to scan an isolated extraction of a different revision.
# The script performs no repository writes, creates detector-control fixtures only under a
# temporary directory outside the repository, and removes them on every exit path. It mounts
# nothing and reaches no external service.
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
  echo "ok p7s7/$1"
  pass=$((pass + 1))
}
bad() {
  echo "FAIL p7s7/$1: $2"
  fail=$((fail + 1))
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s7-composition.XXXXXX")" || {
  echo "FAIL p7s7/setup: cannot create temporary directory"
  exit 1
}

status_before="$(git -C "$root" status --porcelain=v1 -uall 2>&1 || true)"

handler="$root/tests/mounted/MountedProjection/Handler.lean"
control="$root/tests/mounted/MountedProjection/Control.lean"
server="$root/tests/mounted/MountedProjection/Server.lean"

composition_files=()
for f in \
  "$root/tests/mounted/MountedProjection.lean" \
  "$root"/tests/mounted/MountedProjection/*.lean \
  "$root/tests/mounted/ServerMain.lean" \
  "$root/examples/cached-projection/CachedProjection.lean" \
  "$root"/examples/cached-projection/CachedProjection/*.lean; do
  [ -f "$f" ] && composition_files+=("$f")
done

for f in "$handler" "$control" "$server"; do
  if [ ! -f "$f" ]; then
    bad "missing-source" "required source file is absent: $f"
  fi
done

# --- 1. absent mechanisms, each with affirmative and clean controls -----------------------
absent_tokens=(
  'CachedProjection.Bridge'
  'Control.Executor'
  'Runtime.Handle.submit'
  'startCarriers'
)
absent_patterns=(
  'CachedProjection\.Bridge'
  'Control\.Executor'
  'Runtime\.Handle\.submit'
  'startCarriers'
)
absent_labels=(
  cached-projection-bridge
  control-executor
  runtime-handle-submit
  start-carriers
)
absent_clean="$tmp/absent-clean.lean"
printf '%s\n' 'clean fixture with ordinary identifiers alpha beta gamma' > "$absent_clean"

for i in "${!absent_tokens[@]}"; do
  token="${absent_tokens[$i]}"
  pattern="${absent_patterns[$i]}"
  label="${absent_labels[$i]}"
  affirm="$tmp/absent-${label}.lean"
  printf '%s\n' "$token" > "$affirm"
  if grep -qE -- "$pattern" "$affirm"; then
    ok "absent-${label}-detector-positive-control"
  else
    bad "absent-${label}-detector-positive-control" "detector missed $token in affirmative fixture"
  fi
  if grep -qE -- "$pattern" "$absent_clean"; then
    bad "absent-${label}-clean-control" "detector matched clean fixture"
  else
    ok "absent-${label}-clean-control"
  fi
  hits="$(grep -nE -- "$pattern" "${composition_files[@]}" 2>/dev/null)"
  if [ -z "$hits" ]; then
    ok "absent-${label}-in-composition"
  else
    bad "absent-${label}-in-composition" "found in composition sources: $(printf '%s\n' "$hits" | head -n 3 | tr '\n' ';')"
  fi
done

# The cached-projection example has no executor; the mounted server requires the one explicit
# entry executor checked in section 4 below.
example_files=()
for f in \
  "$root/examples/cached-projection/CachedProjection.lean" \
  "$root"/examples/cached-projection/CachedProjection/*.lean; do
  [ -f "$f" ] && example_files+=("$f")
done
sched_label="sched-executor"
printf '%s\n' 'Sched.Executor.new' > "$tmp/absent-${sched_label}.lean"
if grep -qE -- 'Sched\.Executor' "$tmp/absent-${sched_label}.lean"; then
  ok "absent-${sched_label}-detector-positive-control"
else
  bad "absent-${sched_label}-detector-positive-control" "detector missed Sched.Executor in affirmative fixture"
fi
if grep -qE -- 'Sched\.Executor' "$absent_clean"; then
  bad "absent-${sched_label}-clean-control" "detector matched clean fixture"
else
  ok "absent-${sched_label}-clean-control"
fi
example_hits="$(grep -nE -- 'Sched\.Executor' "${example_files[@]}" 2>/dev/null)"
if [ -z "$example_hits" ]; then
  ok "absent-${sched_label}-in-example"
else
  bad "absent-${sched_label}-in-example" "found in example sources: $(printf '%s\n' "$example_hits" | head -n 3 | tr '\n' ';')"
fi

# --- 2. mounted Handler: direct async Service, blocking placement, Context fields ---------
read_branch="$(awk '
  /^[[:space:]]*\| \.read / { flag=1 }
  /^[[:space:]]*\| \.release / { if (flag) exit }
  flag { print }
' "$handler" 2>/dev/null)"
if [ -n "$read_branch" ]; then
  ok "handler-read-branch-present"
else
  bad "handler-read-branch-present" "Handler.lean has no .read branch through .release"
fi
if printf '%s\n' "$read_branch" | grep -q 'CachedProjection\.Service\.handleRequestAsync'; then
  ok "handler-read-branch-async-service"
else
  bad "handler-read-branch-async-service" ".read branch does not call CachedProjection.Service.handleRequestAsync"
fi
if printf '%s\n' "$read_branch" | grep -Eq 'CachedProjection\.Bridge|openReadOnly|readBinFile|IO\.FS\.readFile|cachePath'; then
  bad "handler-read-branch-no-cache-or-bridge" ".read branch contains a forbidden cache/bridge read token"
else
  ok "handler-read-branch-no-cache-or-bridge"
fi

apply_async_anchor="$(awk '
  /Control\.applyLine/ { line=$0; if (line ~ /(←|<-)[[:space:]]*Control\.applyLine/) found=1 }
  END { print found ? "yes" : "no" }
' "$handler" 2>/dev/null)"
if [ "$apply_async_anchor" = "yes" ]; then
  ok "handler-control-applyline-awaited"
else
  bad "handler-control-applyline-awaited" "Handler.lean does not await Control.applyLine in the control lookup"
fi

run_blocking_anchor="$(awk '
  /Pump\.runBlocking/ { window=4 }
  window > 0 {
    if ($0 ~ /IO\.FS\.readFile ctx\.controlFile/) have_read=1
    if ($0 ~ /Backing\.Adapter\.register/) have_reg=1
    if ($0 ~ /Backing\.Adapter\.release/) have_rel=1
    window--
  }
  END { print (have_read && have_reg && have_rel) ? "yes" : "no" }
' "$handler" 2>/dev/null)"
if [ "$run_blocking_anchor" = "yes" ]; then
  ok "handler-runblocking-control-and-adapter-anchors"
else
  bad "handler-runblocking-control-and-adapter-anchors" "Handler.lean lacks Pump.runBlocking with control-file read and adapter register/release"
fi

context_block="$(awk '
  /^structure Context where/ { flag=1 }
  flag && /^[^[:space:]]/ && !/^structure Context where/ { exit }
  flag { print }
' "$handler" 2>/dev/null)"
if printf '%s\n' "$context_block" | grep -q 'blocking : Pump\.BlockingRunner'; then
  ok "handler-context-blocking-field"
else
  bad "handler-context-blocking-field" "Handler Context lacks blocking : Pump.BlockingRunner"
fi
if printf '%s\n' "$context_block" | grep -Eq '(^|[[:space:]])(bridge|controlExec) :'; then
  bad "handler-context-no-bridge-or-control-exec" "Handler Context still has a bridge/controlExec field"
else
  ok "handler-context-no-bridge-or-control-exec"
fi

# --- 3. mounted Control: async without Executor -------------------------------------------
if [ -f "$control" ]; then
  async_def_ok="$(awk '
    /^def applyCommand/ { block="command"; next }
    /^def applyLine/ { block="line"; next }
    /^def / || /^private def / { block="" }
    block == "command" && /LeanIn\.Task\.Async/ { command_async=1 }
    block == "line" && /LeanIn\.Task\.Async/ { line_async=1 }
    END { print (command_async && line_async) ? "yes" : "no" }
  ' "$control" 2>/dev/null)"
  if [ "$async_def_ok" = "yes" ]; then
    ok "control-async-definitions"
  else
    bad "control-async-definitions" "Control.lean does not define applyCommand/applyLine returning LeanIn.Task.Async"
  fi
  control_forbidden="$(grep -nE 'structure Executor|namespace Executor|LeanIn\.Sched\.Executor|Runtime\.Handle\.submit|startCarriers' "$control" 2>/dev/null)"
  if [ -z "$control_forbidden" ]; then
    ok "control-no-executor-or-carriers"
  else
    bad "control-no-executor-or-carriers" "Control.lean still contains executor/carrier tokens: $(printf '%s\n' "$control_forbidden" | head -n 3 | tr '\n' ';')"
  fi
else
  bad "control-async-definitions" "Control.lean absent"
  bad "control-no-executor-or-carriers" "Control.lean absent"
fi

# --- 4. mounted Server: explicit entry runtime, startup hook, no Bridge/extra runtime -----
if [ -f "$server" ]; then
  for anchor in \
    'onStart :=' \
    'Fixture\.setup' \
    'Pump\.BlockingRunner\.new' \
    'Pump\.BlockingRunner\.shutdown' \
    'withCarrierLoop' \
    'runOn' \
    'Io\.stop' \
    'Device\.runMountedAsync' \
    'MountOptions' \
    'stop\.installSignalHandlers' \
    'Pump\.Config' \
    'Pump\.Handler' \
    'Pump\.Hooks' \
    'onFuseSource' \
    'onBeforeClose' \
    'Backing\.passthroughSessionConfig' \
    'Backing\.passthroughEnabled'; do
    slug="$(printf '%s' "$anchor" | tr -c 'A-Za-z0-9' '-' | sed 's/-*$//')"
    if grep -Eq -- "$anchor" "$server"; then
      ok "server-anchor-${slug}"
    else
      bad "server-anchor-${slug}" "Server.lean lacks anchor $anchor"
    fi
  done
  executor_count="$(grep -Ec 'LeanIn\.Sched\.Executor\.new' "$server" 2>/dev/null || true)"
  if [ "${executor_count:-0}" = "1" ]; then
    ok "server-anchor-exactly-one-entry-executor"
  else
    bad "server-anchor-exactly-one-entry-executor" "expected one LeanIn.Sched.Executor.new, observed ${executor_count:-0}"
  fi
  server_forbidden="$(grep -nE 'Bridge\.new|bridge\.close|Control\.Executor|controlExec\.close' "$server" 2>/dev/null)"
  if [ -z "$server_forbidden" ]; then
    ok "server-no-bridge-or-control-exec"
  else
    bad "server-no-bridge-or-control-exec" "Server.lean still contains Bridge/control exec tokens: $(printf '%s\n' "$server_forbidden" | head -n 3 | tr '\n' ';')"
  fi

  # Removed entry-point and direct-mount names are assembled at runtime.
  old_run_mounted="Device.run""Mounted"
  old_run_sources="Device.run""Sources"
  old_run_descriptors="Device.run""Descriptors"
  old_pump_run="Pump.""run"
  old_adapter_run="Adapter.""run"
  old_shim_mount="Shim.""mount"
  old_shim_mount_writable="Shim.""mount""Writable"
  old_shim_unmount="Shim.""unmount"
  old_stop_close="stop.""close"
  old_run_mounted_re='Device\.runMounted([^A-Za-z_]|$)'
  old_run_sources_re='Device\.runSources([^A-Za-z_]|$)'
  old_run_descriptors_re='Device\.runDescriptors([^A-Za-z_]|$)'
  old_pump_run_re='Pump\.run([^A-Za-z_]|$)'
  old_adapter_run_re='Adapter\.run([^A-Za-z_]|$)'
  old_shim_mount_re='Shim\.mount([^A-Za-z_]|$)'
  old_shim_mount_writable_re='Shim\.mountWritable'
  old_shim_unmount_re='Shim\.unmount'
  old_stop_close_re='stop\.close'
  removed_tokens=(
    "$old_run_mounted"
    "$old_run_sources"
    "$old_run_descriptors"
    "$old_pump_run"
    "$old_adapter_run"
    "$old_shim_mount"
    "$old_shim_mount_writable"
    "$old_shim_unmount"
  )
  removed_patterns=(
    "$old_run_mounted_re"
    "$old_run_sources_re"
    "$old_run_descriptors_re"
    "$old_pump_run_re"
    "$old_adapter_run_re"
    "$old_shim_mount_re"
    "$old_shim_mount_writable_re"
    "$old_shim_unmount_re"
  )
  removed_labels=(
    old-mount-entry
    old-sources-entry
    old-descriptors-entry
    old-pump-run-entry
    old-adapter-run-entry
    direct-shim-mount
    direct-shim-mount-writable
    direct-shim-unmount
  )
  for i in "${!removed_tokens[@]}"; do
    token="${removed_tokens[$i]}"
    pattern="${removed_patterns[$i]}"
    label="${removed_labels[$i]}"
    affirm="$tmp/server-removed-${label}.lean"
    printf '%s\n' "$token mnt" > "$affirm"
    if grep -qE -- "$pattern" "$affirm"; then
      ok "server-removed-${label}-detector-positive-control"
    else
      bad "server-removed-${label}-detector-positive-control" "detector missed token in affirmative fixture"
    fi
    if grep -qE -- "$pattern" "$absent_clean"; then
      bad "server-removed-${label}-clean-control" "detector matched clean fixture"
    else
      ok "server-removed-${label}-clean-control"
    fi
    hits="$(grep -nE -- "$pattern" "$server" 2>/dev/null)"
    if [ -z "$hits" ]; then
      ok "server-no-${label}"
    else
      bad "server-no-${label}" "Server.lean contains removed/direct token: $(printf '%s\n' "$hits" | head -n 3 | tr '\n' ';')"
    fi
  done
  printf '%s\n' "$old_stop_close" > "$tmp/server-stop-close-affirm.lean"
  printf '%s\n' 'Shim.uninstallStopSignalHandlers' > "$tmp/server-stop-close-clean.lean"
  if grep -qE -- "$old_stop_close_re" "$tmp/server-stop-close-affirm.lean"; then
    ok "server-stop-close-detector-positive-control"
  else
    bad "server-stop-close-detector-positive-control" "detector missed stop close in affirmative fixture"
  fi
  if grep -qE -- "$old_stop_close_re" "$tmp/server-stop-close-clean.lean"; then
    bad "server-stop-close-clean-control" "detector matched clean fixture"
  else
    ok "server-stop-close-clean-control"
  fi
  run_async_line="$(grep -nE 'Device\.runMountedAsync' "$server" 2>/dev/null | tail -n1 | cut -d: -f1)"
  if [[ "${run_async_line:-}" =~ ^[0-9]+$ ]]; then
    post_run_teardown="$(tail -n +"$((run_async_line + 1))" "$server" 2>/dev/null | grep -En -- "$old_stop_close_re" || true)"
    if [ -z "$post_run_teardown" ]; then
      ok "server-no-post-run-stop-close"
    else
      bad "server-no-post-run-stop-close" "Server.lean closes stop after the carrier block"
    fi
  else
    bad "server-no-post-run-stop-close" "Server.lean lacks Device.runMountedAsync"
  fi
else
  bad "server-anchor-missing" "Server.lean absent"
fi

# --- 5. read-only invariant ---------------------------------------------------------------
status_after="$(git -C "$root" status --porcelain=v1 -uall 2>&1 || true)"
if [ "$status_before" = "$status_after" ]; then
  ok "readonly-git-status-unchanged"
else
  bad "readonly-git-status-unchanged" "git status changed during the scan"
fi

if [ "$fail" -ne 0 ]; then
  echo "p7s7 composition: $pass passed, $fail failed"
  exit 1
fi
echo "p7s7 composition: $pass passed, 0 failed"
exit 0
