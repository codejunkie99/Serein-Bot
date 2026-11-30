import SereinCore
import SwiftUI

/// Compact inline failover pill ("Claude · limit 42m › Codex") that expands on click
/// to show the full fallback attempt chain with a dotted progress line.
struct LimitFailoverPill: View {
  let failedName: String
  let activeName: String
  var resetDuration: String? = nil
  var reason: String? = nil
  var attempts: [RelayOrchestrator.LimitFailoverAttempt] = []

  @State private var isExpanded = false
  @State private var arrowProgress: CGFloat = 0
  @State private var pulseActive = false
  @Environment(\.palette) private var p
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var reasonCaption: String {
    if let reason, !reason.isEmpty { return reason }
    if let resetDuration, !resetDuration.isEmpty { return "limit \(resetDuration)" }
    return "usage limit"
  }

  private var resolvedAttempts: [RelayOrchestrator.LimitFailoverAttempt] {
    if !attempts.isEmpty { return attempts }
    return [
      .init(id: "failed-\(failedName)", name: failedName, state: .rateLimited, reason: reasonCaption),
      .init(id: "active-\(activeName)", name: activeName, state: .trying, reason: nil),
    ]
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Button {
        withAnimation(reduceMotion ? AffectMotion.fade : AffectMotion.move) {
          isExpanded.toggle()
        }
      } label: {
        collapsedPill
      }
      .buttonStyle(AssistantPressStyle())
      .accessibilityLabel("\(failedName) \(reasonCaption), continuing on \(activeName)")
      .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
      .accessibilityHint(isExpanded ? "Hides fallback chain" : "Shows fallback chain")

      if isExpanded {
        fallbackChainCard
          .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
      }
    }
    .onAppear {
      if reduceMotion {
        arrowProgress = 1
        pulseActive = false
      } else {
        arrowProgress = 0
        withAnimation(.easeOut(duration: 0.26)) {
          arrowProgress = 1
        }
        withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
          pulseActive = true
        }
      }
    }
  }

  private var collapsedPill: some View {
    HStack(spacing: 6) {
      Text(verbatim: failedName)
        .font(AssistantType.meta)
        .foregroundStyle(p.danger)
        .strikethrough(true, color: p.danger)
        .lineLimit(1)

      Text("·")
        .font(AssistantType.meta)
        .foregroundStyle(p.faint)

      Text(verbatim: reasonCaption)
        .font(AssistantType.meta)
        .foregroundStyle(p.secondary)
        .lineLimit(1)

      FailoverArrowShape()
        .trim(from: 0, to: reduceMotion ? 1 : arrowProgress)
        .stroke(p.secondary, style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
        .frame(width: 6, height: 9)
        .accessibilityHidden(true)

      Text(verbatim: activeName)
        .font(AssistantType.name)
        .foregroundStyle(p.ink)
        .lineLimit(1)

      Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
        .font(.system(size: 9, weight: .semibold))
        .foregroundStyle(p.faint)
        .padding(.leading, 2)
    }
    .padding(.horizontal, 10)
    .frame(height: 26)
    .background(p.track, in: Capsule())
    .overlay {
      Capsule()
        .strokeBorder(p.line, lineWidth: 1)
        .allowsHitTesting(false)
    }
    .contentShape(Capsule())
  }

  private var fallbackChainCard: some View {
    let list = resolvedAttempts
    return VStack(alignment: .leading, spacing: 0) {
      ForEach(Array(list.enumerated()), id: \.element.id) { index, attempt in
        chainRow(attempt, isLast: index == list.count - 1)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
    .background(p.track, in: RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous)
        .strokeBorder(p.line, lineWidth: 1)
        .allowsHitTesting(false)
    }
  }

  private func chainRow(_ attempt: RelayOrchestrator.LimitFailoverAttempt, isLast: Bool) -> some View {
    HStack(alignment: .top, spacing: 10) {
      VStack(spacing: 0) {
        statusDot(for: attempt.state)
          .frame(width: 14, height: 18)
        if !isLast {
          DottedConnectorLine()
            .stroke(p.line, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2, 3]))
            .frame(width: 2, height: 14)
        }
      }

      HStack(spacing: 6) {
        Text(verbatim: attempt.name)
          .font(attempt.state == .trying ? AssistantType.name : AssistantType.body)
          .foregroundStyle(attempt.state == .rateLimited ? p.danger : p.ink)
          .strikethrough(attempt.state == .rateLimited, color: p.danger)
          .lineLimit(1)

        if let reason = attempt.reason, !reason.isEmpty {
          Text(verbatim: reason)
            .font(AssistantType.meta)
            .foregroundStyle(p.secondary)
            .lineLimit(1)
        }

        Spacer(minLength: 8)

        Text(attempt.state.rawValue)
          .font(AssistantType.meta)
          .foregroundStyle(statusColor(for: attempt.state))
          .lineLimit(1)
      }
      .frame(height: 18)
    }
  }

  @ViewBuilder
  private func statusDot(for state: RelayOrchestrator.LimitFailoverAttempt.State) -> some View {
    switch state {
    case .rateLimited:
      Circle()
        .fill(p.danger)
        .frame(width: 6, height: 6)
    case .trying:
      Circle()
        .fill(p.accent)
        .frame(width: 7, height: 7)
        .scaleEffect(!reduceMotion && pulseActive ? 1.25 : 1.0)
        .opacity(!reduceMotion && pulseActive ? 0.65 : 1.0)
    case .upNext:
      Circle()
        .strokeBorder(p.secondary, lineWidth: 1.5)
        .frame(width: 6, height: 6)
    case .waiting:
      Circle()
        .fill(p.faint)
        .frame(width: 5, height: 5)
    }
  }

  private func statusColor(for state: RelayOrchestrator.LimitFailoverAttempt.State) -> Color {
    switch state {
    case .rateLimited: p.danger
    case .trying: p.accent
    case .upNext: p.secondary
    case .waiting: p.faint
    }
  }
}

private struct FailoverArrowShape: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    path.move(to: CGPoint(x: rect.minX + 1, y: rect.minY + 1))
    path.addLine(to: CGPoint(x: rect.maxX - 1, y: rect.midY))
    path.addLine(to: CGPoint(x: rect.minX + 1, y: rect.maxY - 1))
    return path
  }
}

private struct DottedConnectorLine: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    path.move(to: CGPoint(x: rect.midX, y: rect.minY))
    path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
    return path
  }
}
