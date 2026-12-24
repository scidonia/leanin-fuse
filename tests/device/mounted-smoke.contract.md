# Mounted smoke behavior scenarios

### SMOKE1 — Mount, tool, and protocol report

- **Actor:** a user/checker running `tests/device/mounted-smoke.sh` (directly or through `tests/device/run.sh`) on a Linux host, mounting a read-only `Fuse.Mem` filesystem through `/dev/fuse` via `fusermount3`.
- **Boundary:** the mounted filesystem at the temporary mountpoint, the kernel `/dev/fuse` `INIT` negotiation reported by `Pump.Hooks.onNegotiated`, the `fusermount3` helper identity/version from `Shim.mount`/`Shim.mountToolVersion`, and the server's machine-readable `READY`/`BLOCKED` report lines and exit status.
- **Given:** a live server process started for a fresh temporary mountpoint `$mnt` and a report path, with the real `fusermount3` helper on `PATH`; or a host where the mount syscall/helper is refused (for example outside a user namespace without `CAP_SYS_ADMIN`).
- **When:** the server mounts `$mnt` read-only through `Shim.mount`, completes the kernel `INIT` exchange, and writes its `READY` line; the shell parses that line and validates every field.
- **Then:** the `READY` line carries `pid=` equal to the server's numeric process id; `mountTool=` equal to `fusermount3`; `mountToolVersion=` a dotted-numeric version matching the installed `fusermount3` helper; `protocol=<major>.<minor>` with major `7` whose value equals the protocol version negotiated in the kernel `INIT` reply (`out.major`.`out.minor` recorded by `onNegotiated`), not a retyped constant; and `mountpoint=` equal to the exact `$mnt` path. The shell fails if any field is absent, malformed, or disagrees with the expected value. On a host where mounting is refused, the server reports `BLOCKED phase=mount ... mountTool=fusermount3 ...` with the exact helper/syscall detail and exits nonzero without emitting `READY` or claiming mounted success.
- **Why:** so a mounted run proves the real kernel exchange happened through the reported tool and negotiated protocol version, and an unmountable host reports its exact blocker instead of a false success.

### SMOKE2 — Directory listing and file contents

- **Actor:** a user/checker running client commands (`ls`, `cat`) against the mounted temporary mountpoint.
- **Boundary:** the mounted filesystem visible at `$mnt` and its nested directory `sub`, served from the `Fuse.Mem` tree (`hello.txt`, `answer.txt`, `sub/nested.txt`) over the pump.
- **Given:** a server serving the in-memory tree with virtual file contents `hello from leanin-fuse mounted smoke\n`, `42\n`, and `nested value\n`, and the shell's expected fixture files with those exact bytes.
- **When:** the checker lists the mountpoint root and `sub` with `ls -1` (locale `C`, sorted), and reads each of the three files with `cat` into captured output files.
- **Then:** the root listing equals exactly `answer.txt`, `hello.txt`, `sub` (sorted, no extra entries); the `sub` listing equals exactly `nested.txt`; and each captured file is byte-for-byte equal to its expected fixture file (`cmp` equality of the `hello.txt`, `answer.txt`, and `sub/nested.txt` bytes), not merely containing the expected tokens.
- **Why:** so reads through the real mounted kernel path return the exact in-memory provider bytes and directory structure.

### SMOKE3 — Concurrent readers

- **Actor:** a user/checker starting twelve simultaneous `cat` client processes against the mounted temporary mountpoint.
- **Boundary:** the mounted filesystem at `$mnt` serving concurrent `READ`/`OPEN` requests through the pump's per-request LeanIn tasks bounded by `Pump.Config.maxInFlight` (16).
- **Given:** a live mounted server over the `Fuse.Mem` tree, and the expected fixture bytes for `hello.txt`, `answer.txt`, and `sub/nested.txt`.
- **When:** twelve `cat` processes are started together, spanning the three files, and the checker waits for each process and captures its output.
- **Then:** every one of the twelve readers exits with status `0`, and each reader's captured output is byte-for-byte equal to the expected fixture bytes for the file that reader requested.
- **Why:** so concurrent kernel requests are served correctly and completely without interleaving or corruption.

### SMOKE4 — Read-only enforcement

- **Actor:** a user/checker attempting to write to a file on the mounted temporary mountpoint.
- **Boundary:** the read-only mounted filesystem at `$mnt` and the `Fuse.Mem` virtual file `hello.txt`.
- **Given:** a live mounted server whose `hello.txt` has expected content `hello from leanin-fuse mounted smoke\n`, and the shell's expected fixture file with those bytes.
- **When:** the checker opens `$mnt/hello.txt` for writing (truncating shell redirection) and attempts to write `x`, then re-reads `hello.txt`.
- **Then:** the write attempt fails (nonzero shell status; the open/write is refused), and `hello.txt` re-read is byte-for-byte equal to its expected fixture bytes, unchanged.
- **Why:** so the mount is genuinely read-only and refuses mutation without altering the served content.

### SMOKE5 — Stop, drain, and clean unmount

- **Actor:** a user/checker signaling the mounted server to stop and inspecting its shutdown report and the kernel mount table.
- **Boundary:** SIGTERM delivered to the server process, the server's `Shim.StopDescriptor`, `Device.runMounted`'s drain/close/one-shot shutdown cleanup (`Shim.unmount`), the server's `DONE` report line and exit status, `/proc/self/mountinfo`, and the shell cleanup trap.
- **Given:** a live mounted server that has emitted `READY` with `mountTool=fusermount3`, `protocol=<major>.<minor>`, and `mountpoint=$mnt`.
- **When:** the checker sends SIGTERM to the server's reported pid and waits for the server process to exit, then reads the report file and `/proc/self/mountinfo`; separately, the shell script exits on any path (success, failure, or interrupt) with its cleanup trap armed.
- **Then:** SIGTERM triggers the stop descriptor, the pump drains in-flight work and closes its sources once, and the one-shot shutdown cleanup closes the stop descriptor and unmounts through `fusermount3` once; the server exits with status `0` and its `DONE` line reports `status=ok`, `cleanUnmount=ok`, the same `mountTool=fusermount3` as `READY`, and the same `protocol` value as `READY`; the mountpoint path `$mnt` is no longer listed in `/proc/self/mountinfo`; and on every shell exit path the cleanup trap force-unmounts any still-mounted `$mnt` and removes the temporary directory.
- **Why:** so stopping the server drains cleanly, unmounts the kernel mount once, reports the same tool/protocol as startup, and leaves no mounted or temporary residue.

### SMOKE6 — Full runner integration

- **Actor:** a user/checker running `tests/device/run.sh` from the worktree root inside the flake dev shell, with and without `--deterministic-only`.
- **Boundary:** the shell runner's ordered step execution (`package build`, `device deterministic check`, `shim contract check`, `pump contract check`, `mounted smoke`, `writable mounted smoke`), its per-step `ok`/`FAIL` output lines, its `--deterministic-only` skip report for both mounted smokes, and its process exit status; `tests/device/mounted-smoke.sh` self-wrapping each mounted run in `unshare -Urm` when the caller lacks privilege.
- **Given:** a worktree with the `leanin-fuse-device` package and device `tests/device/` checks, `lake` available through the dev shell, and a host with `/dev/fuse` and `fusermount3` (or an environment where the mount/userns attempt is refused).
- **When:** run `tests/device/run.sh` with no arguments, and separately run `tests/device/run.sh --deterministic-only`.
- **Then:** the default run builds the package and executes the deterministic device check (reporting `all checks passed (79 cases)`), shim contract check (reporting `all contract checks passed (101 cases)`), pump contract check (reporting `all contract checks passed (560 cases)`), the real read-only mounted smoke, and then the writable mounted smoke in order, printing `ok <step>` for each passing step or `FAIL <step>` plus a final `FAIL tests/device/run.sh` and nonzero exit if any step fails, and exits `0` only when all steps including both mounted smokes pass; the read-only mounted smoke receives the worktree root and runs the real mount (self-wrapped in `unshare -Urm` when unprivileged), and a non-userns environment attempt reports the exact blocker through that self-wrap path rather than faking success; the writable mounted smoke step builds the same executable and invokes `mounted-smoke.sh` with the worktree root and `--writable`, printing `ok writable mounted smoke` after `ok mounted smoke` when it passes or `FAIL writable mounted smoke` plus the final failure line and nonzero exit when it fails; a failure in either mounted step makes the runner exit nonzero; `--deterministic-only` runs only the package build and three deterministic checks and explicitly reports both `skip mounted smoke (--deterministic-only)` and `skip writable mounted smoke (--deterministic-only)`; a failure in any executed step yields a nonzero exit status.
- **Why:** so one documented command exercises both deterministic contracts and the live mounted smoke, and explicit skip/failure modes never masquerade as a green mounted run.

### SMOKE7 — Writable mode mounts through `mountWritable` and reports `mode=writable` in READY

- **Actor:** a user/checker running `bash tests/device/mounted-smoke.sh --writable` (directly or through `bash tests/device/run.sh` default mode) on a Linux host with `/dev/fuse` and `fusermount3`.
- **Boundary:** the shell script's argument mode selection, the server invocation `MountedSmoke <mountpoint> <report-path> writable`, `Shim.mountWritable` (`rw,nosuid,nodev,fsname=...` helper handshake), the kernel `/dev/fuse` `INIT` negotiation reported by `Pump.Hooks.onNegotiated`, the `READY`/`BLOCKED` report lines and exit status, and the script's `unshare -Urm` self-wrap when unprivileged.
- **Given:** a fresh temporary mountpoint `$mnt`, a report path, the real `fusermount3` helper, the writable `Fuse.Mem` tree exposed by the server (writable root, `sub`, `hello.txt`, `answer.txt`, `write.txt`, `sub/nested.txt`); or an unknown script argument; or a host where the mount syscall/helper is refused.
- **When:** the script is invoked with `--writable`; it starts the server with the third argument `writable`, the server mounts through `Shim.mountWritable`, completes the kernel `INIT` exchange, and emits `READY`; the shell parses and validates every field. Separately, the script is invoked with an unknown argument; and on an unmountable host the mount attempt is made after the self-wrap path.
- **Then:** the `READY` line carries `pid=` equal to the server's numeric process id; `mountTool=` equal to `fusermount3`; `mountToolVersion=` a dotted-numeric version matching the installed `fusermount3` helper; `protocol=<major>.<minor>` with major `7` whose value equals the protocol version negotiated in the kernel `INIT` reply (`out.major`.`out.minor` recorded by `onNegotiated`), not a retyped constant; `mountpoint=` equal to the exact `$mnt` path; and `mode=writable`. The shell prints `mounted smoke: mode=writable mountTool=fusermount3 mountToolVersion=... protocol=... mountpoint=$mnt` after validating `READY`. In the preserved read-only invocation the `READY` line has no `mode=` field and the shell prints `mounted smoke: mountTool=...` without a mode field. An unknown argument exits `2` with `usage: mounted-smoke.sh [--writable]` on standard error and does not mount. On a host where mounting is refused, the server reports `BLOCKED phase=mount mountTool=fusermount3 mountpoint=$mnt detail=...` with the exact helper/syscall detail and exits nonzero without emitting `READY` or claiming mounted success; the script reports the failure nonzero and unmounts on cleanup.
- **Why:** so writable mode is a real `mountWritable` kernel mount with the negotiated protocol and an explicit writable mode report, while invalid and unmountable hosts fail honestly.

### SMOKE8 — Writable file create, overwrite, append, truncate, fsync, and close/flush preserve exact bytes and sizes

- **Actor:** a user/checker running client commands (`cat`, shell redirection, `truncate`, `dd`, `stat`) against the mounted writable `$mnt`.
- **Boundary:** the mounted `$mnt` filesystem served from the writable `Fuse.Mem` tree, the specific paths `write.txt`, `created.txt`, and `fsync.bin`, and the kernel request path for write-intent OPEN/CREATE/WRITE/SETATTR/FSYNC/FLUSH.
- **Given:** the live writable mounted server and expected fixture files created by the script; initial `write.txt` bytes `initial write content\n`.
- **When:** in order: read `write.txt`; create `$mnt/created.txt` with shell redirection `created via redirect\n`; overwrite `$mnt/write.txt` with truncating redirection `overwritten content\n`; append ` plus append\n` to `$mnt/write.txt`; run `truncate -s 4 "$mnt/write.txt"`; write 4096 zero bytes to `$mnt/fsync.bin` with `dd ... conv=fsync`; re-read each file with `cat` and stat the truncated and fsync files.
- **Then:** every command exits `0` and the script's explicit failure messages are not emitted. The initial `write.txt` captured bytes equal `initial write content\n` (`cmp`), and `created.txt` is absent from the mount before the create. After the create, `created.txt` captured bytes equal `created via redirect\n`. After overwrite, `write.txt` captured bytes equal exactly `overwritten content\n` (the previous longer content is not retained); after append, captured bytes equal exactly `overwritten content\n plus append\n`. After truncation, captured bytes equal exactly the four bytes `over` and `stat -c %s` reports `4`. After `dd ... conv=fsync`, `fsync.bin` captured bytes equal the 4096 zero-byte fixture and `stat -c %s` reports `4096`; the `dd` exit is `0`, so the close/flush and fsync request path completed. Each write is observed only through a subsequent independent `cat` read after the writing shell command closes its descriptor, so data is visible through the mounted kernel path and not merely buffered in the client.
- **Why:** so the mounted reference handler serves create, truncating overwrite, append, size truncation, and fsync/close with exact byte and size results through the real kernel path.

### SMOKE9 — Writable namespace mutations mkdir, rename, unlink, and rmdir produce exact presence, absence, and bytes

- **Actor:** a user/checker running `mkdir`, shell redirection, `mv`, `rm`, and `rmdir` against the mounted writable `$mnt`.
- **Boundary:** the mounted `$mnt` root directory and nested paths `newdir`, `newdir/move.txt`, and `newdir/moved.txt`, served by the writable `Fuse.Mem` directory entries and the CREATE/MKDIR/RENAME/UNLINK/RMDIR request path.
- **Given:** the live writable mounted server; writable root with mode `0o777`; expected fixture `move me\n`.
- **When:** `mkdir "$mnt/newdir"`; create `$mnt/newdir/move.txt` with `move me\n`; read `newdir/move.txt`; `mv "$mnt/newdir/move.txt" "$mnt/newdir/moved.txt"`; check source existence; read `newdir/moved.txt`; `rm "$mnt/newdir/moved.txt"`; check existence; `rmdir "$mnt/newdir"`; check existence.
- **Then:** every command exits `0` (the script's failure paths for `mkdir`, create, `mv`, `rm`, `rmdir`, and reads are not taken). `newdir` exists as a directory after `mkdir`; after create and before rename, `newdir/move.txt` captured bytes equal `move me\n`. After `mv`, `[ -e "$mnt/newdir/move.txt" ]` is false (source absent) and `newdir/moved.txt` captured bytes equal `move me\n` (the same content moved to the new name). After `rm`, `[ -e "$mnt/newdir/moved.txt" ]` is false (file absent); after `rmdir`, `[ -e "$mnt/newdir" ]` is false (directory absent).
- **Why:** so create/mkdir/rename/unlink/rmdir through the mounted kernel path change directory listings and file presence exactly, with no ghost entries or content loss.

### SMOKE10 — Concurrent writers produce exact per-file bytes and the final root listing contains exactly the surviving entries

- **Actor:** a user/checker starting eight simultaneous shell writers against the mounted writable `$mnt`, then listing it.
- **Boundary:** the mounted `$mnt` filesystem under concurrent CREATE/WRITE/RELEASE requests through the pump's per-request tasks and the shared `Fuse.Mem` state mutex; the final root directory listing.
- **Given:** the live writable mounted server after the file and namespace checks; expected per-writer fixtures `concurrent writer N\n` for `N = 1..8`.
- **When:** eight shell redirections write `printf 'concurrent writer %s\n' "$i" > "$mnt/conc.$i"` concurrently; the shell waits for all eight processes; re-reads each `conc.$i`; then lists `$mnt` with `LC_ALL=C ls -1 "$mnt" | LC_ALL=C sort`.
- **Then:** all eight writer processes exit `0`; each `conc.1` through `conc.8` captured bytes equal its own expected fixture `concurrent writer N\n` (`cmp`), with no interleaving or cross-writer content. The sorted final root listing equals exactly `answer.txt`, `conc.1`, `conc.2`, `conc.3`, `conc.4`, `conc.5`, `conc.6`, `conc.7`, `conc.8`, `created.txt`, `fsync.bin`, `hello.txt`, `sub`, `write.txt` (no missing entries, no extra entries, and the removed `newdir` is absent).
- **Why:** so concurrent writes through the mounted kernel path stay isolated per file and leave the exact expected namespace.

### SMOKE11 — Writable stop drains, reports DONE identity, unmounts cleanly, and leaves no residue

- **Actor:** a user/checker signaling the writable mounted server to stop and inspecting its shutdown report, mount table, and cleanup behavior.
- **Boundary:** SIGTERM delivered to the `READY` `pid`, `Shim.StopDescriptor`, `Device.runMounted` drain/close/one-shot `Shim.unmount`, the `DONE` report line, server exit status, `/proc/self/mountinfo`, the shell cleanup trap, and the temporary directory.
- **Given:** a live writable mounted server that emitted `READY` with `mode=writable`, `mountTool=fusermount3`, `protocol=<major>.<minor>`, and `mountpoint=$mnt`; the shell's cleanup trap armed on every exit path.
- **When:** the shell sends SIGTERM to the `READY` `pid`, waits for the server process, and reads the report file and `/proc/self/mountinfo`; the shell then exits on its normal path and its cleanup trap runs; cleanup on failure/interrupt paths force-unmounts any still-mounted `$mnt` and removes the temporary directory.
- **Then:** the server exits with status `0`; its `DONE` line carries `status=ok`, `cleanUnmount=ok`, `mountTool=fusermount3` equal to `READY`, `protocol` equal to the `READY` `protocol`, `mountToolVersion` equal to `READY`, and `mountpoint=$mnt`. The mountpoint path `$mnt` is no longer listed in `/proc/self/mountinfo` after the server exits; the script does not emit `FAIL` and exits `0`. On the writable success path the shell prints `ok mounted writable smoke: mountTool=fusermount3 mountToolVersion=... protocol=... cleanUnmount=ok`; the preserved read-only path prints `ok mounted smoke: ... cleanUnmount=ok` without the writable word. On every script exit path the cleanup trap sends SIGTERM to any live server child, force-unmounts `$mnt` if it is still listed, and removes the temporary directory `$tmp`.
- **Why:** so writable mode has the same clean drain, one-shot unmount, protocol/tool identity continuity, and residue-free shell lifecycle as the read-only smoke.
