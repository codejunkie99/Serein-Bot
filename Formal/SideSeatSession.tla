---- MODULE SideSeatSession ----
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  MaxTurns,   \* e.g. 2 or 3
  Broken      \* TRUE in SideSeatSession_Broken.cfg, FALSE in SideSeatSession.cfg

VARIABLES
  chat,           \* Sequence of [kind |-> "you"|"reply"|"notice", turn |-> Nat, re |-> Nat]
  front,          \* 0 if foreground chat idle, else active turn id (1..MaxTurns)
  frontRemote,    \* 0 if cleared, else cached remote CLI session turn id
  seatState,      \* [1..MaxTurns -> {"none", "running", "done"}]
  seatRemote,     \* [1..MaxTurns -> 0..MaxTurns]
  held,           \* Sequence of [kind |-> "reply"|"notice", turn |-> Nat, re |-> Nat]
  nextTurn,       \* Next user turn id (1..MaxTurns+1)
  visibleSpinners \* Number of visible same-owner spinners in UI

vars == <<chat, front, frontRemote, seatState, seatRemote, held, nextTurn, visibleSpinners>>

Turns == 1..MaxTurns

\* Helper: compute UI spinner count for same-owner foreground + side seats
\* RelayPanel deduplicates busyHelpers by assistant id (`record.to`), and suppresses
\* same-owner side-seat spinners while foreground is busy.
ComputeSpinners(f, sState) ==
  LET fg == IF f # 0 THEN 1 ELSE 0
      bg == IF \E t \in Turns : sState[t] = "running" THEN 1 ELSE 0
  IN IF Broken THEN fg + bg ELSE (IF f # 0 THEN 1 ELSE bg)

\* Helper: index of the last "you" message in a sequence, or 0 if none
LastYouIndex(seq) ==
  LET idxs == {i \in 1..Len(seq) : seq[i].kind = "you"}
  IN IF idxs = {} THEN 0 ELSE CHOOSE i \in idxs : \A j \in idxs : i >= j

\* Helper: insert msg at index pos (1..Len(seq)+1)
InsertAt(seq, pos, msg) ==
  SubSeq(seq, 1, pos - 1) \o <<msg>> \o SubSeq(seq, pos, Len(seq))

\* Helper: find insertion index for a message with target turn `re` before `lastYou`
TargetEndIndex(seq, re, lastYou) ==
  LET laterYous == {i \in 1..lastYou : seq[i].kind = "you" /\ seq[i].turn > re}
  IN IF laterYous = {} THEN lastYou
     ELSE CHOOSE i \in laterYous : \A j \in laterYous : i <= j

\* Helper: land held facts when foreground turn finishes
LandFacts(seq, heldSeq) ==
  IF heldSeq = <<>> THEN seq
  ELSE IF Broken THEN
    \* Broken: dump all held facts at the end (wedged after lastYou, before reply)
    seq \o heldSeq
  ELSE
    \* Fixed: partition held facts; earlier-turn `re` lands before next turn's "you"
    LET RECURSIVE Fold(_, _)
        Fold(acc, rem) ==
          IF rem = <<>> THEN acc
          ELSE
            LET m == Head(rem)
                ly == LastYouIndex(acc)
            IN IF m.re > 0 /\ ly > 0 /\ m.re < acc[ly].turn THEN
                 LET pos == TargetEndIndex(acc, m.re, ly)
                 IN Fold(InsertAt(acc, pos, m), Tail(rem))
               ELSE
                 Fold(Append(acc, m), Tail(rem))
    IN Fold(seq, heldSeq)

Init ==
  /\ chat = <<>>
  /\ front = 0
  /\ frontRemote = 0
  /\ seatState = [t \in Turns |-> "none"]
  /\ seatRemote = [t \in Turns |-> 0]
  /\ held = <<>>
  /\ nextTurn = 1
  /\ visibleSpinners = 0

\* User sends a new message: starts foreground turn if idle, or a side seat if busy
SendUserMessage ==
  /\ nextTurn <= MaxTurns
  /\ LET t == nextTurn
     IN IF front = 0 THEN
          /\ chat' = Append(chat, [kind |-> "you", turn |-> t, re |-> 0, isFront |-> TRUE])
          /\ front' = t
          \* If frontRemote was not cleared, a new turn inherits stale remote session!
          /\ frontRemote' = IF frontRemote = 0 THEN t ELSE frontRemote
          /\ seatState' = seatState
          /\ seatRemote' = seatRemote
          /\ held' = held
          /\ nextTurn' = nextTurn + 1
          /\ visibleSpinners' = ComputeSpinners(t, seatState)
        ELSE
          /\ chat' = Append(chat, [kind |-> "you", turn |-> t, re |-> 0, isFront |-> FALSE])
          /\ front' = front
          /\ frontRemote' = frontRemote
          /\ seatState' = [seatState EXCEPT ![t] = "running"]
          /\ seatRemote' = [seatRemote EXCEPT ![t] = t]
          /\ held' = held
          /\ nextTurn' = nextTurn + 1
          /\ visibleSpinners' = ComputeSpinners(front, [seatState EXCEPT ![t] = "running"])

\* Foreground turn completes normally and lands held facts
FinishFrontTurn ==
  /\ front # 0
  /\ LET t == front
         replyMsg == [kind |-> "reply", turn |-> t, re |-> t, isFront |-> TRUE]
         landed == LandFacts(chat, held)
     IN /\ chat' = Append(landed, replyMsg)
        /\ front' = 0
        /\ frontRemote' = frontRemote
        /\ seatState' = seatState
        /\ seatRemote' = seatRemote
        /\ held' = <<>>
        /\ nextTurn' = nextTurn
        /\ visibleSpinners' = ComputeSpinners(0, seatState)

\* Long foreground turn moves to a background side seat
MoveLongTurn ==
  /\ front # 0
  /\ seatState[front] = "none"
  /\ LET t == front
         noticeMsg == [kind |-> "notice", turn |-> t, re |-> t, isFront |-> FALSE]
         newSeats == [seatState EXCEPT ![t] = "running"]
         newSeatRem == [seatRemote EXCEPT ![t] = t]
     IN IF Broken THEN
          \* Broken: forgets to clearRemoteSession, and posts notice before stopping
          /\ held' = Append(held, noticeMsg)
          /\ chat' = LandFacts(chat, Append(held, noticeMsg))
          /\ front' = 0
          /\ frontRemote' = frontRemote
          /\ seatState' = newSeats
          /\ seatRemote' = newSeatRem
          /\ nextTurn' = nextTurn
          /\ visibleSpinners' = ComputeSpinners(0, newSeats)
        ELSE
          \* Fixed: stop + clearRemoteSession BEFORE posting notice directly to chat
          /\ chat' = Append(LandFacts(chat, held), noticeMsg)
          /\ front' = 0
          /\ frontRemote' = 0
          /\ seatState' = newSeats
          /\ seatRemote' = newSeatRem
          /\ held' = <<>>
          /\ nextTurn' = nextTurn
          /\ visibleSpinners' = ComputeSpinners(0, newSeats)

\* A running side seat finishes and posts its reply (held if front is busy, else direct)
FinishSideSeat(t) ==
  /\ seatState[t] = "running"
  /\ LET replyMsg == [kind |-> "reply", turn |-> t, re |-> t, isFront |-> FALSE]
         newSeats == [seatState EXCEPT ![t] = "done"]
     IN /\ seatState' = newSeats
        /\ seatRemote' = [seatRemote EXCEPT ![t] = 0]
        /\ front' = front
        /\ frontRemote' = frontRemote
        /\ nextTurn' = nextTurn
        /\ visibleSpinners' = ComputeSpinners(front, newSeats)
        /\ IF front # 0 THEN
             /\ held' = Append(held, replyMsg)
             /\ chat' = chat
           ELSE
             /\ held' = held
             /\ chat' = Append(chat, replyMsg)

Done ==
  /\ nextTurn > MaxTurns
  /\ front = 0
  /\ \A t \in Turns : seatState[t] # "running"
  /\ UNCHANGED vars

Next ==
  \/ SendUserMessage
  \/ FinishFrontTurn
  \/ MoveLongTurn
  \/ \E t \in Turns : FinishSideSeat(t)
  \/ Done

Spec == Init /\ [][Next]_vars

\* Invariant 1: A foreground chat's remote CLI session never belongs to a turn
\* that moved to a side seat, and no running side seat shares frontRemote.
SessionIsolation ==
  /\ frontRemote # 0 => seatState[frontRemote] = "none"
  /\ \A t \in Turns :
       (seatState[t] = "running" /\ seatRemote[t] # 0) =>
         (seatRemote[t] = t /\ seatRemote[t] # frontRemote)

\* Invariant 2: At most one same-owner spinner is visible in the UI at any time.
SingleOwnerSpinner ==
  visibleSpinners <= 1

\* Invariant 3: An earlier turn's reply/notice (re = t) is never wedged after a
\* newer foreground user message (you2.isFront /\ you2.turn > t) and before you2's reply.
NoCrossTurnContamination ==
  \A i \in 1..Len(chat) :
    (chat[i].kind \in {"reply", "notice"} /\ chat[i].re > 0) =>
      ~\E j \in 1..(i - 1) :
        /\ chat[j].kind = "you"
        /\ chat[j].isFront
        /\ chat[j].turn > chat[i].re
        /\ ~\E k \in (j + 1)..(i - 1) :
             chat[k].kind \in {"reply", "notice"} /\ chat[k].turn = chat[j].turn

====
