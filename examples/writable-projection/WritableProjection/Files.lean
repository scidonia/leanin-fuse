import WritableProjection.Types
import LeanIn.Runtime.Blocking

/-!
# `WritableProjection.Files`

Persistent cache file operations. Every blocking filesystem action — directory creation, temporary
write, atomic rename, existence and size check, byte read, deletion, tree deletion, and cache-path
move for rename write-through — is submitted through `LeanIn.Runtime.spawnBlockingE` on the
service's `BlockingPool`, so no blocking file call runs on a carrier step. An outer `IO.Error` from
the blocking job maps to `EIO`.

Writes create parent directories and write to a temporary file `<final>.~tmp` in the same directory
(the `~` byte is never produced by storage-path component encoding, so the temporary name cannot
collide with any final cache file name, and it is deterministic for a key under its keyed lock),
atomically rename it over the final path, and remove the temporary file when writing or renaming
fails.

File checks use `symlinkMetadata` and accept only regular files: a missing file is absent, while a
directory or symbolic link at a cache file path is an I/O error rather than a followed target.
Deletion never follows symbolic links and leaves structural directories in place when deleting a
single cache file path; directory-tree deletion removes only the tree rooted at the named path.
-/

namespace WritableProjection

open Fuse
open Fuse.Provider

namespace Files

private def liftBlocking {α : Type} (pool : LeanIn.Runtime.BlockingPool)
    (hooks : LeanIn.Runtime.Hooks) (act : IO α) :
    LeanIn.Task.Async (Except Fuse.Errno α) := do
  let result ← LeanIn.Runtime.spawnBlockingE pool hooks act
  match result with
  | .ok value => pure (.ok value)
  | .error error => pure (.error (mapIOError error))

private def symlinkMetadataMaybe (path : System.FilePath) :
    IO (Option IO.FS.Metadata) := do
  try
    pure (some (← System.FilePath.symlinkMetadata path))
  catch error =>
    match error with
    | .noFileOrDirectory .. => pure none
    | error => throw error

private def atomicWriteIO (path : System.FilePath) (bytes : ByteArray) : IO Unit := do
  match path.parent with
  | some dir => IO.FS.createDirAll dir
  | none => pure ()
  let temp : System.FilePath := System.FilePath.mk (path.toString ++ ".~tmp")
  try
    IO.FS.writeBinFile temp bytes
    IO.FS.rename temp path
  catch error =>
    try
      IO.FS.removeFile temp
    catch _ => pure ()
    throw error

private def regularFileSizeIO (path : System.FilePath) : IO (Option UInt64) := do
  match ← symlinkMetadataMaybe path with
  | none => pure none
  | some metadata =>
    if metadata.type == .file then
      pure (some metadata.byteSize)
    else
      throw (IO.userError s!"cache path is not a regular file: {path}")

private def readFileBytesIO (path : System.FilePath) : IO (Option ByteArray) := do
  match ← symlinkMetadataMaybe path with
  | none => pure none
  | some metadata =>
    if metadata.type == .file then
      try
        pure (some (← IO.FS.readBinFile path))
      catch error =>
        match error with
        | .noFileOrDirectory .. => pure none
        | error => throw error
    else
      throw (IO.userError s!"cache path is not a regular file: {path}")

private def removeCacheFileIO (path : System.FilePath) : IO Unit := do
  match ← symlinkMetadataMaybe path with
  | none => pure ()
  | some metadata =>
    if metadata.type == .dir then
      pure ()
    else
      try
        IO.FS.removeFile path
      catch error =>
        match error with
        | .noFileOrDirectory .. => pure ()
        | error => throw error

private partial def removeTreeIO (path : System.FilePath) : IO Unit := do
  match ← symlinkMetadataMaybe path with
  | none => pure ()
  | some metadata =>
    if metadata.type == .dir then
      let entries ←
        try
          System.FilePath.readDir path
        catch error =>
          match error with
          | .noFileOrDirectory .. => pure #[]
          | error => throw error
      for entry in entries do
        removeTreeIO entry.path
      try
        IO.FS.removeDir path
      catch error =>
        match error with
        | .noFileOrDirectory .. => pure ()
        | error => throw error
    else
      try
        IO.FS.removeFile path
      catch error =>
        match error with
        | .noFileOrDirectory .. => pure ()
        | error => throw error

private def moveCachePathIO (oldPath newPath : System.FilePath) : IO Unit := do
  if oldPath == newPath then
    pure ()
  else
    match ← symlinkMetadataMaybe oldPath with
    | none =>
      removeTreeIO newPath
    | some _ =>
      match newPath.parent with
      | some dir => IO.FS.createDirAll dir
      | none => pure ()
      removeTreeIO newPath
      IO.FS.rename oldPath newPath

private def forEachScopeDirIO (config : Config) (action : System.FilePath → IO Unit) :
    IO Unit := do
  let usersDir := config.usersDir
  match ← symlinkMetadataMaybe usersDir with
  | none => pure ()
  | some metadata =>
    if metadata.type != .dir then
      throw (IO.userError s!"cache users path is not a directory: {usersDir}")
    else
      let userEntries ← System.FilePath.readDir usersDir
      for userEntry in userEntries do
        match ← symlinkMetadataMaybe userEntry.path with
        | some userMetadata =>
          if userMetadata.type == .dir then
            let gidEntries ← System.FilePath.readDir userEntry.path
            for gidEntry in gidEntries do
              match ← symlinkMetadataMaybe gidEntry.path with
              | some gidMetadata =>
                if gidMetadata.type == .dir then
                  action gidEntry.path
              | none => pure ()
        | none => pure ()

private def removeCacheFileAcrossScopesIO (config : Config) (path : Provider.Path) :
    IO Unit := do
  match encodeStoragePath? path with
  | none => pure ()
  | some components =>
    forEachScopeDirIO config fun scopePath =>
      let filePath :=
        components.foldl
          (fun dir component => System.FilePath.join dir (System.FilePath.mk component))
          scopePath
      removeCacheFileIO filePath

/-- Atomically write `bytes` to `path` through the blocking pool. Creates parent directories,
writes `<path>.~tmp`, renames it over `path`, and removes the temporary file on failure. -/
def atomicWrite (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (path : System.FilePath) (bytes : ByteArray) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  liftBlocking pool hooks (atomicWriteIO path bytes)

/-- The size of the regular file at `path`, or `none` when it is absent. A non-regular file or
blocking I/O failure is `.error .io`. -/
def regularFileSize? (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (path : System.FilePath) :
    LeanIn.Task.Async (Except Fuse.Errno (Option UInt64)) :=
  liftBlocking pool hooks (regularFileSizeIO path)

/-- The bytes of the regular file at `path`, or `none` when it is absent. A non-regular file or
blocking I/O failure is `.error .io`. -/
def readFileBytes? (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (path : System.FilePath) :
    LeanIn.Task.Async (Except Fuse.Errno (Option ByteArray)) :=
  liftBlocking pool hooks (readFileBytesIO path)

/-- Remove the cache file at `path` if it exists. A missing path and a directory at `path` (a
structural directory of the path layout) are left untouched; other blocking failures map to
`.error .io`. -/
def removeCacheFile (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (path : System.FilePath) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  liftBlocking pool hooks (removeCacheFileIO path)

/-- Remove the cache file for `path` in `scope`, if the path has a cache file. -/
def removeCacheFileForScope (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (config : Config) (scope : Provider.UserScope) (path : Provider.Path) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  match cachePath? config scope path with
  | none => pure (.ok ())
  | some file => removeCacheFile pool hooks file

/-- Remove the persistent cache tree rooted at the cache path for a directory `path` in `scope`,
leaving other paths untouched. Used by rename and rmdir reconciliation. -/
def removeCacheTreeForScope (pool : LeanIn.Runtime.BlockingPool)
    (hooks : LeanIn.Runtime.Hooks) (config : Config) (scope : Provider.UserScope)
    (path : Provider.Path) : LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  match cachePath? config scope path with
  | none => pure (.ok ())
  | some file => liftBlocking pool hooks (removeTreeIO file)

/-- Move the cache file or tree for `oldPath` to the cache path for `newPath` in `scope`, removing
any existing destination first and leaving the old path absent. If the old path has no cache
entry, any stale destination cache path for `newPath` is removed. -/
def moveCacheFileForScope (pool : LeanIn.Runtime.BlockingPool)
    (hooks : LeanIn.Runtime.Hooks) (config : Config) (scope : Provider.UserScope)
    (oldPath newPath : Provider.Path) : LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  match cachePath? config scope oldPath, cachePath? config scope newPath with
  | none, none => pure (.ok ())
  | none, some dest => liftBlocking pool hooks (removeTreeIO dest)
  | some _src, none => pure (.ok ())
  | some src, some dest => liftBlocking pool hooks (moveCachePathIO src dest)

/-- Remove the cache file for `path` in every existing user scope. Nothing is removed when `path`
has no cache file path; user and scope directories are never created. -/
def removeCacheFileAcrossScopes (pool : LeanIn.Runtime.BlockingPool)
    (hooks : LeanIn.Runtime.Hooks) (config : Config) (path : Provider.Path) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  liftBlocking pool hooks (removeCacheFileAcrossScopesIO config path)

/-- Remove one user scope's entire cache tree, leaving other scopes untouched. -/
def removeScopeTree (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (config : Config) (scope : Provider.UserScope) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  liftBlocking pool hooks (removeTreeIO (scopeDir config scope))

/-- Remove every user scope's cache tree under the cache root's `users` directory, leaving the
rest of the cache root untouched. -/
def removeAllScopeTrees (pool : LeanIn.Runtime.BlockingPool)
    (hooks : LeanIn.Runtime.Hooks) (config : Config) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  liftBlocking pool hooks (removeTreeIO config.usersDir)

end Files

end WritableProjection
