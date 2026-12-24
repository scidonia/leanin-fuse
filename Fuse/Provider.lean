import Fuse.Projection

open Fuse.Projection

/-!
# `Fuse.Provider`

The pure projection provider model. Logical paths are lists of path components: prefix remap
rules rewrite a logical path to a storage path, entries are resolved with shadow precedence over
base entries, and each user scope keeps its own metadata for a storage directory. A directory's
metadata is rendered deterministically into the synthetic virtual file `.metadata.json`, which
takes precedence over a stored entry of the same name at the directory. Entries and resolved
targets carry an explicit `writable` designation (off by default); resolution propagates it from
the stored entry, and the synthetic `.metadata.json` target is always non-writable.

Resolution reports the target node kind, attributes, effective open policy, and writable flag
together with the cache-miss action the caller must satisfy: fetching a backing file, generating
a directory's metadata, or nothing when a matching cache entry is already present. Setup and
removal operations maintain the entry, remap, metadata, policy, and cache lists and drop the
cache entries they invalidate. Public effective-entry and mutation helpers observe and update
state at exact storage paths: `findEntry?` reads the effective entry with shadow-over-base
precedence; `updateEntry` replaces the effective entry, preferring the shadow list when it holds
one, and invalidates that path's cache across every scope; `createEntry` adds or replaces a base
entry and invalidates caches at or under that path; `removeEntry` removes the exact path from
both base and shadow lists and invalidates that path's cache; `removeSubtree` removes entries and
metadata at or below a path and invalidates caches under it; `movePath` rewrites entry and
metadata paths under an old prefix to a new prefix and invalidates caches at or under either
prefix.

The module is pure: it imports only `Fuse.Projection`, performs no `IO`, reads no clock, and
touches no backend, device, or mount.
-/

namespace Fuse

namespace Provider

/-- A logical path as a list of path components; the root path is the empty list. -/
abbrev Path := List String

namespace Path

/-- A path is normal when every component is non-empty and is neither `.` nor `..`. The root
path is normal. -/
def isNormal (p : Path) : Bool :=
  p.all (fun component => component != "" && component != "." && component != "..")

/-- Component-wise prefix: `pre` is a prefix of `path` when every component of `pre` matches
the corresponding leading component of `path`. An empty `pre` is a prefix of every path. -/
def isPrefix (pre path : Path) : Bool :=
  match pre, path with
  | [], _ => true
  | _ :: _, [] => false
  | a :: preRest, b :: pathRest => a == b && isPrefix preRest pathRest

end Path

/-- The caller's user scope, read from a request header. User-scoped metadata and the synthetic
`.metadata.json` virtual file are keyed and owned by this scope. -/
structure UserScope where
  uid : UInt32
  gid : UInt32
  deriving Repr, BEq, Inhabited

/-- Project a request header's user identity into a `UserScope`. -/
def UserScope.ofHeader (h : Fuse.InHeader) : UserScope :=
  { uid := h.uid, gid := h.gid }

/-- The name of the synthetic per-directory metadata virtual file. -/
def metadataFileName : String := ".metadata.json"

/-- Versioned metadata entries for one user scope and storage directory. -/
structure Metadata where
  version : UInt64
  entries : List (String × String)
  deriving Repr, BEq, Inhabited

private def insertJsonEntry (entry : String × String) :
    List (String × String) → List (String × String)
  | [] => [entry]
  | existing :: rest =>
    match String.compare entry.1 existing.1 with
    | .lt => entry :: existing :: rest
    | _ => existing :: insertJsonEntry entry rest

private def sortJsonEntries (entries : List (String × String)) :
    List (String × String) :=
  entries.foldl (fun acc entry => insertJsonEntry entry acc) []

private def escapeJson (s : String) : String :=
  String.ofList (s.toList.flatMap fun c =>
    if c == '\\' then ['\\', '\\']
    else if c == '"' then ['\\', '"']
    else [c])

/-- Render metadata as compact UTF-8 JSON of the form
`{"version":<decimal>,"entries":[["<key>","<value>"],...]}`. Entries are sorted ascending by
key (`String.compare`), and backslashes and double quotes are escaped in keys and values. Equal
metadata values always render to byte-identical arrays. -/
def Metadata.renderJson (m : Metadata) : ByteArray :=
  let sorted := sortJsonEntries m.entries
  let renderedEntries := String.intercalate "," (sorted.map fun pair =>
    "[\"" ++ escapeJson pair.1 ++ "\",\"" ++ escapeJson pair.2 ++ "\"]")
  let rendered :=
    "{\"version\":" ++ toString m.version ++
    ",\"entries\":[" ++ renderedEntries ++ "]}"
  rendered.toUTF8

/-- Metadata bound to a user scope and a storage directory path. -/
structure MetadataRecord where
  scope : UserScope
  path : Path
  metadata : Metadata
  deriving Repr, BEq, Inhabited

/-- A prefix remap rule: a logical path component-wise beginning with `source` rewrites to
`target` followed by the remaining components. -/
structure RemapRule where
  source : Path
  target : Path
  deriving Repr, BEq, Inhabited

/-- Apply the first rule whose `source` is a component-wise prefix of `path`, yielding
`target ++ remaining`. Rules are never chained; a path matching no rule is returned
unchanged. -/
def applyRemap (rules : List RemapRule) (path : Path) : Path :=
  match rules with
  | [] => path
  | rule :: rest =>
    if Path.isPrefix rule.source path then
      rule.target ++ path.drop rule.source.length
    else
      applyRemap rest path

/-- A stored entry at a storage path: its kind, attributes, default open policy, and opt-in
writability (default off; only writable entries accept write-intent opens or content mutation). -/
structure Entry where
  path : Path
  kind : NodeKind
  attr : NodeAttr
  openPolicy : OpenPolicy := .mode
  writable : Bool := false
  deriving Repr, BEq, Inhabited

/-- A per-path open-policy override, keyed by exact storage path. -/
structure PolicyRecord where
  path : Path
  policy : OpenPolicy
  deriving Repr, BEq, Inhabited

/-- A cache entry for one user scope and storage path, carrying the version the caller cached
when a version applies. -/
structure CacheEntry where
  scope : UserScope
  path : Path
  version : UInt64
  deriving Repr, BEq, Inhabited

/-- The action a caller must take for a resolved target when its content is not cached. -/
inductive CacheMissAction where
  | none
  | fetchBacking (path : Path) (backingId : Int32) (size : UInt64)
  | generateMetadata (scope : UserScope) (dir : Path)
  deriving Repr, BEq, Inhabited

/-- A resolved target: node kind, attributes, effective open policy, and writability propagated
from the stored entry (always false for the synthetic `.metadata.json` target). -/
structure ResolvedTarget where
  kind : NodeKind
  attr : NodeAttr
  openPolicy : OpenPolicy
  writable : Bool := false
  deriving Repr, BEq, Inhabited

/-- The outcome of resolving a logical path for a user scope. -/
inductive Resolution where
  | found (target : ResolvedTarget) (miss : CacheMissAction)
  | pending (miss : CacheMissAction)
  | notFound
  deriving Repr, BEq, Inhabited

/-- The kind reported for a directory listing entry. -/
inductive EntryKind where
  | directory
  | backing
  | virtual
  deriving Repr, BEq, Inhabited

/-- One directory listing entry: its child name and kind. -/
structure DirEntry where
  name : String
  kind : EntryKind
  deriving Repr, BEq, Inhabited

/-- Pure provider state: base and shadow entries, remap rules, user-scoped metadata, policy
overrides, and cache entries. -/
structure State where
  baseEntries : List Entry := []
  shadowEntries : List Entry := []
  remaps : List RemapRule := []
  metadata : List MetadataRecord := []
  policies : List PolicyRecord := []
  cache : List CacheEntry := []
  deriving Repr, BEq, Inhabited

private def isDirectoryKind : NodeKind → Bool
  | .directory => true
  | _ => false

private def findStoredEntry (state : State) (storagePath : Path) : Option Entry :=
  match state.shadowEntries.find? (fun entry => entry.path == storagePath) with
  | some entry => some entry
  | none => state.baseEntries.find? (fun entry => entry.path == storagePath)

private def findMetadata? (state : State) (scope : UserScope) (dir : Path) :
    Option Metadata :=
  match state.metadata.find? (fun record => record.scope == scope && record.path == dir) with
  | some record => some record.metadata
  | none => none

private def findPolicy? (state : State) (storagePath : Path) : Option OpenPolicy :=
  match state.policies.find? (fun record => record.path == storagePath) with
  | some record => some record.policy
  | none => none

private def findCache? (state : State) (scope : UserScope) (storagePath : Path) :
    Option CacheEntry :=
  state.cache.find? (fun entry => entry.scope == scope && entry.path == storagePath)

private def metadataParent? (storagePath : Path) : Option Path :=
  match storagePath.reverse with
  | [] => none
  | name :: revRest =>
    if name == metadataFileName then
      some revRest.reverse
    else
      none

private def resolveStored (state : State) (scope : UserScope)
    (storagePath : Path) : Resolution :=
  match findStoredEntry state storagePath with
  | none => .notFound
  | some entry =>
    let effectivePolicy :=
      match findPolicy? state storagePath with
      | some policy => policy
      | none => entry.openPolicy
    let target : ResolvedTarget :=
      { kind := entry.kind
        attr := entry.attr
        openPolicy := effectivePolicy
        writable := entry.writable }
    let miss : CacheMissAction :=
      match entry.kind with
      | .backing backingId =>
        match findCache? state scope storagePath with
        | some _ => .none
        | none => .fetchBacking storagePath backingId entry.attr.size
      | .directory => .none
      | .virtual _ => .none
    .found target miss

/-- Resolve a logical path for a user scope. Non-normal paths resolve to `.notFound`. A
remapped storage path in a directory whose synthetic `.metadata.json` applies resolves to the
synthetic virtual file when metadata exists (`.pending (.generateMetadata ...)` when absent),
shadowing any stored entry of that name. Otherwise the shadow entry list is searched before the
base entry list, and the effective open policy is the policy record for the exact storage path
if present, else the entry's own policy. -/
def resolve (state : State) (scope : UserScope) (path : Path) : Resolution :=
  if !Path.isNormal path then
    .notFound
  else
    let storagePath := applyRemap state.remaps path
    match metadataParent? storagePath with
    | some parent =>
      match findStoredEntry state parent with
      | some parentEntry =>
        if isDirectoryKind parentEntry.kind then
          match findMetadata? state scope parent with
          | none => .pending (.generateMetadata scope parent)
          | some metadata =>
            let content : VirtualContent :=
              { version := metadata.version, data := Metadata.renderJson metadata }
            let attr : NodeAttr :=
              { ino := 0
                size := content.size
                mode := 0x124
                nlink := 1
                uid := scope.uid
                gid := scope.gid
                mtime := metadata.version
                mtimeNsec := 0 }
            let effectivePolicy :=
              match findPolicy? state storagePath with
              | some policy => policy
              | none => .mode
            let miss : CacheMissAction :=
              match findCache? state scope storagePath with
              | some cached =>
                if cached.version == metadata.version then
                  .none
                else
                  .generateMetadata scope parent
              | none => .generateMetadata scope parent
            let target : ResolvedTarget :=
              { kind := .virtual content
                attr := attr
                openPolicy := effectivePolicy
                writable := false }
            .found target miss
        else
          resolveStored state scope storagePath
      | none => resolveStored state scope storagePath
    | none => resolveStored state scope storagePath

private def entryKindOf : NodeKind → EntryKind
  | .directory => .directory
  | .backing _ => .backing
  | .virtual _ => .virtual

private def directChildName? (storageDir : Path) (entryPath : Path) : Option String :=
  if Path.isPrefix storageDir entryPath then
    match entryPath.drop storageDir.length with
    | [name] => some name
    | _ => none
  else
    none

private def collectChildren (storageDir : Path) (entries : List Entry)
    (acc : List DirEntry) : List DirEntry :=
  match entries with
  | [] => acc
  | entry :: rest =>
    match directChildName? storageDir entry.path with
    | some name =>
      if acc.any (fun child => child.name == name) then
        collectChildren storageDir rest acc
      else
        collectChildren storageDir rest
          (acc ++ [{ name := name, kind := entryKindOf entry.kind }])
    | none => collectChildren storageDir rest acc

private def insertDirEntry (entry : DirEntry) (entries : List DirEntry) : List DirEntry :=
  match entries with
  | [] => [entry]
  | existing :: rest =>
    match String.compare entry.name existing.name with
    | .gt => existing :: insertDirEntry entry rest
    | _ => entry :: existing :: rest

private def sortDirEntries (entries : List DirEntry) : List DirEntry :=
  entries.foldl (fun acc entry => insertDirEntry entry acc) []

/-- List the direct children of a logical directory path. A non-normal path is `.error .noent`;
a missing remapped storage directory is `.error .noent` and a non-directory is
`.error .notdir`. Children are the union of shadow and base entries directly under the storage
directory with shadow winning for the same child name, plus the synthetic `.metadata.json`
virtual entry (shadowing any stored child of that name), sorted ascending by name
(`String.compare`). -/
def list (state : State) (logicalDir : Path) : Except Errno (List DirEntry) :=
  if !Path.isNormal logicalDir then
    .error .noent
  else
    let storageDir := applyRemap state.remaps logicalDir
    match findStoredEntry state storageDir with
    | none => .error .noent
    | some dirEntry =>
      if !isDirectoryKind dirEntry.kind then
        .error .notdir
      else
        let shadowChildren := collectChildren storageDir state.shadowEntries []
        let allChildren := collectChildren storageDir state.baseEntries shadowChildren
        let withoutMetadata := allChildren.filter (fun child => child.name != metadataFileName)
        let entries :=
          withoutMetadata ++ [{ name := metadataFileName, kind := EntryKind.virtual }]
        .ok (sortDirEntries entries)

/-- Observe the effective stored entry at an exact storage path, with shadow entries taking
precedence over base entries. -/
def findEntry? (state : State) (storagePath : Path) : Option Entry :=
  findStoredEntry state storagePath

private def replaceEntryAt (path : Path) (entry : Entry) : List Entry → List Entry
  | [] => []
  | existing :: rest =>
    if existing.path == path then entry :: rest else existing :: replaceEntryAt path entry rest

/-- Replace the effective stored entry at `entry.path` in place, preferring the shadow list when
it holds an entry there and the base list otherwise, and drop all cache entries at that path
across every scope. -/
def updateEntry (state : State) (entry : Entry) : State :=
  let path := entry.path
  let hasShadow := state.shadowEntries.any (fun existing => existing.path == path)
  let shadowEntries :=
    if hasShadow then replaceEntryAt path entry state.shadowEntries
    else state.shadowEntries
  let baseEntries :=
    if hasShadow then
      state.baseEntries
    else if state.baseEntries.any (fun existing => existing.path == path) then
      replaceEntryAt path entry state.baseEntries
    else
      state.baseEntries ++ [entry]
  { state with
    shadowEntries := shadowEntries
    baseEntries := baseEntries
    cache := state.cache.filter (fun cached => cached.path != path) }

/-- A path is at or below a prefix when the prefix is component-wise a prefix of the path. -/
private def atOrBelow (pre path : Path) : Bool :=
  Path.isPrefix pre path

/-- Add a base entry at `entry.path`, replacing any base entry at that exact path, and drop all
cache entries at or under that path across every scope. -/
def createEntry (state : State) (entry : Entry) : State :=
  { state with
    baseEntries :=
      state.baseEntries.filter (fun existing => existing.path != entry.path) ++ [entry]
    cache := state.cache.filter (fun cached => !atOrBelow entry.path cached.path) }

/-- Remove any base and shadow entries at the exact `path` and drop all cache entries at that
path across every scope. -/
def removeEntry (state : State) (path : Path) : State :=
  { state with
    baseEntries := state.baseEntries.filter (fun entry => entry.path != path)
    shadowEntries := state.shadowEntries.filter (fun entry => entry.path != path)
    cache := state.cache.filter (fun cached => cached.path != path) }

/-- Remove every base and shadow entry at `pre` or below, every metadata record for that path
or below, and every cache entry at or under that path across all scopes. -/
def removeSubtree (state : State) (pre : Path) : State :=
  { state with
    baseEntries := state.baseEntries.filter (fun entry => !atOrBelow pre entry.path)
    shadowEntries := state.shadowEntries.filter (fun entry => !atOrBelow pre entry.path)
    metadata := state.metadata.filter (fun record => !atOrBelow pre record.path)
    cache := state.cache.filter (fun cached => !atOrBelow pre cached.path) }

private def rewritePrefix (oldPrefix newPrefix path : Path) : Path :=
  if atOrBelow oldPrefix path then
    newPrefix ++ path.drop oldPrefix.length
  else
    path

/-- Move every base and shadow entry at `oldPrefix` or below to the corresponding path under
`newPrefix`, preserving list order and precedence, rewrite metadata record paths under
`oldPrefix` the same way, and drop every cache entry at or under either prefix across all
scopes. Policy records stay keyed to their existing storage paths. -/
def movePath (state : State) (oldPrefix newPrefix : Path) : State :=
  let moveEntry (entry : Entry) : Entry :=
    { entry with path := rewritePrefix oldPrefix newPrefix entry.path }
  let moveMetadata (record : MetadataRecord) : MetadataRecord :=
    { record with path := rewritePrefix oldPrefix newPrefix record.path }
  let keepCache (cached : CacheEntry) : Bool :=
    !(atOrBelow oldPrefix cached.path || atOrBelow newPrefix cached.path)
  { state with
    baseEntries := state.baseEntries.map moveEntry
    shadowEntries := state.shadowEntries.map moveEntry
    metadata := state.metadata.map moveMetadata
    cache := state.cache.filter keepCache }

/-- Replace any base entry at `entry.path` with `entry` appended at the end of the base list,
and drop all cache entries at that path. -/
def putBaseEntry (state : State) (entry : Entry) : State :=
  { state with
    baseEntries :=
      state.baseEntries.filter (fun existing => existing.path != entry.path) ++ [entry]
    cache := state.cache.filter (fun cached => cached.path != entry.path) }

/-- Replace any shadow entry at `entry.path` with `entry` at the head of the shadow list, and
drop all cache entries at that path. -/
def putShadowEntry (state : State) (entry : Entry) : State :=
  { state with
    shadowEntries :=
      entry :: state.shadowEntries.filter (fun existing => existing.path != entry.path)
    cache := state.cache.filter (fun cached => cached.path != entry.path) }

/-- Append a remap rule and clear every cache entry, since logical-to-storage mapping changed. -/
def addRemap (state : State) (rule : RemapRule) : State :=
  { state with
    remaps := state.remaps ++ [rule]
    cache := [] }

/-- Remove every remap rule equal in value to `rule`, preserving the order of the remaining
rules, and clear every cache entry since logical-to-storage mapping may have changed. -/
def removeRemap (state : State) (rule : RemapRule) : State :=
  { state with
    remaps := state.remaps.filter (fun existing => existing != rule)
    cache := [] }

/-- Replace any metadata record for `(scope, dir)` with the supplied metadata appended to the
metadata list, and drop the cache entry for `(scope, dir ++ [metadataFileName])`. -/
def putMetadata (state : State) (scope : UserScope) (dir : Path) (metadata : Metadata) :
    State :=
  let record : MetadataRecord := { scope := scope, path := dir, metadata := metadata }
  { state with
    metadata :=
      state.metadata.filter (fun existing =>
        !(existing.scope == scope && existing.path == dir)) ++ [record]
    cache :=
      state.cache.filter (fun cached =>
        !(cached.scope == scope && cached.path == dir ++ [metadataFileName])) }

/-- Remove every metadata record for `(scope, dir)` and drop only the cache entry for
`(scope, dir ++ [metadataFileName])`. -/
def removeMetadata (state : State) (scope : UserScope) (dir : Path) : State :=
  { state with
    metadata :=
      state.metadata.filter (fun existing =>
        !(existing.scope == scope && existing.path == dir))
    cache :=
      state.cache.filter (fun cached =>
        !(cached.scope == scope && cached.path == dir ++ [metadataFileName])) }

/-- Replace any policy record for `path` with the supplied policy appended to the policy list,
and drop all cache entries at that path for every scope. -/
def putPolicy (state : State) (path : Path) (policy : OpenPolicy) : State :=
  let record : PolicyRecord := { path := path, policy := policy }
  { state with
    policies :=
      state.policies.filter (fun existing => existing.path != path) ++ [record]
    cache := state.cache.filter (fun cached => cached.path != path) }

/-- Remove every policy record for `path` and drop all cache entries at that path for every
scope. -/
def removePolicy (state : State) (path : Path) : State :=
  { state with
    policies := state.policies.filter (fun existing => existing.path != path)
    cache := state.cache.filter (fun cached => cached.path != path) }

/-- Record that `(scope, path)` is cached at `version`, replacing any existing cache entry for
that scope and path. -/
def markCached (state : State) (scope : UserScope) (path : Path) (version : UInt64) :
    State :=
  let entry : CacheEntry := { scope := scope, path := path, version := version }
  { state with
    cache :=
      entry :: state.cache.filter (fun cached =>
        !(cached.scope == scope && cached.path == path)) }

/-- Remove the cache entry for `(scope, path)`. -/
def invalidate (state : State) (scope : UserScope) (path : Path) : State :=
  { state with
    cache :=
      state.cache.filter (fun cached =>
        !(cached.scope == scope && cached.path == path)) }

/-- Remove every cache entry for `scope`, leaving other scopes' cache entries untouched. -/
def invalidateScope (state : State) (scope : UserScope) : State :=
  { state with
    cache := state.cache.filter (fun cached => cached.scope != scope) }

end Provider

end Fuse
