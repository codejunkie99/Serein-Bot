import SereinCore
import SwiftUI

/// Live chat card for a swarm: shows up to 4 active/recent bot rows with spinning rings,
/// accent status shimmer, and 1s-ticking elapsed times while running, then morphs to a single
/// settled summary line when all bots finish.
struct SwarmChatCard: View {
  let link: SwarmLink
  let library: Library
  var fallbackLine: String? = nil
  var onOpenBoard: (() -> Void)? = nil

  @ObservedObject private var boards = SwarmBoards.shared
  @Environment(\.palette) private var p
  @Environment(\.reducesMotion) private var reduceMotion

  var body: some View {
    let board = boards.board(link, library: library)
    let workers = Self.orderedWorkers(board)
    let isSettled = Self.isSettled(board: board, workers: workers)

    Group {
      if isSettled {
        settledView(board: board, workers: workers)
          .morphTransition(reduceMotion: reduceMotion)
      } else {
        runningView(board: board, workers: workers)
          .morphTransition(reduceMotion: reduceMotion)
      }
    }
    .animation(reduceMotion ? nil : AffectMotion.morph, value: isSettled)
    .frame(maxWidth: AssistantMetrics.cardWide, alignment: .leading)
  }

  // MARK: - Running

  private func runningView(board: SwarmBoard?, workers: [SwarmBoard.Member]) -> some View {
    let workingCount = workers.filter { $0.state == .working || $0.state == .retrying }.count
    let visible = Array(workers.prefix(4))
    let overflow = max(0, workers.count - visible.count)

    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Circle()
          .fill(p.accent)
          .frame(width: 7, height: 7)
          .accessibilityHidden(true)

        HStack(spacing: 0) {
          Text("Swarm · ")
          Text("\(workingCount)")
            .contentTransition(.numericText())
            .animation(reduceMotion ? nil : AffectMotion.numberRoll, value: workingCount)
          Text(" working")
        }
        .font(AssistantType.name)
        .foregroundStyle(p.ink)
        .lineLimit(1)

        Spacer(minLength: 8)

        Button(action: openBoard) {
          HStack(spacing: 3) {
            Text("Open board")
            Text("›")
          }
          .font(AssistantType.meta)
          .foregroundStyle(p.accent)
        }
        .buttonStyle(AssistantPressStyle())
        .accessibilityLabel("Open swarm board")
      }
      .padding(.bottom, 2)

      VStack(alignment: .leading, spacing: 0) {
        ForEach(visible, id: \.name) { member in
          workerRow(member)
        }
      }

      if overflow > 0 {
        Button(action: openBoard) {
          Text("+\(overflow) more")
            .font(AssistantType.meta)
            .foregroundStyle(p.secondary)
            .padding(.top, 2)
        }
        .buttonStyle(AssistantPressStyle())
      }
    }
    .padding(12)
    .background(p.card, in: RoundedRectangle(cornerRadius: AssistantMetrics.bannerRadius, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: AssistantMetrics.bannerRadius, style: .continuous)
        .strokeBorder(p.line, lineWidth: 1)
    )
    .accessibilityElement(children: .contain)
  }

  private func workerRow(_ member: SwarmBoard.Member) -> some View {
    HStack(spacing: 8) {
      stateGlyph(member.state)
        .frame(width: 14, height: 14)

      Text(verbatim: member.name)
        .font(AssistantType.name)
        .foregroundStyle(p.ink)
        .lineLimit(1)

      if let model = member.model ?? member.agent, !model.isEmpty {
        Text(verbatim: model)
          .font(AssistantType.meta)
          .foregroundStyle(p.faint)
          .lineLimit(1)
          .truncationMode(.tail)
      }

      Text(verbatim: Self.statusWord(member.state))
        .font(AssistantType.meta)
        .foregroundStyle(p.accent)
        .affectShimmer(active: member.state == .working)
        .lineLimit(1)

      Spacer(minLength: 6)

      elapsedText(for: member)
    }
    .frame(height: 32)
  }

  @ViewBuilder
  private func stateGlyph(_ state: SwarmMemberState) -> some View {
    switch state {
    case .working:
      SpinningRing(color: p.accent, reduceMotion: reduceMotion)
    case .waiting:
      Circle()
        .strokeBorder(p.faint, lineWidth: 1.5)
        .frame(width: 8, height: 8)
    case .stalled, .retrying:
      Circle()
        .fill(p.warning)
        .frame(width: 8, height: 8)
    case .done:
      InterfaceIcon(systemName: "checkmark", size: 9)
        .foregroundStyle(p.success)
    case .stopped:
      InterfaceIcon(systemName: "xmark", size: 9)
        .foregroundStyle(p.danger)
    }
  }

  @ViewBuilder
  private func elapsedText(for member: SwarmBoard.Member) -> some View {
    if let startedAt = member.startedAt {
      TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
        let end = member.endedAt ?? (member.state.settled ? member.lastActivityAt : context.date)
        let seconds = max(0, end.timeIntervalSince(startedAt))
        Text(verbatim: Self.formatDuration(seconds))
          .font(AssistantType.figures)
          .monospacedDigit()
          .foregroundStyle(p.secondary)
          .lineLimit(1)
      }
    } else {
      Text(verbatim: "0s")
        .font(AssistantType.figures)
        .monospacedDigit()
        .foregroundStyle(p.faint)
        .lineLimit(1)
    }
  }

  // MARK: - Settled

  private func settledView(board: SwarmBoard?, workers: [SwarmBoard.Member]) -> some View {
    let doneCount = workers.filter { $0.state == .done }.count
    let totalCount = workers.count
    let elapsed = Self.totalElapsed(board: board, workers: workers)
    let summary: String = {
      if totalCount == 0, let fallback = fallbackLine, !fallback.isEmpty {
        return "✓ \(fallback) · View board ›"
      }
      let noun = doneCount == 1 ? "bot" : "bots"
      return "✓ Swarm · \(doneCount) \(noun) done · \(Self.formatDuration(elapsed)) · View board ›"
    }()

    return Button(action: openBoard) {
      HStack(spacing: 6) {
        Text(verbatim: summary)
          .font(AssistantType.meta)
          .foregroundStyle(p.secondary)
          .lineLimit(1)
          .truncationMode(.tail)
      }
      .padding(.vertical, 6)
      .padding(.horizontal, 12)
      .background(p.track, in: Capsule())
      .contentShape(Capsule())
    }
    .buttonStyle(AssistantPressStyle())
    .accessibilityLabel(summary)
    .accessibilityHint("Opens the swarm board")
  }

  // MARK: - Helpers

  private func openBoard() {
    if let onOpenBoard {
      onOpenBoard()
    } else {
      boards.open = link
    }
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

  private static func statusWord(_ state: SwarmMemberState) -> String {
    switch state {
    case .working: return "working"
    case .waiting: return "waiting"
    case .stalled: return "stalled"
    case .retrying: return "retrying"
    case .done: return "done"
    case .stopped: return "stopped"
    }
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

private extension View {
  @ViewBuilder
  func morphTransition(reduceMotion: Bool) -> some View {
    if reduceMotion {
      transition(.opacity)
    } else if #available(macOS 15.0, *) {
      transition(.blurReplace)
    } else {
      transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
    }
  }
}

private struct SpinningRing: View {
  let color: Color
  let reduceMotion: Bool

  var body: some View {
    if reduceMotion {
      Circle()
        .trim(from: 0, to: 0.72)
        .stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
        .frame(width: 11, height: 11)
    } else {
      TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
        let angle = Angle.degrees(timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9 * 360.0)
        Circle()
          .trim(from: 0, to: 0.72)
          .stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
          .frame(width: 11, height: 11)
          .rotationEffect(angle)
      }
    }
  }
}
