import WritableProjection.Types
import LeanIn.Task.Sync

/-!
# `WritableProjection.Locks`

Asynchronous locks used by the writable-projection service. All waiting uses LeanIn
`Task.Sync.Mutex` and `Task.Async`; no carrier thread blocks on a lock and no library lock is held
across an await.

`KeyedLocks` maps a `(UserScope, storagePath)` key to a `Task.Sync.Mutex` created under a short
`Std.Mutex` section. `KeyedLocks.withLock` acquires asynchronously, runs the action, and releases
the mutex on every settlement path through `Task.Async.push` and `Task.Sync.Mutex.unlock`.

`CacheAdmin` pairs the single cache administration mutex with a generation counter. Persistent
cache checks, writes, deletions, and the persistent-file deletions of model-driven invalidation run
under the administration mutex, and every invalidation bumps the generation so an in-flight
download or metadata load can detect that its result was invalidated before it is written or
marked cached.
-/

namespace WritableProjection

open Fuse
open Fuse.Provider

/-- Run an error-carrying asynchronous action while holding a LeanIn async mutex. The mutex is
released on ordinary completion, cancellation, and failure. -/
def withTaskLock {α : Type} (mutex : LeanIn.Task.Sync.Mutex)
    (action : LeanIn.Task.Async (Except Fuse.Errno α)) :
    LeanIn.Task.Async (Except Fuse.Errno α) := do
  let _ ← LeanIn.Task.Sync.Mutex.lock mutex
  LeanIn.Task.Async.«finally» action (do
    let push ← LeanIn.Task.Async.push
    LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Mutex.unlock mutex push))

/-- The key identifying one cached storage path for one user scope. -/
abbrev LockKey := Provider.UserScope × Provider.Path

/-- A table of asynchronous mutexes keyed by `(UserScope, storagePath)`. -/
structure KeyedLocks where
  private table : Std.Mutex (List (LockKey × LeanIn.Task.Sync.Mutex))

namespace KeyedLocks

/-- Create an empty keyed lock table. -/
def new : IO KeyedLocks := do
  pure ⟨← Std.Mutex.new []⟩

/-- Return the mutex for a key, creating it under a short `Std.Mutex` section when absent. -/
def mutexFor (locks : KeyedLocks) (key : LockKey) : IO LeanIn.Task.Sync.Mutex := do
  locks.table.atomically do
    let entries ← get
    match entries.find? (fun entry => entry.1 == key) with
    | some entry => pure entry.2
    | none =>
      let mutex ← LeanIn.Task.Sync.Mutex.new
      set ((key, mutex) :: entries)
      pure mutex

/-- Run an action under the async mutex for `key`, releasing it on every settlement path. -/
def withLock {α : Type} (locks : KeyedLocks) (key : LockKey)
    (action : LeanIn.Task.Async (Except Fuse.Errno α)) :
    LeanIn.Task.Async (Except Fuse.Errno α) := do
  let mutex ← LeanIn.Task.Async.ofIO (locks.mutexFor key)
  withTaskLock mutex action

end KeyedLocks

/-- The cache administration mutex and its generation counter. -/
structure CacheAdmin where
  private lock : LeanIn.Task.Sync.Mutex
  private generationCell : Std.Mutex Nat

namespace CacheAdmin

/-- Create the administration lock with generation zero. -/
def new : IO CacheAdmin := do
  pure ⟨← LeanIn.Task.Sync.Mutex.new, ← Std.Mutex.new 0⟩

/-- Run a persistent cache check, write, deletion, or model-driven invalidation under the
administration mutex. -/
def withLock {α : Type} (admin : CacheAdmin)
    (action : LeanIn.Task.Async (Except Fuse.Errno α)) :
    LeanIn.Task.Async (Except Fuse.Errno α) :=
  withTaskLock admin.lock action

/-- Read the current cache generation. -/
def current (admin : CacheAdmin) : IO Nat :=
  admin.generationCell.atomically do
    pure (← get)

/-- Increment the cache generation and return the new value. Callers hold `admin.withLock` so the
bump is serialized with every persistent cache check and write. -/
def bump (admin : CacheAdmin) : IO Nat :=
  admin.generationCell.atomically do
    let next := (← get) + 1
    set next
    pure next

end CacheAdmin

end WritableProjection
