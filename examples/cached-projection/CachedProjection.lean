import CachedProjection.Types
import CachedProjection.Locks
import CachedProjection.Files
import CachedProjection.Service
import CachedProjection.Bridge

/-!
# `CachedProjection`

A self-contained consumer example that composes the public pure `Fuse` provider, in-memory
reference filesystem, and projection types with LeanIn's blocking pool, runtime, task, and sync
primitives.

It provides a user-scoped, read-only projection with a persistent per-user local cache:
download-on-miss through the blocking pool, deterministic `.metadata.json` virtual files with
per-open snapshot pinning, fresh per-open authorization evaluated through `Fuse.Mem.openPath`, a
changing permission policy, explicit and model-driven cache invalidation, and read-only refusal of
write-intent opens before any resolution, metadata load, cache read, or fetch.

`CachedProjection.Bridge` wraps a `Service` in a LeanIn task executor with started carriers and
exposes `Bridge.handle : Fuse.Request → IO (Except Fuse.Errno Fuse.Reply)`, the shape a mounted
pump handler wraps, submitting each request through `Runtime.Handle.submit` with a fresh
per-submission stop task and `Bridge.close` stopping and joining the carriers idempotently.
-/
