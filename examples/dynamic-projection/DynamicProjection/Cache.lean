import DynamicProjection.Types

/-!
# `DynamicProjection.Cache`

Deterministic content-cache keys and atomic cache-file I/O under a configured cache root. A cache
key names a user scope, a storage path, and a content version; its encoding includes the scope's
`(uid, gid)`, the percent-encoded path components, and the version, so no two distinct keys can
collide.

Writes create parent directories, write to a deterministic temporary file `<final>.~tmp` in the
same directory, atomically rename it over the final path, and remove the temporary file when the
write or rename fails. Reads and removals ignore missing files; genuine I/O failures propagate.
No clock or network is consulted.
-/

namespace DynamicProjection

open Fuse
open Fuse.Provider

/-- A content-cache key: the user scope, storage path, and content version. -/
structure CacheKey where
  scope : UserScope
  path : Provider.Path
  version : UInt64
  deriving Repr, BEq, Inhabited

namespace CacheKey

/-- Encode a key into the cache-root-relative path string
`users/<uid>/<gid>/content/<encoded...>/<leaf>~v<version>`, or `none` for a non-normal or root
path. -/
def encode (key : CacheKey) : Option String :=
  match contentCacheParts? key.path key.version with
  | none => none
  | some parts =>
    some (String.intercalate "/"
      (["users", toString key.scope.uid, toString key.scope.gid] ++ parts))

end CacheKey

namespace Cache

/-- The cache file path for `key`, if the key's path has a cache file. -/
def path? (config : Config) (key : CacheKey) : Option System.FilePath :=
  contentCachePath? config key.scope key.path key.version

private def symlinkMetadataMaybe (path : System.FilePath) :
    IO (Option IO.FS.Metadata) := do
  try
    pure (some (← System.FilePath.symlinkMetadata path))
  catch error =>
    match error with
    | .noFileOrDirectory .. => pure none
    | error => throw error

/-- Atomically write `bytes` to `path`: create parent directories, write `<path>.~tmp`, rename it
over `path`, and remove the temporary file on failure. -/
def atomicWriteFile (path : System.FilePath) (bytes : ByteArray) : IO Unit := do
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

/-- Whether a regular file exists at `path`. A directory or symbolic link is not a cache file
and reports `false`; other metadata failures propagate. -/
def fileExists? (path : System.FilePath) : IO Bool := do
  match ← symlinkMetadataMaybe path with
  | none => pure false
  | some metadata => pure (metadata.type == .file)

/-- The bytes of the regular file at `path`, or `none` when absent. -/
def readFile? (path : System.FilePath) : IO (Option ByteArray) := do
  match ← symlinkMetadataMaybe path with
  | none => pure none
  | some metadata =>
    if metadata.type == .file then
      .some <$> IO.FS.readBinFile path
    else
      pure none

/-- The size of the regular file at `path`, or `none` when absent. -/
def fileSize? (path : System.FilePath) : IO (Option UInt64) := do
  match ← symlinkMetadataMaybe path with
  | none => pure none
  | some metadata =>
    if metadata.type == .file then pure (some metadata.byteSize) else pure none

/-- Remove the regular file at `path` if present; a missing path or non-file is left untouched. -/
def removeFile (path : System.FilePath) : IO Unit := do
  match ← symlinkMetadataMaybe path with
  | none => pure ()
  | some metadata =>
    if metadata.type == .file then
      try
        IO.FS.removeFile path
      catch error =>
        match error with
        | .noFileOrDirectory .. => pure ()
        | error => throw error
    else
      pure ()

/-- Atomically write `bytes` to the cache file for `key`, returning the written path or `none`
when the key's path has no cache file. -/
def write (config : Config) (key : CacheKey) (bytes : ByteArray) :
    IO (Option System.FilePath) := do
  match path? config key with
  | none => pure none
  | some file =>
    atomicWriteFile file bytes
    pure (some file)

/-- Read the cache file for `key`, if the key has one and the file is present. -/
def read? (config : Config) (key : CacheKey) : IO (Option ByteArray) := do
  match path? config key with
  | none => pure none
  | some file => readFile? file

/-- The cache file size for `key`, if present. -/
def size? (config : Config) (key : CacheKey) : IO (Option UInt64) := do
  match path? config key with
  | none => pure none
  | some file => fileSize? file

/-- Remove the cache file for `key` if present. -/
def remove (config : Config) (key : CacheKey) : IO Unit := do
  match path? config key with
  | none => pure ()
  | some file => removeFile file

end Cache

end DynamicProjection
