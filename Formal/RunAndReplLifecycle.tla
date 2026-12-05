---- MODULE RunAndReplLifecycle ----
EXTENDS Naturals

CONSTANTS ALLOW_BROKEN

VARIABLES
  runState,          \* "idle" | "preparing" | "running" | "done" | "stopped" | "stuck"
  endedAtSet,        \* BOOLEAN
  replState,         \* "idle" | "running"
  replGen,           \* Nat: incremented when DesktopRepl/Repl replaces JSContext on timeout
  inflight,          \* 0..2: inflight host calls on current JSContext
  lateCallbacks,     \* 0..2: pending callbacks from an older JSContext
  macVMs,            \* 0..3: active/starting macOS VMs
  jitCompiledUnsafe  \* BOOLEAN: whether Auto-JIT compiled a secure/personOnly step

vars == <<runState, endedAtSet, replState, replGen, inflight, lateCallbacks, macVMs, jitCompiledUnsafe>>

TypeOK ==
  /\ runState \in {"idle", "preparing", "running", "done", "stopped", "stuck"}
  /\ endedAtSet \in BOOLEAN
  /\ replState \in {"idle", "running"}
  /\ replGen \in 1..4
  /\ inflight \in 0..2
  /\ lateCallbacks \in 0..2
  /\ macVMs \in 0..3
  /\ jitCompiledUnsafe \in BOOLEAN

Init ==
  /\ runState = "idle"
  /\ endedAtSet = FALSE
  /\ replState = "idle"
  /\ replGen = 1
  /\ inflight = 0
  /\ lateCallbacks = 0
  /\ macVMs = 0
  /\ jitCompiledUnsafe = FALSE

\* AgentHub.startPreparing -> running -> complete/stop
StartPreparing ==
  /\ runState = "idle"
  /\ runState' = "preparing"
  /\ endedAtSet' = FALSE
  /\ UNCHANGED <<replState, replGen, inflight, lateCallbacks, macVMs, jitCompiledUnsafe>>

LaunchRun ==
  /\ runState = "preparing"
  /\ runState' = "running"
  /\ UNCHANGED <<endedAtSet, replState, replGen, inflight, lateCallbacks, macVMs, jitCompiledUnsafe>>

CompleteRun ==
  /\ runState = "running"
  /\ runState' = "done"
  /\ endedAtSet' = TRUE
  /\ UNCHANGED <<replState, replGen, inflight, lateCallbacks, macVMs, jitCompiledUnsafe>>

StopRun ==
  /\ runState \in {"preparing", "running"}
  /\ runState' = "stopped"
  /\ endedAtSet' = IF ALLOW_BROKEN /\ runState = "preparing" THEN FALSE ELSE TRUE
  /\ UNCHANGED <<replState, replGen, inflight, lateCallbacks, macVMs, jitCompiledUnsafe>>

ResetRun ==
  /\ runState \in {"done", "stopped", "stuck"}
  /\ runState' = "idle"
  /\ endedAtSet' = FALSE
  /\ UNCHANGED <<replState, replGen, inflight, lateCallbacks, macVMs, jitCompiledUnsafe>>

\* DesktopRepl / Repl lifecycle with hard timeout + late callback guard
StartRepl ==
  /\ replState = "idle"
  /\ replState' = "running"
  /\ UNCHANGED <<runState, endedAtSet, replGen, inflight, lateCallbacks, macVMs, jitCompiledUnsafe>>

StartHostCall ==
  /\ replState = "running"
  /\ inflight < 2
  /\ inflight' = inflight + 1
  /\ UNCHANGED <<runState, endedAtSet, replState, replGen, lateCallbacks, macVMs, jitCompiledUnsafe>>

CompleteHostCall ==
  /\ inflight > 0
  /\ inflight' = inflight - 1
  /\ UNCHANGED <<runState, endedAtSet, replState, replGen, lateCallbacks, macVMs, jitCompiledUnsafe>>

FinishReplNormal ==
  /\ replState = "running"
  /\ inflight = 0
  /\ replState' = "idle"
  /\ UNCHANGED <<runState, endedAtSet, replGen, inflight, lateCallbacks, macVMs, jitCompiledUnsafe>>

HardTimeoutRepl ==
  /\ replState = "running"
  /\ replGen < 4
  /\ replState' = "idle"
  /\ IF inflight > 0
     THEN /\ replGen' = replGen + 1
          /\ lateCallbacks' = IF lateCallbacks + inflight <= 2 THEN lateCallbacks + inflight ELSE 2
          /\ inflight' = 0
     ELSE /\ UNCHANGED <<replGen, inflight, lateCallbacks>>
  /\ UNCHANGED <<runState, endedAtSet, macVMs, jitCompiledUnsafe>>

LateCallbackArrives ==
  /\ lateCallbacks > 0
  /\ lateCallbacks' = lateCallbacks - 1
  /\ IF ALLOW_BROKEN /\ inflight > 0
     THEN inflight' = inflight - 1
     ELSE UNCHANGED inflight
  /\ UNCHANGED <<runState, endedAtSet, replState, replGen, macVMs, jitCompiledUnsafe>>

\* ComputerHost 2-macOS-VM cap
StartMacVM ==
  /\ IF ALLOW_BROKEN THEN macVMs < 3 ELSE macVMs < 2
  /\ macVMs' = macVMs + 1
  /\ UNCHANGED <<runState, endedAtSet, replState, replGen, inflight, lateCallbacks, jitCompiledUnsafe>>

StopMacVM ==
  /\ macVMs > 0
  /\ macVMs' = macVMs - 1
  /\ UNCHANGED <<runState, endedAtSet, replState, replGen, inflight, lateCallbacks, jitCompiledUnsafe>>

\* Auto-JIT safety
AutoJITCompileSafe ==
  /\ replState = "running"
  /\ jitCompiledUnsafe' = FALSE
  /\ UNCHANGED <<runState, endedAtSet, replState, replGen, inflight, lateCallbacks, macVMs>>

Next ==
  \/ StartPreparing
  \/ LaunchRun
  \/ CompleteRun
  \/ StopRun
  \/ ResetRun
  \/ StartRepl
  \/ StartHostCall
  \/ CompleteHostCall
  \/ FinishReplNormal
  \/ HardTimeoutRepl
  \/ LateCallbackArrives
  \/ StartMacVM
  \/ StopMacVM
  \/ AutoJITCompileSafe

Spec == Init /\ [][Next]_vars

\* Safety Invariants
ThinkingTrailConsistent ==
  (runState \in {"done", "stopped", "stuck"}) <=> endedAtSet

MacVMCapRespected ==
  macVMs <= 2

NoInflightUnderflow ==
  inflight >= 0

AutoJITSafe ==
  ~jitCompiledUnsafe

====
