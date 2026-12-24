import WritableProjection.Types
import WritableProjection.Locks
import WritableProjection.Files
import WritableProjection.Service

/-!
# `WritableProjection`

A self-contained consumer example that composes the public pure `Fuse` provider, in-memory
reference filesystem, and projection types with LeanIn's blocking pool, runtime, task, and sync
primitives.

It provides a user-scoped writable projection with a persistent per-user local cache and an
injected remote-storage write-through:
download-on-miss through the blocking pool, write-intent promotion of a backing entry to a
writable virtual shadow entry (preserving its `symlinkTarget`, `xattrs`, and `linkGroup`),
deterministic `.metadata.json` virtual files with per-open snapshot pinning and a `STATX`
metadata-target flow, fresh per-open authorization evaluated through `Fuse.Mem.openPath` and
`Fuse.Mem.handleRequest`,
a changing permission policy, explicit and model-driven cache invalidation, content-only
write-through reconciliation of changed provider entries to the injected `RemoteStorage` and
persistent cache files, and typed error paths. The extended operation surface — symlink and
readlink, hard links, `MKNOD`, per-node xattrs, `FALLOCATE`, `COPY_FILE_RANGE`, `FSYNCDIR`,
`READDIRPLUS`, `LSEEK`, and `STATX` — composes over the public `Fuse.Provider`, `Fuse.Mem`, and
`Fuse.Projection` primitives: content-bearing changes are written through once per changed path,
while metadata-only changes skip byte writes, and read-side operations never load metadata sources
or write through. Missing library primitives are recorded as library gaps in the example README.

`WritableProjection.Service` composes directly and asynchronously: callers await
`Service.handleRequestAsync : Service → Fuse.Request → LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply)`
on their own LeanIn carriers, and `Service.close` shuts down the service's blocking pool
idempotently. The example defines no separate executor or carrier set; blocking file work runs on
the service's own `BlockingPool`.

The `Fuse/` library, `packages/`, `tests/example/`, and `examples/cached-projection/` are unchanged
by this example; it adds no cache, download, metadata, permission, extended-operation, or
write-through backend API to the library.
-/
