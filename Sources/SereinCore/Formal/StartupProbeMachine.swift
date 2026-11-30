import Foundation

/// Bounded exhaustive model check for startup CLI probe readiness (`StartupConnectionFixed.tla`),
/// verifying `ConnectionReadiness`, `SereinStatus.current`, and `SendReadiness` never flash
/// `.notConnected` or hold a message as `.holdNoAI` while startup probing is active.
enum StartupProbeMachine {
  enum ProbePhase: String, Encodable, Equatable {
    case idle, probing, foundReady, foundNone
  }

  enum MessageState: String, Encodable, Equatable {
    case none, waitingProbe, heldNoAI, sent
  }

  struct State: Encodable, Equatable {
    var hasCLI: Bool
    var probe: ProbePhase
    var messageState: MessageState

    var readiness: ConnectionReadiness {
      ConnectionReadiness.resolve(
        hasReadyProvider: probe == .foundReady,
        startupProbing: probe == .probing)
    }

    var uiStatus: SereinStatus {
      SereinStatus.current(
        needsYou: false,
        connected: readiness == .connected,
        checking: readiness == .checking,
        online: true,
        paused: false,
        replying: false,
        working: 0,
        unread: false)
    }
  }

  static var machine: FormalMachine<State> {
    FormalMachine(
      name: "startup-probe",
      bounds: "2 hasCLI values, 4 probe phases, 4 message states",
      start: State(hasCLI: false, probe: .idle, messageState: .none),
      steps: { state in
        var out: [FormalMachine<State>.Step] = []
        if state.probe == .idle {
          for hasCLI in [true, false] {
            var next = state
            next.hasCLI = hasCLI
            next.probe = .probing
            out.append(("start-probe(hasCLI=\(hasCLI))", next))
          }
          return out
        }
        if state.messageState == .none {
          var next = state
          switch SendReadiness.resolve(readiness: state.readiness) {
          case .sendNow: next.messageState = .sent
          case .waitForStartupProbe: next.messageState = .waitingProbe
          case .holdNoAI: next.messageState = .heldNoAI
          }
          out.append(("user-sends", next))
        }
        if state.probe == .probing {
          var next = state
          if state.hasCLI {
            next.probe = .foundReady
            if next.messageState == .waitingProbe { next.messageState = .sent }
            out.append(("probe-finds-cli", next))
          } else {
            next.probe = .foundNone
            if next.messageState == .waitingProbe { next.messageState = .heldNoAI }
            out.append(("probe-finds-none", next))
          }
        }
        if state.probe == .foundNone {
          var next = state
          next.hasCLI = true
          next.probe = .foundReady
          if next.messageState == .heldNoAI { next.messageState = .sent }
          out.append(("user-connects-cli", next))
        }
        return out
      },
      invariants: [
        ("NoFalseDisconnectFlash", { state in
          state.probe != .probing || state.uiStatus != .notConnected
        }),
        ("NoFalseHeldNoAI", { state in
          state.probe != .probing || state.messageState != .heldNoAI
        }),
        ("TruthAfterProbe", { state in
          let readyOK = state.probe != .foundReady || state.uiStatus == .ready
          let noneOK = state.probe != .foundNone || state.uiStatus == .notConnected
          return readyOK && noneOK
        }),
      ],
      eventually: [
        ("EventuallyReadyOrPrompted", { state in
          state.probe == .foundReady || state.probe == .foundNone
        }),
      ]
    )
  }
}
