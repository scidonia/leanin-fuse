import Fuse.Op

/-!
# `Fuse.Session`

The pure FUSE protocol session state machine: `INIT` negotiation, phase gating, request dispatch,
reply correlation, no-reply `FORGET`/`BATCH_FORGET` handling, unknown-opcode `ENOSYS` replies,
`INTERRUPT`, and terminal `DESTROY`. A step consumes a `State` and input bytes and returns the
next `State` plus the typed actions the adapter should perform; nothing here performs `IO`, reads a
clock, opens a device, or imports `LeanIn` or `Std.Async`.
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

/-- A pure session value: configuration, phase, and pending request uniques. -/
structure State where
  config : Config
  phase : Phase
  pending : List UInt64
  deriving Repr, BEq, Inhabited

/-- The observable session phase. -/
def phase (state : State) : Phase := state.phase

/-- The uniques of requests still awaiting an adapter reply, in dispatch order. -/
def pendingUniques (state : State) : List UInt64 := state.pending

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
        step { state with phase := .initialized }
          [.reply header.unique (.ok (.init negotiated))]
    | _ =>
      step state [.reply header.unique (.error .inval)]

private def onInitializedMessage (state : State) (bytes : ByteArray) (header : InHeader) :
    StepResult :=
  if header.opcode == opcodeInit then
    step state [.reply header.unique (.error .io)]
  else
    match decodeRequest bytes with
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
      | .rename _ _ _ | .rename2 _ _ _ | .flush _ | .fsync _ =>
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

end Session

end Fuse
