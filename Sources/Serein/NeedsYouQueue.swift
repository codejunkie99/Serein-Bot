import AppKit
import SereinCore
import SwiftUI

/// Narrow right-pane Agent Inbox listing what needs the person, what is running, and what recently
/// finished, with an Approval Gates payload preview supporting ⌘↵ approve.
struct NeedsYouQueueView: View {
  @ObservedObject var relay: RelayOrchestrator
  @ObservedObject var takeoverCards: TakeoverCards
  @ObservedObject private var sessions = SereinSessions.shared
  @ObservedObject private var externalStore = ExternalSessionStore.shared
  @ObservedObject private var finishCenter = FinishNoticeCenter.shared
  @ObservedObject private var swarms = SwarmBoards.shared
  @Environment(\.palette) private var p
  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.sereinReducedEffects) private var previewReducedEffects

  let onClose: (() -> Void)?
  @State private var previewItem: InboxPreviewItem?
  @State private var openedAt = Date()

  private var reduceMotion: Bool { systemReduceMotion || previewReducedEffects }

  init(relay: RelayOrchestrator, takeoverCards: TakeoverCards, onClose: (() -> Void)? = nil) {
    self.relay = relay
    self.takeoverCards = takeoverCards
    self.onClose = onClose
  }

  // MARK: - Derived Sections

  private var waitingSessions: [ExternalSession] {
    externalStore.sessions.filter { $0.state == .needsUser }
  }

  private var runningEntries: [SereinSessionList.Entry] {
    sessions.entries.filter { $0.state == .working }
  }

  private var activeSwarms: [SwarmBoard] {
    swarms.live.values
      .filter { !$0.finished }
      .sorted { $0.id < $1.id }
  }

  private var doneEntries: [SereinSessionList.Entry] {
    sessions.entries.filter { $0.state == .finished }
  }

  private var needsYouCount: Int {
    relay.approvals.count + relay.questionForms.count + waitingSessions.count + takeoverCards.open.count
  }

  private var runningCount: Int {
    runningEntries.count + activeSwarms.count
  }

  private var awayHeaderText: String {
    if let leftAt = RelayController.leftAt,
       let words = AwaySummary.awayWords(from: leftAt, to: openedAt) {
      return "Away \(words)"
    }
    if needsYouCount > 0 {
      return "\(needsYouCount) waiting"
    }
    if runningCount > 0 {
      return "\(runningCount) running"
    }
    return "All caught up"
  }

  // MARK: - Body

  var body: some View {
    VStack(spacing: 0) {
      awaySummaryHeader
      Rectangle().fill(p.line).frame(height: UIStyle.hairline)

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          if needsYouCount > 0 {
            needsYouSection
          }
          if runningCount > 0 {
            runningSection
          }
          if !finishCenter.stack.notices.isEmpty || !doneEntries.isEmpty {
            doneSection
          }
          if needsYouCount == 0 && runningCount == 0 && finishCenter.stack.notices.isEmpty && doneEntries.isEmpty {
            emptyState
          }
        }
        .padding(12)
      }
      .scrollIndicators(.never)
    }
    .frame(width: UIStyle.wide(296))
    .frame(maxHeight: .infinity)
    .background(p.background)
    .overlay(alignment: .leading) {
      Rectangle().fill(p.line).frame(width: UIStyle.hairline)
    }
    .overlay {
      if let item = previewItem {
        ApprovalGatePreviewOverlay(
          item: item,
          onDismiss: {
            withAnimation(reduceMotion ? nil : AffectMotion.fade) {
              previewItem = nil
            }
          }
        )
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
      }
    }
    .onAppear {
      openedAt = Date()
      sessions.attach(relay: relay)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Agent Inbox")
  }

  // MARK: - Header

  private var awaySummaryHeader: some View {
    HStack(spacing: 8) {
      Circle()
        .fill(needsYouCount > 0 ? p.warning : (runningCount > 0 ? p.accent : p.success))
        .frame(width: 7, height: 7)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 1) {
        Text("Agent Inbox")
          .font(AssistantType.name)
          .foregroundStyle(p.ink)
        Text(verbatim: awayHeaderText)
          .font(AssistantType.meta)
          .foregroundStyle(p.secondary)
          .lineLimit(1)
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      if let onClose {
        Button(action: onClose) {
          InterfaceIcon(systemName: "xmark", size: 11)
            .foregroundStyle(p.secondary)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(AssistantPressStyle())
        .help("Close Agent Inbox")
        .accessibilityLabel("Close Agent Inbox")
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
  }

  // MARK: - Sections

  private var needsYouSection: some View {
    InboxSection(title: AwaySummary.Kind.needsYou.title, count: needsYouCount) {
      ForEach(relay.approvals) { approval in
        InboxApprovalRow(approval: approval) {
          openPreview(.approval(approval))
        }
      }
      ForEach(relay.questionForms) { form in
        InboxQuestionRow(form: form) {
          openPreview(.question(form))
        }
      }
      ForEach(waitingSessions, id: \.id) { session in
        InboxWaitingCardRow(session: session) {
          openPreview(.waiting(session))
        }
      }
      ForEach(takeoverCards.open) { card in
        InboxTakeoverRow(
          card: card,
          onTakeOver: { takeoverCards.takeControl(card.id) },
          onPreview: { openPreview(.takeover(card, onTakeOver: { takeoverCards.takeControl(card.id) })) }
        )
      }
    }
  }

  private var runningSection: some View {
    InboxSection(title: "Running", count: runningCount) {
      ForEach(activeSwarms, id: \.id) { board in
        InboxSwarmRow(board: board) {
          swarms.open = board.link
        }
      }
      ForEach(runningEntries) { entry in
        InboxRunningRow(entry: entry) {
          openPreview(.session(entry, session: externalSession(for: entry), agent: relay.agent))
        }
      }
    }
  }

  private var doneSection: some View {
    let totalDone = finishCenter.stack.notices.count + doneEntries.count
    return InboxSection(title: AwaySummary.Kind.done.title, count: totalDone) {
      ForEach(finishCenter.stack.notices) { entry in
        InboxFinishNoticeRow(
          notice: entry.notice,
          onOpen: { finishCenter.open(entry.notice) },
          onPreview: { openPreview(.finish(entry.notice, onOpen: { finishCenter.open(entry.notice) })) }
        )
      }
      ForEach(doneEntries) { entry in
        InboxDoneRow(entry: entry) {
          openPreview(.session(entry, session: externalSession(for: entry), agent: relay.agent))
        }
      }
    }
  }

  private var emptyState: some View {
    VStack(spacing: 6) {
      InterfaceIcon(systemName: "tray", size: 20)
        .foregroundStyle(p.faint)
      Text("Nothing waiting")
        .font(AssistantType.name)
        .foregroundStyle(p.secondary)
      Text("Approvals, takeovers, and finished runs appear here.")
        .font(AssistantType.meta)
        .foregroundStyle(p.faint)
        .multilineTextAlignment(.center)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 32)
    .padding(.horizontal, 12)
  }

  private func externalSession(for entry: SereinSessionList.Entry) -> ExternalSession? {
    guard entry.outside else { return nil }
    return externalStore.sessions.first { $0.id == entry.sourceID }
  }

  private func openPreview(_ item: InboxPreviewItem) {
    withAnimation(reduceMotion ? nil : AffectMotion.fade) {
      previewItem = item
    }
  }
}

// MARK: - Section Container

private struct InboxSection<Content: View>: View {
  let title: String
  let count: Int
  @ViewBuilder let content: () -> Content
  @Environment(\.palette) private var p

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Text(title)
          .font(UIStyle.font(11.5, weight: .semibold))
          .foregroundStyle(p.secondary)
          .textCase(.uppercase)
        Text("\(count)")
          .font(AssistantType.figures)
          .foregroundStyle(p.faint)
        Spacer(minLength: 4)
      }
      .padding(.horizontal, 4)

      VStack(alignment: .leading, spacing: 4) {
        content()
      }
    }
  }
}

// MARK: - Rows

private struct InboxApprovalRow: View {
  let approval: RelayOrchestrator.Approval
  let onSelect: () -> Void
  @Environment(\.palette) private var p

  var body: some View {
    Button(action: onSelect) {
      HStack(alignment: .top, spacing: 8) {
        Circle()
          .fill(p.warning)
          .frame(width: 7, height: 7)
          .padding(.top, 5)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: approval.title)
            .font(AssistantType.name)
            .foregroundStyle(p.ink)
            .lineLimit(1)
          Text(verbatim: approval.app ?? approval.site ?? approval.detail)
            .font(AssistantType.meta)
            .foregroundStyle(p.secondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        Text("⌘↵")
          .font(AssistantType.figures)
          .foregroundStyle(p.faint)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 7)
      .background(p.track, in: RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous))
      .contentShape(Rectangle())
    }
    .buttonStyle(AssistantPressStyle())
    .help("Preview approval gate")
  }
}

private struct InboxQuestionRow: View {
  let form: RelayOrchestrator.QuestionForm
  let onSelect: () -> Void
  @Environment(\.palette) private var p

  var body: some View {
    Button(action: onSelect) {
      HStack(alignment: .top, spacing: 8) {
        Circle()
          .strokeBorder(p.warning, lineWidth: 2)
          .frame(width: 8, height: 8)
          .padding(.top, 5)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: form.title)
            .font(AssistantType.name)
            .foregroundStyle(p.ink)
            .lineLimit(1)
          if let first = form.questions.first {
            Text(verbatim: first.label)
              .font(AssistantType.meta)
              .foregroundStyle(p.secondary)
              .lineLimit(1)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        InterfaceIcon(systemName: "chevron.right", size: 10)
          .foregroundStyle(p.faint)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 7)
      .background(p.track, in: RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous))
      .contentShape(Rectangle())
    }
    .buttonStyle(AssistantPressStyle())
  }
}

private struct InboxWaitingCardRow: View {
  let session: ExternalSession
  let onSelect: () -> Void
  @Environment(\.palette) private var p

  var body: some View {
    Button(action: onSelect) {
      HStack(alignment: .top, spacing: 8) {
        InterfaceIcon(systemName: "terminal", size: 11)
          .foregroundStyle(p.warning)
          .padding(.top, 3)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: session.title)
            .font(AssistantType.name)
            .foregroundStyle(p.ink)
            .lineLimit(1)
          Text(verbatim: session.driver.displayName)
            .font(AssistantType.meta)
            .foregroundStyle(p.secondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        InterfaceIcon(systemName: "chevron.right", size: 10)
          .foregroundStyle(p.faint)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 7)
      .background(p.track, in: RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous))
      .contentShape(Rectangle())
    }
    .buttonStyle(AssistantPressStyle())
    .help("Preview waiting session")
  }
}

private struct InboxTakeoverRow: View {
  let card: TakeoverCards.Card
  let onTakeOver: () -> Void
  let onPreview: () -> Void
  @Environment(\.palette) private var p

  var body: some View {
    HStack(spacing: 8) {
      Button(action: onPreview) {
        HStack(alignment: .top, spacing: 8) {
          InterfaceIcon(systemName: "hand.raised", size: 11)
            .foregroundStyle(p.warning)
            .padding(.top, 3)
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: card.host)
              .font(AssistantType.name)
              .foregroundStyle(p.ink)
              .lineLimit(1)
            if !card.reason.isEmpty {
              Text(verbatim: card.reason)
                .font(AssistantType.meta)
                .foregroundStyle(p.secondary)
                .lineLimit(1)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(AssistantPressStyle())

      Button(action: onTakeOver) {
        Text(card.holder == .person ? "Held" : "Take over")
          .font(UIStyle.font(11, weight: .medium))
          .foregroundStyle(card.holder == .person ? p.secondary : p.accent)
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(p.raised, in: Capsule())
      }
      .buttonStyle(AssistantPressStyle())
      .disabled(card.holder == .person)
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 7)
    .background(p.track, in: RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous))
  }
}

private struct InboxSwarmRow: View {
  let board: SwarmBoard
  let onOpen: () -> Void
  @Environment(\.palette) private var p

  var body: some View {
    Button(action: onOpen) {
      HStack(spacing: 8) {
        ThinkingLoader(settled: false, size: 12, color: p.accent)
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: board.goal.isEmpty ? "Relay Swarm" : board.goal)
            .font(AssistantType.name)
            .foregroundStyle(p.ink)
            .lineLimit(1)
          Text(verbatim: board.countLine)
            .font(AssistantType.meta)
            .foregroundStyle(p.secondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        InterfaceIcon(systemName: "arrow.up.right", size: 10)
          .foregroundStyle(p.faint)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 7)
      .background(p.track, in: RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous))
      .contentShape(Rectangle())
    }
    .buttonStyle(AssistantPressStyle())
  }
}

private struct InboxRunningRow: View {
  let entry: SereinSessionList.Entry
  let onSelect: () -> Void
  @Environment(\.palette) private var p

  var body: some View {
    Button(action: onSelect) {
      HStack(spacing: 8) {
        ThinkingLoader(settled: false, size: 12, color: p.accent)
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: entry.title)
            .font(AssistantType.name)
            .foregroundStyle(p.ink)
            .lineLimit(1)
          if let subtitle = entry.place ?? entry.detail {
            Text(verbatim: subtitle)
              .font(AssistantType.meta)
              .foregroundStyle(p.secondary)
              .lineLimit(1)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 7)
      .background(p.track, in: RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous))
      .contentShape(Rectangle())
    }
    .buttonStyle(AssistantPressStyle())
  }
}

private struct InboxFinishNoticeRow: View {
  let notice: FinishNotice
  let onOpen: () -> Void
  let onPreview: () -> Void
  @Environment(\.palette) private var p

  var body: some View {
    HStack(spacing: 8) {
      Button(action: onPreview) {
        HStack(spacing: 8) {
          ThinkingLoader(settled: true, size: 12, color: p.success)
          VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: notice.who)
              .font(AssistantType.name)
              .foregroundStyle(p.ink)
              .lineLimit(1)
            Text(verbatim: notice.summary)
              .font(AssistantType.meta)
              .foregroundStyle(p.secondary)
              .lineLimit(1)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(AssistantPressStyle())

      Button("Open", action: onOpen)
        .font(UIStyle.font(11, weight: .medium))
        .foregroundStyle(p.accent)
        .buttonStyle(AssistantPressStyle())
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 7)
    .background(p.track, in: RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous))
  }
}

private struct InboxDoneRow: View {
  let entry: SereinSessionList.Entry
  let onSelect: () -> Void
  @Environment(\.palette) private var p

  var body: some View {
    Button(action: onSelect) {
      HStack(spacing: 8) {
        ThinkingLoader(settled: true, size: 12, color: p.success)
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: entry.title)
            .font(AssistantType.name)
            .foregroundStyle(p.secondary)
            .lineLimit(1)
          if let subtitle = entry.place ?? entry.detail {
            Text(verbatim: subtitle)
              .font(AssistantType.meta)
              .foregroundStyle(p.faint)
              .lineLimit(1)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
      .contentShape(Rectangle())
    }
    .buttonStyle(AssistantPressStyle())
  }
}

// MARK: - Approval Gates Payload Preview

private enum InboxPreviewItem: Identifiable {
  case approval(RelayOrchestrator.Approval)
  case question(RelayOrchestrator.QuestionForm)
  case waiting(ExternalSession)
  case takeover(TakeoverCards.Card, onTakeOver: () -> Void)
  case finish(FinishNotice, onOpen: () -> Void)
  case session(SereinSessionList.Entry, session: ExternalSession?, agent: AgentModel)

  var id: String {
    switch self {
    case .approval(let a): return "approval-\(a.id)"
    case .question(let q): return "question-\(q.id)"
    case .waiting(let s): return "waiting-\(s.id)"
    case .takeover(let c, _): return "takeover-\(c.id)"
    case .finish(let n, _): return "finish-\(n.id)"
    case .session(let e, _, _): return "session-\(e.id)"
    }
  }
}

private struct ApprovalGatePreviewOverlay: View {
  let item: InboxPreviewItem
  let onDismiss: () -> Void
  @Environment(\.palette) private var p
  @FocusState private var previewFocused: Bool

  var body: some View {
    ZStack {
      p.background.opacity(0.86)
        .ignoresSafeArea()
        .onTapGesture(perform: onDismiss)

      VStack(alignment: .leading, spacing: 12) {
        header
        payloadBody
        actions
      }
      .padding(14)
      .background(p.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .strokeBorder(p.borderStrong, lineWidth: UIStyle.hairline)
      )
      .shadow(color: p.cardShadow, radius: 14, y: 6)
      .padding(10)
    }
    .focusable()
    .focusEffectDisabled()
    .focused($previewFocused)
    .onExitCommand(perform: onDismiss)
    .onAppear { previewFocused = true }
  }

  private var header: some View {
    HStack(alignment: .top, spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: badgeLabel)
          .font(UIStyle.font(10.5, weight: .semibold))
          .foregroundStyle(p.warning)
          .textCase(.uppercase)
        Text(verbatim: titleText)
          .font(AssistantType.name)
          .foregroundStyle(p.ink)
          .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      Button(action: onDismiss) {
        InterfaceIcon(systemName: "xmark", size: 11)
          .foregroundStyle(p.secondary)
          .frame(width: 24, height: 24)
          .contentShape(Rectangle())
      }
      .buttonStyle(AssistantPressStyle())
      .accessibilityLabel("Close preview")
    }
  }

  private var payloadBody: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 8) {
        if let summary = summaryText, !summary.isEmpty {
          Text(verbatim: summary)
            .font(AssistantType.meta)
            .foregroundStyle(p.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        if let payload = payloadText, !payload.isEmpty {
          Text(verbatim: payload)
            .font(UIStyle.mono(11))
            .foregroundStyle(p.ink)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(p.track, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
      }
    }
    .frame(maxHeight: 220)
  }

  private var actions: some View {
    HStack(spacing: 8) {
      if let declineLabel {
        Button(declineLabel) {
          performDecline()
          onDismiss()
        }
        .buttonStyle(AssistantPressStyle())
        .font(AssistantType.meta)
        .foregroundStyle(p.secondary)
      }
      Spacer(minLength: 4)
      Button {
        performPrimary()
        onDismiss()
      } label: {
        HStack(spacing: 5) {
          Text(primaryLabel)
            .font(UIStyle.font(12, weight: .semibold))
          Text("⌘↵")
            .font(AssistantType.figures)
            .opacity(0.8)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(p.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .foregroundStyle(Color.white)
      }
      .buttonStyle(AssistantPressStyle())
      .keyboardShortcut(.return, modifiers: .command)
    }
  }

  private var badgeLabel: String {
    switch item {
    case .approval: return "Approval Gate"
    case .question: return "Question"
    case .waiting: return "Waiting Session"
    case .takeover: return "Browser Takeover"
    case .finish: return "Finished"
    case .session: return "Session"
    }
  }

  private var titleText: String {
    switch item {
    case .approval(let a): return a.title
    case .question(let q): return q.title
    case .waiting(let s): return s.title
    case .takeover(let c, _): return "Needs you on \(c.host)"
    case .finish(let n, _): return n.who
    case .session(let e, _, _): return e.title
    }
  }

  private var summaryText: String? {
    switch item {
    case .approval(let a): return a.detail
    case .question(let q): return q.questions.map(\.label).joined(separator: "\n")
    case .waiting(let s): return "\(s.driver.displayName) · \(s.cwd)"
    case .takeover(let c, _): return c.reason
    case .finish(let n, _): return n.summary
    case .session(let e, _, _): return e.place ?? e.detail
    }
  }

  private var payloadText: String? {
    switch item {
    case .approval(let a):
      var parts: [String] = []
      if let app = a.app { parts.append("App: \(app)") }
      if let site = a.site { parts.append("Site: \(site)") }
      if let more = a.more, !more.isEmpty { parts.append(more) }
      return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    case .question(let q):
      let choices = q.questions.flatMap(\.choices)
      return choices.isEmpty ? nil : choices.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    case .waiting(let s):
      return s.log.map { "Log: \($0)" }
    case .takeover(let c, _):
      return "Tab ID: \(c.tab.id)\nHost: \(c.host)"
    case .finish, .session:
      return nil
    }
  }

  private var primaryLabel: String {
    switch item {
    case .approval(let a): return a.button
    case .question: return "Close"
    case .waiting: return "Open App"
    case .takeover(let c, _): return c.holder == .person ? "Held" : "Take over"
    case .finish: return "Open"
    case .session: return "Open"
    }
  }

  private var declineLabel: String? {
    switch item {
    case .approval(let a): return a.decline
    default: return nil
    }
  }

  private func performPrimary() {
    switch item {
    case .approval(let a):
      a.answer(.yes)
      AffectAnnouncement.post("Approved \(a.title)")
    case .question:
      break
    case .waiting(let s):
      AgentsCard.reveal(s)
    case .takeover(let c, let onTakeOver):
      if c.holder != .person { onTakeOver() }
    case .finish(_, let onOpen):
      onOpen()
    case .session(let e, let session, let agent):
      if e.outside, let session, let link = SessionOpen.link(for: session) {
        agent.openLinked(link, lastActive: session.updatedAt)
      } else if let thread = agent.openThreadItem(e.sourceID) {
        SereinRouter.direct { agent.openConversation(thread) }
      } else {
        SereinRouter.open(threadID: e.sourceID)
      }
    }
  }

  private func performDecline() {
    if case .approval(let a) = item {
      a.answer(.no)
      AffectAnnouncement.post("Declined \(a.title)")
    }
  }
}
