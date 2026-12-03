import SereinCore
import SwiftUI

/// A finished session's report as one row in the chat (`FinishReport`): the app's mark, the chat's
/// title, the lines it changed, how its tests went, how many notes the report keeps, when it ended
/// and a chevron. A click opens, under it, the result, the notes, the reel's figures, bars and
/// media (`ReportReelCard`, bare), where and how long with Open, and the source line. A busy chat
/// stays one line per finish; nothing is dropped, only folded. Every word is drawn as plain text:
/// titles come from the person's chats and the report is a model's reading of another app's.
struct FinishReportRow: View {
  let report: FinishReport
  let reel: ReportReel?
  let agent: AgentModel?
  @ObservedObject private var folds = FinishReportFolds.shared
  @ObservedObject private var store = ExternalSessionStore.shared
  @State private var hovered = false
  @Environment(\.palette) private var p
  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.sereinReducedEffects) private var previewReducedEffects
  private var reduce: Bool { systemReduceMotion || previewReducedEffects }
  private var open: Bool { folds.open.contains(report.finish.id) }
  static let radius: CGFloat = 12

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Button {
        withAnimation(reduce ? nil : Motion.enter) { folds.toggle(report.finish.id) }
      } label: { line }
        .buttonStyle(AssistantPressStyle())
        .onHover { hovered = $0 }
        .help(open ? "Hide the report" : "Show the report")
        .accessibilityLabel(Self.label(report, reel: reel))
        .accessibilityValue(open ? "Open" : "Folded")
        .accessibilityHint("Shows the result, notes and changes")
      if open {
        Rectangle().fill(p.line).frame(height: 1)
        fold.transition(.opacity)
      }
    }
    // As wide as a reply, so a title reads beside its figures; it is still one line.
    .frame(maxWidth: AssistantMetrics.replyMax, alignment: .leading)
    .background(hovered && !open ? p.hover : Color.clear, in: RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
    .finishLine(p)
    .accessibilityElement(children: .contain)
  }

  /// Mark, title, figures, tests, notes, time and chevron, on one line.
  private var line: some View {
    HStack(spacing: 8) {
      if let provider = SessionFinishesCard.provider(report.finish) {
        ModelMonogram(provider: provider, size: 18)
      } else {
        Circle().fill(p.track).frame(width: 18, height: 18)
      }
      Text(verbatim: report.finish.title ?? report.finish.app)
        .font(AssistantType.name).foregroundStyle(p.ink).lineLimit(1).truncationMode(.tail)
        .frame(maxWidth: .infinity, alignment: .leading)
      if let reel, reel.filesTotal > 0 {
        HStack(spacing: 4) {
          Text(verbatim: "+" + Self.count(reel.added)).foregroundStyle(p.success)
          Text(verbatim: "−" + Self.count(reel.removed)).foregroundStyle(p.danger)
        }.font(AssistantType.figures).lineLimit(1).fixedSize()
      }
      if let tests = reel?.tests {
        InterfaceIcon(systemName: tests == .passed ? "checkmark" : "xmark", size: 9)
          .foregroundStyle(tests == .passed ? p.success : p.danger)
          .frame(width: 20, height: 18)
          .background((tests == .passed ? p.success : p.danger).opacity(0.12), in: Capsule())
      }
      if !report.notes.isEmpty {
        Text(verbatim: report.notes.count == 1 ? "1 note" : "\(report.notes.count) notes")
          .font(AssistantType.meta).foregroundStyle(p.warning).lineLimit(1).fixedSize()
          .padding(.horizontal, 7).frame(height: 18)
          .background(p.warning.opacity(0.12), in: Capsule())
      }
      Text(verbatim: SessionFinishesCard.time(report.finish.endedAt))
        .font(AssistantType.meta).foregroundStyle(p.secondary).monospacedDigit().fixedSize()
      InterfaceIcon(systemName: "chevron.down", size: 9).foregroundStyle(p.secondary)
        .rotationEffect(.degrees(open ? 180 : 0))
    }
    .padding(.horizontal, 12).frame(minHeight: 38)
    .contentShape(Rectangle())
  }

  /// The rest of the report, in reading order: result, notes, changes, where and Open, source.
  private var fold: some View {
    let live = store.sessions.first { $0.id == report.finish.sessionID }
    let place = [report.finish.app, report.finish.folder, report.finish.minutes.flatMap { $0 >= 1 ? SessionStatusWords.duration($0) : nil }]
      .compactMap { $0 }.joined(separator: " \u{00B7} ")
    return VStack(alignment: .leading, spacing: 10) {
      Text(verbatim: report.outcome).font(AssistantType.body).foregroundStyle(p.ink)
        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
      if !report.notes.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          ForEach(Array(report.notes.enumerated()), id: \.offset) { _, note in
            HStack(alignment: .firstTextBaseline, spacing: 8) {
              Circle().fill(p.warning).frame(width: 6, height: 6).alignmentGuide(.firstTextBaseline) { $0[.bottom] }
              Text(verbatim: note).font(AssistantType.body).foregroundStyle(p.ink)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
          }
        }
      }
      if let reel, !reel.isEmpty { ReportReelCard(reel: reel, bare: true) }
      HStack(spacing: 8) {
        Text(verbatim: place).font(AssistantType.meta).foregroundStyle(p.secondary).lineLimit(1).truncationMode(.middle)
        Spacer(minLength: 8)
        if let live, let agent {
          Button("Open") { SessionOpen.openRunning(live, agent: agent) }
            .buttonStyle(PillButton(kind: .tinted, small: true)).fixedSize()
            .help("Open this \(report.finish.app) session")
        }
      }
      Text(verbatim: report.source).font(AssistantType.meta).foregroundStyle(p.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, 14).padding(.vertical, 12)
  }

  /// "4.8k" past ten thousand, so the row keeps its width.
  static func count(_ value: Int) -> String {
    value >= 10_000 ? String(format: "%.1fk", Double(value) / 1000) : value.formatted()
  }

  /// What VoiceOver reads for the folded row.
  static func label(_ report: FinishReport, reel: ReportReel?) -> String {
    var parts = ["\(report.finish.app) finished: \(report.finish.title ?? report.finish.app)"]
    if let reel, reel.filesTotal > 0 { parts.append("\(reel.added) lines added, \(reel.removed) removed") }
    if let tests = reel?.tests { parts.append(tests == .passed ? "tests passed" : "tests failed") }
    if !report.notes.isEmpty { parts.append(report.notes.count == 1 ? "1 note" : "\(report.notes.count) notes") }
    return parts.joined(separator: ", ")
  }
}

/// Which finish rows are open, by their finish's id, so a row stays open while the chat
/// re-renders or scrolls it away and back. Not saved: a new launch shows every finish folded.
@MainActor final class FinishReportFolds: ObservableObject {
  static let shared = FinishReportFolds()
  @Published private(set) var open: Set<String> = []
  func toggle(_ id: String) {
    if open.contains(id) { open.remove(id) } else { open.insert(id) }
  }
  /// `--ui-finish-rows open`: the preview starts with these open.
  func setForPreview(_ ids: Set<String>) { open = ids }
}

extension View {
  /// A finish's line in the chat (`FinishReportRow`, `SessionFinishesCard`): the overlay plane in
  /// a 12-point rounded rectangle with a 1-point edge.
  func finishLine(_ p: Palette) -> some View {
    let shape = RoundedRectangle(cornerRadius: FinishReportRow.radius, style: .continuous)
    return background(p.overlay, in: shape).overlay(shape.stroke(p.line, lineWidth: 1))
  }
}
