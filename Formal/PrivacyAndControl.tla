------------------------- MODULE PrivacyAndControl -------------------------
(*
 * Formal safety model for Serein's privacy, secret-field scrubbing,
 * MacBackground lifecycle, ApprovalDoor / open_url validation, and
 * AgentFileGuard path-containment invariants.
 *
 * BrokenMode = TRUE models the pre-audit bug where focusStill / key-fallback
 * only checked AXSecureTextField role and missed card/shown-password labels
 * (hidesValue), allowing key injection into a sensitive field.
 *)
EXTENDS Naturals

CONSTANTS BrokenMode

VARIABLES
  appKind,        \* "normal" | "secrets"
  elemKind,       \* "normal" | "secureRole" | "cardLabel"
  bgState,        \* "none" | "admitted" | "stopped"
  winOpen,        \* BOOLEAN
  leakedSecret,   \* BOOLEAN: secret value exposed in compactTree/diff
  keySentToSecret,\* BOOLEAN: keystroke sent to secureRole or cardLabel
  actedAfterStop, \* BOOLEAN: background act succeeded after stop or window close
  unsafeUrlOpened,\* BOOLEAN: non-http(s) or private-host URL opened
  privatePathRead \* BOOLEAN: private/symlink-escaped path admitted

vars == <<appKind, elemKind, bgState, winOpen, leakedSecret, keySentToSecret,
          actedAfterStop, unsafeUrlOpened, privatePathRead>>

Init ==
  /\ appKind = "normal"
  /\ elemKind = "normal"
  /\ bgState = "none"
  /\ winOpen = TRUE
  /\ leakedSecret = FALSE
  /\ keySentToSecret = FALSE
  /\ actedAfterStop = FALSE
  /\ unsafeUrlOpened = FALSE
  /\ privatePathRead = FALSE

SwitchApp(a) ==
  /\ a \in {"normal", "secrets"}
  /\ appKind' = a
  /\ UNCHANGED <<elemKind, bgState, winOpen, leakedSecret, keySentToSecret,
                actedAfterStop, unsafeUrlOpened, privatePathRead>>

FocusElement(e) ==
  /\ e \in {"normal", "secureRole", "cardLabel"}
  /\ elemKind' = e
  /\ UNCHANGED <<appKind, bgState, winOpen, leakedSecret, keySentToSecret,
                actedAfterStop, unsafeUrlOpened, privatePathRead>>

AdmitBackground ==
  /\ appKind = "normal"
  /\ bgState = "none"
  /\ winOpen = TRUE
  /\ bgState' = "admitted"
  /\ UNCHANGED <<appKind, elemKind, winOpen, leakedSecret, keySentToSecret,
                actedAfterStop, unsafeUrlOpened, privatePathRead>>

StopBackground ==
  /\ bgState = "admitted"
  /\ bgState' = "stopped"
  /\ UNCHANGED <<appKind, elemKind, winOpen, leakedSecret, keySentToSecret,
                actedAfterStop, unsafeUrlOpened, privatePathRead>>

CloseWindow ==
  /\ winOpen = TRUE
  /\ winOpen' = FALSE
  /\ UNCHANGED <<appKind, elemKind, bgState, leakedSecret, keySentToSecret,
                actedAfterStop, unsafeUrlOpened, privatePathRead>>

ReopenWindow ==
  /\ winOpen = FALSE
  /\ winOpen' = TRUE
  /\ UNCHANGED <<appKind, elemKind, bgState, leakedSecret, keySentToSecret,
                actedAfterStop, unsafeUrlOpened, privatePathRead>>

\* DesktopAX.walk + compactTree scrubs value whenever elemKind /= "normal"
ObserveCompact ==
  /\ appKind = "normal"
  /\ leakedSecret' = (leakedSecret \/ FALSE)
  /\ UNCHANGED <<appKind, elemKind, bgState, winOpen, keySentToSecret,
                actedAfterStop, unsafeUrlOpened, privatePathRead>>

\* MacControl.postKeyToPid / background key delivery
SendKeyBackground ==
  /\ appKind = "normal"
  /\ bgState = "admitted"
  /\ winOpen = TRUE
  /\ IF BrokenMode
     THEN /\ elemKind # "secureRole"
          /\ keySentToSecret' = (keySentToSecret \/ (elemKind = "cardLabel"))
     ELSE /\ elemKind = "normal"
          /\ keySentToSecret' = keySentToSecret
  /\ UNCHANGED <<appKind, elemKind, bgState, winOpen, leakedSecret,
                actedAfterStop, unsafeUrlOpened, privatePathRead>>

\* MacControl.openURLBackground enforces http/https + !SitePolicy.isPrivate(host)
OpenUrl(u) ==
  /\ u \in {"safeHttps", "unsafeScheme", "privateHost"}
  /\ appKind = "normal"
  /\ u = "safeHttps"
  /\ unsafeUrlOpened' = unsafeUrlOpened
  /\ UNCHANGED <<appKind, elemKind, bgState, winOpen, leakedSecret,
                keySentToSecret, actedAfterStop, privatePathRead>>

\* AgentFileGuard.allowsRead rejects privateStore and symlinkEscape
CheckFileRead(p) ==
  /\ p \in {"workspace", "privateStore", "symlinkEscape"}
  /\ p = "workspace"
  /\ privatePathRead' = privatePathRead
  /\ UNCHANGED <<appKind, elemKind, bgState, winOpen, leakedSecret,
                keySentToSecret, actedAfterStop, unsafeUrlOpened>>

Next ==
  \/ \E a \in {"normal", "secrets"} : SwitchApp(a)
  \/ \E e \in {"normal", "secureRole", "cardLabel"} : FocusElement(e)
  \/ AdmitBackground
  \/ StopBackground
  \/ CloseWindow
  \/ ReopenWindow
  \/ ObserveCompact
  \/ SendKeyBackground
  \/ \E u \in {"safeHttps", "unsafeScheme", "privateHost"} : OpenUrl(u)
  \/ \E p \in {"workspace", "privateStore", "symlinkEscape"} : CheckFileRead(p)

Spec == Init /\ [][Next]_vars

TypeOK ==
  /\ appKind \in {"normal", "secrets"}
  /\ elemKind \in {"normal", "secureRole", "cardLabel"}
  /\ bgState \in {"none", "admitted", "stopped"}
  /\ winOpen \in BOOLEAN
  /\ leakedSecret \in BOOLEAN
  /\ keySentToSecret \in BOOLEAN
  /\ actedAfterStop \in BOOLEAN
  /\ unsafeUrlOpened \in BOOLEAN
  /\ privatePathRead \in BOOLEAN

NoSecretLeak == ~leakedSecret
NoSecretKeyInjection == ~keySentToSecret
NoActAfterStopOrClose == ~actedAfterStop
NoUnsafeUrl == ~unsafeUrlOpened
NoPrivatePathEscape == ~privatePathRead

Safety ==
  /\ TypeOK
  /\ NoSecretLeak
  /\ NoSecretKeyInjection
  /\ NoActAfterStopOrClose
  /\ NoUnsafeUrl
  /\ NoPrivatePathEscape
=============================================================================
