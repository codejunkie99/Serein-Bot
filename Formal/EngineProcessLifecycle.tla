---- MODULE EngineProcessLifecycle ----
EXTENDS Naturals

CONSTANT Broken

VARIABLES
  phase,            \* "none", "opening", "ready", "awaitingAccept", "running", "retrying", "relaunching", "stopping", "dead"
  gen,              \* 0..2 current slot generation
  procState,        \* "none", "alive", "termSent", "exited"
  orphanAlive,      \* TRUE if a replaced/abandoned process was not tracked by StopLadder
  wireOpen,         \* TRUE while watchWire is open
  wireBuffered,     \* TRUE while final wire event is still in pipe/framer
  stopAsked,        \* TRUE when stop/close/shutdown requested during open/relaunch
  shutDown,         \* TRUE when Engines.shutdown() has been called
  shutdownComplete, \* TRUE when Engines.shutdown() has returned and removed RunRecords
  endedCount,       \* 0..2 number of .ended events emitted for the turn
  stopHasEnd,       \* TRUE when .stopping(TurnEnd) holds a TurnEnd to emit on .stopped
  ladderStep        \* "idle", "closeInput", "termGroup", "killGroup", "done"

vars == <<phase, gen, procState, orphanAlive, wireOpen, wireBuffered,
          stopAsked, shutDown, shutdownComplete, endedCount, stopHasEnd, ladderStep>>

TypeOK ==
  /\ phase \in {"none", "opening", "ready", "awaitingAccept", "running",
                "retrying", "relaunching", "stopping", "dead"}
  /\ gen \in 0..2
  /\ procState \in {"none", "alive", "termSent", "exited"}
  /\ orphanAlive \in BOOLEAN
  /\ wireOpen \in BOOLEAN
  /\ wireBuffered \in BOOLEAN
  /\ stopAsked \in BOOLEAN
  /\ shutDown \in BOOLEAN
  /\ shutdownComplete \in BOOLEAN
  /\ endedCount \in 0..2
  /\ stopHasEnd \in BOOLEAN
  /\ ladderStep \in {"idle", "closeInput", "termGroup", "killGroup", "done"}

Init ==
  /\ phase = "none"
  /\ gen = 0
  /\ procState = "none"
  /\ orphanAlive = FALSE
  /\ wireOpen = FALSE
  /\ wireBuffered = FALSE
  /\ stopAsked = FALSE
  /\ shutDown = FALSE
  /\ shutdownComplete = FALSE
  /\ endedCount = 0
  /\ stopHasEnd = FALSE
  /\ ladderStep = "idle"

\* Start a turn and spawn the CLI process via serein-process-host.
StartOpen ==
  /\ phase = "none"
  /\ ~shutDown
  /\ gen < 2
  /\ phase' = "opening"
  /\ gen' = gen + 1
  /\ procState' = "alive"
  /\ wireOpen' = FALSE
  /\ wireBuffered' = FALSE
  /\ stopAsked' = FALSE
  /\ endedCount' = 0
  /\ stopHasEnd' = FALSE
  /\ ladderStep' = "idle"
  /\ UNCHANGED <<orphanAlive, shutDown, shutdownComplete>>

\* Handshake succeeds (unless stopAsked) and turn is submitted.
OpenSucceeds ==
  /\ phase = "opening"
  /\ procState = "alive"
  /\ ~stopAsked
  /\ ~shutDown
  /\ phase' = "awaitingAccept"
  /\ wireOpen' = TRUE
  /\ UNCHANGED <<gen, procState, orphanAlive, wireBuffered, stopAsked,
                 shutDown, shutdownComplete, endedCount, stopHasEnd, ladderStep>>

\* Handshake aborted because stopAsked was set while opening (unblocks once process exits).
OpenAborted ==
  /\ phase = "opening"
  /\ stopAsked
  /\ procState \in {"none", "exited"}
  /\ phase' = "dead"
  /\ endedCount' = endedCount + 1
  /\ UNCHANGED <<gen, procState, orphanAlive, wireOpen, wireBuffered, stopAsked,
                 shutDown, shutdownComplete, stopHasEnd, ladderStep>>

\* CLI accepts prompt and begins running.
WireAccepted ==
  /\ phase = "awaitingAccept"
  /\ wireOpen
  /\ phase' = "running"
  /\ wireBuffered' = TRUE
  /\ UNCHANGED <<gen, procState, orphanAlive, wireOpen, stopAsked,
                 shutDown, shutdownComplete, endedCount, stopHasEnd, ladderStep>>

\* Process writes final output and exits; wire still has buffered data.
ProcessExitsNaturally ==
  /\ phase \in {"awaitingAccept", "running"}
  /\ procState = "alive"
  /\ procState' = "exited"
  /\ UNCHANGED <<phase, gen, orphanAlive, wireOpen, wireBuffered, stopAsked,
                 shutDown, shutdownComplete, endedCount, stopHasEnd, ladderStep>>

\* watchWire drains buffered output before watchExit feeds .exited.
DrainWire ==
  /\ wireOpen
  /\ wireBuffered
  /\ wireBuffered' = FALSE
  /\ IF phase = "running"
     THEN /\ phase' = "ready"
          /\ endedCount' = endedCount + 1
     ELSE UNCHANGED <<phase, endedCount>>
  /\ UNCHANGED <<gen, procState, orphanAlive, wireOpen, stopAsked,
                 shutDown, shutdownComplete, stopHasEnd, ladderStep>>

\* watchWire closes after process exited and buffered events drained.
CloseWire ==
  /\ wireOpen
  /\ ~wireBuffered
  /\ procState = "exited"
  /\ wireOpen' = FALSE
  /\ UNCHANGED <<phase, gen, procState, orphanAlive, wireBuffered, stopAsked,
                 shutDown, shutdownComplete, endedCount, stopHasEnd, ladderStep>>

\* Pre-accept failure triggers retry -> relaunch.
FailBeforeAccept ==
  /\ phase = "awaitingAccept"
  /\ procState = "exited"
  /\ ~wireOpen
  /\ gen < 2
  /\ phase' = "retrying"
  /\ UNCHANGED <<gen, procState, orphanAlive, wireOpen, wireBuffered, stopAsked,
                 shutDown, shutdownComplete, endedCount, stopHasEnd, ladderStep>>

RetryDue ==
  /\ phase = "retrying"
  /\ gen < 2
  /\ phase' = "relaunching"
  /\ gen' = gen + 1
  /\ procState' = "alive"
  /\ wireOpen' = FALSE
  /\ UNCHANGED <<orphanAlive, wireBuffered, stopAsked, shutDown,
                 shutdownComplete, endedCount, stopHasEnd, ladderStep>>

RelaunchOpened ==
  /\ phase = "relaunching"
  /\ procState = "alive"
  /\ ~stopAsked
  /\ ~shutDown
  /\ phase' = "awaitingAccept"
  /\ wireOpen' = TRUE
  /\ UNCHANGED <<gen, procState, orphanAlive, wireBuffered, stopAsked,
                 shutDown, shutdownComplete, endedCount, stopHasEnd, ladderStep>>

\* User Stop / Close during running or awaitingAccept triggers StopLadder.
InterruptRunning ==
  /\ phase \in {"awaitingAccept", "running", "retrying", "relaunching"}
  /\ ~shutDown
  /\ phase' = "stopping"
  /\ stopAsked' = TRUE
  /\ stopHasEnd' = TRUE
  /\ ladderStep' = "closeInput"
  /\ UNCHANGED <<gen, procState, orphanAlive, wireOpen, wireBuffered,
                 shutDown, shutdownComplete, endedCount>>

\* Shutdown called on Engines.
\* Broken variant: if phase = "opening", shutdown only sets stopAsked without
\* starting StopLadder on the live process, allowing FinishShutdown to leave an orphan!
Shutdown ==
  /\ ~shutDown
  /\ shutDown' = TRUE
  /\ stopAsked' = TRUE
  /\ IF phase \in {"ready", "awaitingAccept", "running", "retrying", "relaunching"}
     THEN /\ phase' = "stopping"
          /\ stopHasEnd' = (phase /= "ready")
          /\ ladderStep' = "closeInput"
          /\ UNCHANGED orphanAlive
     ELSE IF phase = "opening" /\ procState = "alive"
     THEN IF Broken
          THEN /\ UNCHANGED <<phase, stopHasEnd, ladderStep, orphanAlive>>
          ELSE /\ ladderStep' = "closeInput"
               /\ UNCHANGED <<phase, stopHasEnd, orphanAlive>>
     ELSE UNCHANGED <<phase, stopHasEnd, ladderStep, orphanAlive>>
  /\ UNCHANGED <<gen, procState, wireOpen, wireBuffered, shutdownComplete, endedCount>>

\* StopLadder steps: closeInput -> termGroup -> killGroup -> done
LadderCloseInput ==
  /\ ladderStep = "closeInput"
  /\ ladderStep' = "termGroup"
  /\ UNCHANGED <<phase, gen, procState, orphanAlive, wireOpen, wireBuffered,
                 stopAsked, shutDown, shutdownComplete, endedCount, stopHasEnd>>

LadderTermGroup ==
  /\ ladderStep = "termGroup"
  /\ IF procState = "alive"
     THEN /\ procState' = "termSent"
          /\ ladderStep' = "killGroup"
     ELSE /\ ladderStep' = "done"
          /\ UNCHANGED procState
  /\ UNCHANGED <<phase, gen, orphanAlive, wireOpen, wireBuffered,
                 stopAsked, shutDown, shutdownComplete, endedCount, stopHasEnd>>

\* Process may exit gracefully on SIGTERM.
ProcessExitsOnTerm ==
  /\ procState = "termSent"
  /\ procState' = "exited"
  /\ UNCHANGED <<phase, gen, orphanAlive, wireOpen, wireBuffered,
                 stopAsked, shutDown, shutdownComplete, endedCount, stopHasEnd, ladderStep>>

LadderKillGroup ==
  /\ ladderStep = "killGroup"
  /\ procState' = "exited"
  /\ ladderStep' = "done"
  /\ UNCHANGED <<phase, gen, orphanAlive, wireOpen, wireBuffered,
                 stopAsked, shutDown, shutdownComplete, endedCount, stopHasEnd>>

StopLadderFinished ==
  /\ phase = "stopping"
  /\ ladderStep = "done"
  /\ procState \in {"none", "exited"}
  /\ phase' = "dead"
  /\ endedCount' = IF stopHasEnd THEN endedCount + 1 ELSE endedCount
  /\ wireOpen' = FALSE
  /\ wireBuffered' = FALSE
  /\ UNCHANGED <<gen, procState, orphanAlive, stopAsked, shutDown,
                 shutdownComplete, stopHasEnd, ladderStep>>

\* Engines.shutdown() finishes awaiting ladders and removes RunRecords.
FinishShutdown ==
  /\ shutDown
  /\ ~shutdownComplete
  /\ ladderStep \in {"idle", "done"}
  /\ shutdownComplete' = TRUE
  /\ UNCHANGED <<phase, gen, procState, orphanAlive, wireOpen, wireBuffered,
                 stopAsked, shutDown, endedCount, stopHasEnd, ladderStep>>

Stutter == UNCHANGED vars

Next ==
  \/ StartOpen
  \/ OpenSucceeds
  \/ OpenAborted
  \/ WireAccepted
  \/ ProcessExitsNaturally
  \/ DrainWire
  \/ CloseWire
  \/ FailBeforeAccept
  \/ RetryDue
  \/ RelaunchOpened
  \/ InterruptRunning
  \/ Shutdown
  \/ LadderCloseInput
  \/ LadderTermGroup
  \/ ProcessExitsOnTerm
  \/ LadderKillGroup
  \/ StopLadderFinished
  \/ FinishShutdown
  \/ Stutter

Spec == Init /\ [][Next]_vars

\* Invariants
SingleTurnEnd == endedCount <= 1

StopLadderReapsBeforeDead ==
  (phase = "dead" /\ stopAsked) => procState \in {"none", "exited"}

NoOrphanAfterShutdown ==
  shutdownComplete => (procState \in {"none", "exited"} /\ ~orphanAlive)

====
