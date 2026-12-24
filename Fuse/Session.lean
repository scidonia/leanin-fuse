import Fuse.Op

/-!
# `Fuse.Session`

The pure FUSE protocol session state machine: `INIT` negotiation, phase gating, request dispatch,
reply correlation, no-reply `FORGET`/`BATCH_FORGET` handling, unknown-opcode `ENOSYS` replies,
`INTERRUPT`, and terminal `DESTROY`. Successful `INIT` records the negotiated reply flags, and
initialized sessions decode requests with those flags so negotiated layouts are selected strictly.
A step consumes a `State` and input bytes and returns the next `State` plus the typed actions the
adapter should perform; nothing here performs `IO`, reads a clock, opens a device, or imports
`LeanIn` or `Std.Async`.
-/

namespace Fuse

namespace Session

/-- Negotiation and limit configuration for a session. Defaults are explicit and conservative. -/
structure Config where
  maxWrite : UInt32 := 131072
  maxReadahead : UInt32 := 131072
  maxPages : UInt16 := 32
  maxBackground : UInt16 := 12
  congestionThreshold : UInt16 := 9
  timeGran : UInt32 := 0
  supportedFlags : UInt32 := 0
  supportedFlags2 : UInt32 := 0
  maxStackDepth : UInt32 := 0
  deriving Repr, BEq, Inhabited

/-- The session phase. -/
inductive Phase where
  | uninitialized
  | initialized
  | destroyed
  deriving Repr, BEq, Inhabited

/-- A pure session value: configuration, phase, pending request uniques, the protocol minor
negotiated by `INIT` (`none` until a successful `INIT` replies), and the init flags negotiated with
the kernel (`fuse_init_out.flags`; zero before `INIT`) used to select negotiated request layouts. -/
structure State where
  config : Config
  phase : Phase
  pending : List UInt64
  negotiatedMinor : Option UInt32 := none
  /-- The init flags negotiated by the kernel `INIT` exchange (`fuse_init_out.flags`), recorded on
  a successful `INIT`; zero before `INIT`. -/
  negotiatedFlags : UInt32 := 0
  deriving Repr, BEq, Inhabited

/-- The oldest protocol minor whose header defines kernel invalidation notifications. -/
def notificationMinMinor : UInt32 := 12

/-- The observable session phase. -/
def phase (state : State) : Phase := state.phase

/-- The uniques of requests still awaiting an adapter reply, in dispatch order. -/
def pendingUniques (state : State) : List UInt64 := state.pending

/-- Whether this session is initialized and negotiated a protocol minor that supports kernel
invalidation notifications. -/
def notificationsNegotiated (state : State) : Bool :=
  match state.phase, state.negotiatedMinor with
  | .initialized, some minor => minor ≥ notificationMinMinor
  | _, _ => false

/-- The typed actions a session step emits for the adapter. -/
inductive Action where
  | dispatch (request : Request)
  | reply (unique : UInt64) (result : Except Errno Reply)
  | forget (nodeid : UInt64) (nlookup : UInt64)
  | batchForget (items : List ForgetOne)
  | interrupt (target : UInt64)
  | close
  deriving Repr, Inhabited

private def beqResult (a b : Except Errno Reply) : Bool :=
  match a, b with
  | .ok x, .ok y => x == y
  | .error x, .error y => x == y
  | _, _ => false

instance : BEq Action where
  beq a b :=
    match a, b with
    | .dispatch x, .dispatch y => x == y
    | .reply ux rx, .reply uy ry => ux == uy && beqResult rx ry
    | .forget nx lx, .forget ny ly => nx == ny && lx == ly
    | .batchForget xs, .batchForget ys => xs == ys
    | .interrupt x, .interrupt y => x == y
    | .close, .close => true
    | _, _ => false

/-- The result of one session step: the next state and the actions to perform. -/
structure StepResult where
  state : State
  actions : List Action
  deriving Repr, BEq, Inhabited

/-- The initial session state: uninitialized, with no pending requests. -/
def init (config : Config) : State :=
  { config, phase := .uninitialized, pending := [] }

private def containsUnique (uniques : List UInt64) (unique : UInt64) : Bool :=
  match uniques with
  | [] => false
  | x :: xs => x == unique || containsUnique xs unique

private def removeUnique : List UInt64 → UInt64 → List UInt64
  | [], _ => []
  | x :: xs, unique =>
    if x == unique then removeUnique xs unique else x :: removeUnique xs unique

private def step (state : State) (actions : List Action) : StepResult :=
  { state, actions }

private def negotiate (config : Config) (root : InitIn) : InitOut :=
  { major := kernelVersion
    minor := min root.minor kernelMinorVersion
    maxReadahead := min root.maxReadahead config.maxReadahead
    flags := root.flags &&& config.supportedFlags
    maxBackground := config.maxBackground
    congestionThreshold := config.congestionThreshold
    maxWrite := config.maxWrite
    timeGran := config.timeGran
    maxPages := config.maxPages
    mapAlignment := 0
    flags2 := root.flags2 &&& config.supportedFlags2
    maxStackDepth := config.maxStackDepth
    requestTimeout := 0 }

private def onInitMessage (state : State) (bytes : ByteArray) (header : InHeader) :
    StepResult :=
  match decodeRequest bytes with
  | .error _ =>
    step state [.reply header.unique (.error .inval)]
  | .ok request =>
    match request.body with
    | .init root =>
      if root.major != kernelVersion then
        step state [.reply header.unique (.error .proto)]
      else
        let negotiated := negotiate state.config root
        step { state with
            phase := .initialized
            negotiatedMinor := some negotiated.minor
            negotiatedFlags := negotiated.flags }
          [.reply header.unique (.ok (.init negotiated))]
    | _ =>
      step state [.reply header.unique (.error .inval)]

private def onInitializedMessage (state : State) (bytes : ByteArray) (header : InHeader) :
    StepResult :=
  if header.opcode == opcodeInit then
    step state [.reply header.unique (.error .io)]
  else
    match decodeRequest bytes state.negotiatedFlags with
    | .error _ =>
      step state [.reply header.unique (.error .inval)]
    | .ok request =>
      match request.body with
      | .forget forget =>
        step state [.forget request.header.nodeid forget.nlookup]
      | .batchForget _ items =>
        step state [.batchForget items]
      | .interrupt interrupt =>
        if containsUnique state.pending interrupt.unique then
          step state [.interrupt interrupt.unique]
        else
          step state [.reply request.header.unique (.error .again)]
      | .destroy =>
        step { state with phase := .destroyed, pending := [] }
          [.reply request.header.unique (.ok .empty), .close]
      | .unknown _ =>
        step state [.reply request.header.unique (.error .nosys)]
      | .init _ =>
        step state [.reply request.header.unique (.error .io)]
      | .lookup _ | .getattr _ | .open _ | .access _ | .read _ | .release _
      | .opendir _ | .readdir _ | .releasedir _ | .statfs
      | .setattr _ | .write _ _ | .create _ _ | .mkdir _ _ | .unlink _ | .rmdir _
      | .rename _ _ _ | .rename2 _ _ _ | .flush _ | .fsync _
      | .readlink | .symlink _ _ | .link _ _ | .mknod _ _ | .setxattr _ _ _
      | .getxattr _ _ | .listxattr _ | .removexattr _ | .fsyncdir _
      | .fallocate _ | .readdirplus _ | .lseek _ | .copyFileRange _ | .statx _ =>
        if containsUnique state.pending request.header.unique then
          step state [.reply request.header.unique (.error .inval)]
        else
          step { state with pending := state.pending ++ [request.header.unique] }
            [.dispatch request]

/-- Advance the session by one kernel message. A message whose bytes cannot supply a header
emits nothing and changes no state; a decode failure after a valid header replies `EINVAL`. -/
def onMessage (state : State) (bytes : ByteArray) : StepResult :=
  match state.phase with
  | .destroyed => step state []
  | .uninitialized | .initialized =>
    match decodeInHeader bytes with
    | .error _ => step state []
    | .ok header =>
      match state.phase with
      | .uninitialized =>
        if header.opcode == opcodeInit then
          onInitMessage state bytes header
        else
          step state [.reply header.unique (.error .io)]
      | .initialized => onInitializedMessage state bytes header
      | .destroyed => step state []

/-- Report the adapter's outcome for a dispatched request. Only a pending unique in an initialized
session emits a reply; the unique is then settled. Anything else emits nothing. -/
def onReply (state : State) (unique : UInt64) (result : Except Errno Reply) : StepResult :=
  match state.phase with
  | .initialized =>
    if containsUnique state.pending unique then
      step { state with pending := removeUnique state.pending unique }
        [.reply unique result]
    else
      step state []
  | _ => step state []

/-- A typed refusal when an adapter asks to emit a notification frame. `unavailable` means the
session is not initialized (or has been destroyed); `protocolUnsupported` means the negotiated minor
predates notification support; `invalid` carries the request validation failure. -/
inductive NotificationError where
  | unavailable
  | protocolUnsupported
  | invalid (error : InvalidationError)
  deriving Repr, BEq, Inhabited

/-- Encode one notification frame for this session without mutating it and without emitting an
`Action`. Only an initialized session whose `INIT` negotiated minor ≥ 12 accepts the request; an
invalid request is refused with `NotificationError.invalid`. -/
def notificationFrame (state : State) (invalidation : Invalidation) :
    Except NotificationError ByteArray :=
  match state.phase with
  | .uninitialized => .error .unavailable
  | .destroyed => .error .unavailable
  | .initialized =>
    match state.negotiatedMinor with
    | none => .error .protocolUnsupported
    | some minor =>
      if minor < notificationMinMinor then
        .error .protocolUnsupported
      else
        match encodeNotification invalidation with
        | .error err => .error (.invalid err)
        | .ok bytes => .ok bytes

/-- The kernel-visible staleness policy expressed as reply validity intervals. Zero entry and
attribute validity (seconds and nanoseconds) is the fallback bound: even when a notification is
unsupported, rejected, or lost, kernel caching is bounded by the reply's zero validity, and
notifications can only shorten how long a cached entry or attribute remains visible. -/
structure StalenessPolicy where
  entryValid : UInt64 := 0
  entryValidNsec : UInt32 := 0
  attrValid : UInt64 := 0
  attrValidNsec : UInt32 := 0
  deriving Repr, BEq, Inhabited

/-- The default staleness policy: zero entry and attribute validity seconds and nanoseconds. -/
def zeroValidityPolicy : StalenessPolicy := {}

/-- Overwrite the validity fields of an `EntryOut` reply with the policy values, leaving every
other field unchanged. -/
def applyEntryValidity (policy : StalenessPolicy) (entry : EntryOut) : EntryOut :=
  { entry with
      entryValid := policy.entryValid
      attrValid := policy.attrValid
      entryValidNsec := policy.entryValidNsec
      attrValidNsec := policy.attrValidNsec }

/-- Overwrite the validity fields of an `AttrOut` reply with the policy values, leaving every
other field unchanged. -/
def applyAttrValidity (policy : StalenessPolicy) (attr : AttrOut) : AttrOut :=
  { attr with attrValid := policy.attrValid, attrValidNsec := policy.attrValidNsec }

end Session

end Fuse
