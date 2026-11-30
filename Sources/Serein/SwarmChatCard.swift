import SereinCore
import SwiftUI

/// Frameless inline chat view for a multi-model team (`swarm_start` / `peer_swarm`):
/// `[3x3 dot grid] Made a team of N  1s ⌄` above up to 4 live worker rows showing a thin
/// spinner (or check), colored two-dot provider avatar, bold model name, and muted task brief,
/// with a soft vertical fade on the last visible row when additional workers sit below.
struct SwarmChatCard: View {
  let link: SwarmLink
  let library: Library
  var fallbackLine: String? = nil
  var onOpenBoard: (() -> Void)? = nil

  @ObservedObject private var boards = SwarmBoards.shared
  @State private var expanded: Bool? = nil
  @Environment(\.palette) private var p
  @Environment(\.reducesMotion) private var reduceMotion

  var body: some View {
    let board = boards.board(link, library: library)
    let workers = Self.orderedWorkers(board)
    let isSettled = Self.isSettled(board: board, workers: workers)
    let isOpen = expanded ?? !isSettled

    VStack(alignment: .leading, spacing: 6) {
      headerRow(board: board, workers: workers, isSettled: isSettled, isOpen: isOpen)

      if isOpen, !workers.isEmpty {
        let visible = Array(workers.prefix(4))
        let hasOverflow = workers.count > visible.count
        VStack(alignment: .leading, spacing: 4) {
          ForEach(Array(visible.enumerated()), id: \.element.name) { idx, member in
            let fadeRow = hasOverflow && idx == visible.count - 1
            workerRow(member)
              .opacity(fadeRow ? 0.42 : 1.0)
          }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: openBoard)
        .transition(Motion.arrival(reduceMotion))
      }
    }
    .animation(reduceMotion ? nil : AffectMotion.morph, value: isOpen)
    .animation(reduceMotion ? nil : AffectMotion.morph, value: isSettled)
    .frame(maxWidth: AssistantMetrics.replyMax, alignment: .leading)
    .accessibilityElement(children: .contain)
  }

  // MARK: - Header

  private func headerRow(
    board: SwarmBoard?,
    workers: [SwarmBoard.Member],
    isSettled: Bool,
    isOpen: Bool
  ) -> some View {
    let total = max(workers.count, 1)
    let title: String = {
      if workers.isEmpty, let fallback = fallbackLine, !fallback.isEmpty { return fallback }
      return "Made a team of \(total)"
    }()
    let startDate = Self.earliestStart(board: board, workers: workers)

    return HStack(spacing: 8) {
      Button {
        withAnimation(Motion.swapping(reduceMotion)) { expanded = !isOpen }
      } label: {
        HStack(spacing: 8) {
          SwarmDotGrid(moving: !isSettled)
            .frame(width: 14, height: 14)

          Text(verbatim: title)
            .font(AssistantType.name)
            .foregroundStyle(p.ink)
            .lineLimit(1)

          if isSettled {
            Text(verbatim: Self.formatDuration(Self.totalElapsed(board: board, workers: workers)))
              .font(AssistantType.figures)
              .monospacedDigit()
              .foregroundStyle(p.secondary)
          } else {
            TimelineView(.periodic(from: startDate, by: 1.0)) { moment in
              let seconds = max(0, moment.date.timeIntervalSince(startDate))
              Text(verbatim: Self.formatDuration(seconds))
                .font(AssistantType.figures)
                .monospacedDigit()
                .foregroundStyle(p.secondary)
            }
          }

          Image(systemName: isOpen ? "chevron.down" : "chevron.right")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(p.faint)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(AssistantPressStyle())
      .accessibilityHint(isOpen ? "Collapses the team list" : "Shows the team list")

      if isOpen || isSettled {
        Button(action: openBoard) {
          Text("Board ›")
            .font(AssistantType.meta)
            .foregroundStyle(p.faint)
        }
        .buttonStyle(AssistantPressStyle())
        .accessibilityLabel("Open team board")
      }
    }
    .frame(height: 24, alignment: .leading)
  }

  // MARK: - Worker Row

  private func workerRow(_ member: SwarmBoard.Member) -> some View {
    let displayName = Self.displayName(for: member)
    let brief = Self.briefLine(for: member)

    return HStack(spacing: 8) {
      stateGlyph(member.state)
        .frame(width: 14, height: 14)

      ProviderFaceDot(provider: member.agent ?? member.model ?? member.name)

      Text(verbatim: displayName)
        .font(AssistantType.name)
        .foregroundStyle(p.ink)
        .lineLimit(1)

      if !brief.isEmpty {
        Text(verbatim: brief)
          .font(AssistantType.body)
          .foregroundStyle(p.secondary)
          .lineLimit(1)
          .truncationMode(.tail)
      }
    }
    .frame(height: 24, alignment: .leading)
  }

  @ViewBuilder
  private func stateGlyph(_ state: SwarmMemberState) -> some View {
    switch state {
    case .working:
      SpinningRing(color: p.secondary, reduceMotion: reduceMotion)
    case .waiting:
      Circle()
        .strokeBorder(p.faint, lineWidth: 1.4)
        .frame(width: 9, height: 9)
    case .stalled, .retrying:
      Circle()
        .fill(p.warning)
        .frame(width: 7, height: 7)
    case .done:
      InterfaceIcon(systemName: "checkmark", size: 9)
        .foregroundStyle(p.success)
    case .stopped:
      InterfaceIcon(systemName: "xmark", size: 9)
        .foregroundStyle(p.danger)
    }
  }

  // MARK: - Helpers

  private func openBoard() {
    if let onOpenBoard {
      onOpenBoard()
    } else {
      boards.open = link
    }
  }

  private static func displayName(for member: SwarmBoard.Member) -> String {
    if let agent = member.agent, !agent.isEmpty {
      // Collapse "Claude Code" -> "Claude" for crisp inline team rows.
      if agent.lowercased().hasPrefix("claude") { return "Claude" }
      return agent
    }
    return member.name
  }

  private static func briefLine(for member: SwarmBoard.Member) -> String {
    let raw = (member.task ?? member.reason ?? "")
      .replacingOccurrences(of: "\n", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if !raw.isEmpty { return raw }
    return member.model ?? ""
  }

  private static func orderedWorkers(_ board: SwarmBoard?) -> [SwarmBoard.Member] {
    guard let board else { return [] }
    return board.members.values
      .filter { $0.parent != nil || $0.role != .coordinator }
      .sorted { $0.joined < $1.joined }
  }

  private static func isSettled(board: SwarmBoard?, workers: [SwarmBoard.Member]) -> Bool {
    guard let board else { return true }
    if board.finished { return true }
    guard !workers.isEmpty else { return false }
    return workers.allSatisfy(\.state.settled)
  }

  private static func earliestStart(board: SwarmBoard?, workers: [SwarmBoard.Member]) -> Date {
    workers.compactMap(\.startedAt).min() ?? board?.posts.first?.createdAt ?? Date()
  }

  private static func totalElapsed(board: SwarmBoard?, workers: [SwarmBoard.Member]) -> TimeInterval {
    if let board, let lead = board.lead {
      let branch = board.branchElapsed(for: lead.name)
      if branch > 0 { return branch }
    }
    let starts = workers.compactMap(\.startedAt)
    guard let earliest = starts.min() else { return 0 }
    let ends = workers.compactMap { $0.endedAt ?? ($0.state.settled ? $0.lastActivityAt : nil) }
    guard let latest = ends.max() else { return 0 }
    return max(0, latest.timeIntervalSince(earliest))
  }

  static func formatDuration(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds.rounded(.down)))
    if total < 60 { return "\(total)s" }
    let minutes = total / 60
    let rem = total % 60
    if minutes < 60 { return String(format: "%dm %02ds", minutes, rem) }
    let hours = minutes / 60
    let remMinutes = minutes % 60
    return String(format: "%dh %02dm", hours, remMinutes)
  }
}

/// Colored circular two-eye provider avatar badge (Claude terracotta, Codex charcoal, Gemini blue,
/// Pi sage, Grok slate, OpenCode indigo).
private struct ProviderFaceDot: View {
  let provider: String

  private var fillColor: Color {
    let lower = provider.lowercased()
    if lower.contains("claude") { return Color(red: 0.72, green: 0.29, blue: 0.08) }
    if lower.contains("codex") || lower.contains("openai") || lower.contains("gpt") {
      return Color(red: 0.12, green: 0.12, blue: 0.13)
    }
    if lower.contains("gemini") { return Color(red: 0.18, green: 0.45, blue: 0.78) }
    if lower.contains("pi") { return Color(red: 0.55, green: 0.71, blue: 0.67) }
    if lower.contains("grok") { return Color(red: 0.24, green: 0.24, blue: 0.27) }
    if lower.contains("opencode") { return Color(red: 0.42, green: 0.36, blue: 0.82) }
    if lower.contains("cursor") { return Color(red: 0.16, green: 0.44, blue: 0.60) }
    return Color(red: 0.32, green: 0.48, blue: 0.88)
  }

  var body: some View {
    ZStack {
      Circle().fill(fillColor)
      HStack(spacing: 2.5) {
        Circle().fill(Color.white.opacity(0.95)).frame(width: 2.2, height: 2.2)
        Circle().fill(Color.white.opacity(0.95)).frame(width: 2.2, height: 2.2)
      }
    }
    .frame(width: 15, height: 15)
    .accessibilityHidden(true)
  }
}

/// Signature 3x3 blue dot grid animated while the team works.
private struct SwarmDotGrid: View {
  let moving: Bool
  @Environment(\.palette) private var p
  @Environment(\.reducesMotion) private var reduce

  var body: some View {
    TimelineView(.animation(minimumInterval: 0.15, paused: !moving || reduce)) { moment in
      let beat = Int(moment.date.timeIntervalSinceReferenceDate / 0.15)
      VStack(spacing: 1.8) {
        ForEach(0..<3, id: \.self) { row in
          HStack(spacing: 1.8) {
            ForEach(0..<3, id: \.self) { col in
              let lit = !moving || reduce || (beat + row * 2 + col) % 5 < 2
              RoundedRectangle(cornerRadius: 0.8)
                .fill(p.accent)
                .opacity(lit ? 1 : 0.32)
                .frame(width: 2.8, height: 2.8)
            }
          }
        }
      }
    }
    .accessibilityHidden(true)
  }
}

private struct SpinningRing: View {
  let color: Color
  let reduceMotion: Bool

  var body: some View {
    if reduceMotion {
      Circle()
        .trim(from: 0, to: 0.72)
        .stroke(color, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
        .frame(width: 10.5, height: 10.5)
    } else {
      TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
        let angle = Angle.degrees(timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9 * 360.0)
        Circle()
          .trim(from: 0, to: 0.72)
          .stroke(color, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
          .frame(width: 10.5, height: 10.5)
          .rotationEffect(angle)
      }
    }
  }
}
