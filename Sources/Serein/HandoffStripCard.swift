import SereinCore
import SwiftUI

/// Inline handoff summary strip ("From › To · task") that expands to show the
/// sealed `HandoffPacket` items (`file`, `source`, `fact`, `decision`, `note`)
/// and any withheld personal context notice.
struct HandoffStripCard: View {
  enum ItemKind: String, CaseIterable, Equatable, Sendable {
    case file
    case source
    case fact
    case decision
    case note

    var label: String {
      switch self {
      case .file: "File"
      case .source: "Source"
      case .fact: "Fact"
      case .decision: "Decision"
      case .note: "Note"
      }
    }

    var icon: String {
      switch self {
      case .file: "doc.text"
      case .source: "magnifyingglass"
      case .fact: "quote.opening"
      case .decision: "checkmark.circle"
      case .note: "note.text"
      }
    }
  }

  struct Item: Identifiable, Equatable, Sendable {
    let id: String
    let kind: ItemKind
    let title: String
    var detail: String? = nil
  }

  let from: String
  let to: String
  let task: String
  let items: [Item]
  let privateWithheld: Bool
  let withheldReason: String

  @State private var isExpanded = false
  @State private var isHoveringWithheld = false
  @Environment(\.palette) private var p
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(
    from: String,
    to: String,
    task: String,
    items: [Item],
    privateWithheld: Bool = false,
    withheldReason: String = "This room read private data, and the receiver does not take private chats."
  ) {
    self.from = from
    self.to = to
    self.task = task
    self.items = items
    self.privateWithheld = privateWithheld
    self.withheldReason = withheldReason
  }

  init(
    packet: HandoffPacket,
    withheldReason: String = "This room read private data, and the receiver does not take private chats."
  ) {
    self.from = packet.from
    self.to = packet.to
    self.task = packet.contract.task
    self.privateWithheld = packet.privateWithheld
    self.withheldReason = withheldReason
    self.items = Self.items(from: packet)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Button {
        let animation = reduceMotion ? AffectMotion.fade : AffectMotion.morph
        withAnimation(animation) {
          isExpanded.toggle()
        }
      } label: {
        headerRow
      }
      .buttonStyle(AssistantPressStyle())
      .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
      .accessibilityHint(isExpanded ? "Hides handoff items" : "Shows handoff items")

      if isExpanded {
        if reduceMotion {
          expandedContent
            .transition(.opacity)
        } else if #available(macOS 15.0, *) {
          expandedContent
            .transition(.blurReplace)
        } else {
          expandedContent
            .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
        }
      }
    }
    .background(p.track, in: RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous)
        .strokeBorder(p.line, lineWidth: 1)
        .allowsHitTesting(false)
    }
  }

  private var headerRow: some View {
    HStack(spacing: 6) {
      Text(verbatim: from)
        .font(AssistantType.name)
        .foregroundStyle(p.ink)
        .lineLimit(1)
      Text("›")
        .font(AssistantType.meta)
        .foregroundStyle(p.secondary)
      Text(verbatim: to)
        .font(AssistantType.name)
        .foregroundStyle(p.ink)
        .lineLimit(1)
      if !task.isEmpty {
        Text("·")
          .font(AssistantType.meta)
          .foregroundStyle(p.faint)
        Text(verbatim: task)
          .font(AssistantType.body)
          .foregroundStyle(p.secondary)
          .lineLimit(1)
          .truncationMode(.tail)
      }
      Spacer(minLength: 8)
      Image(systemName: "chevron.right")
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(p.secondary)
        .rotationEffect(.degrees(isExpanded ? 90 : 0))
        .animation(reduceMotion ? AffectMotion.fade : AffectMotion.morph, value: isExpanded)
    }
    .padding(.horizontal, 12)
    .frame(height: 32)
    .contentShape(Rectangle())
  }

  private var expandedContent: some View {
    VStack(alignment: .leading, spacing: 6) {
      Rectangle()
        .fill(p.line)
        .frame(height: 1)

      if items.isEmpty && !privateWithheld {
        Text("No packet items")
          .font(AssistantType.meta)
          .foregroundStyle(p.faint)
          .padding(.vertical, 2)
      } else {
        ForEach(items) { item in
          itemRow(item)
        }
      }

      if privateWithheld {
        withheldRow
      }
    }
    .padding(.horizontal, 12)
    .padding(.bottom, 10)
    .padding(.top, 2)
  }

  private func itemRow(_ item: Item) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      HStack(spacing: 4) {
        InterfaceIcon(systemName: item.kind.icon, size: 11)
          .foregroundStyle(p.secondary)
        Text(item.kind.label)
          .font(AssistantType.meta)
          .foregroundStyle(p.secondary)
      }
      .frame(width: 72, alignment: .leading)

      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: item.title)
          .font(AssistantType.body)
          .foregroundStyle(p.ink)
          .lineLimit(2)
        if let detail = item.detail, !detail.isEmpty {
          Text(verbatim: detail)
            .font(AssistantType.meta)
            .foregroundStyle(p.secondary)
            .lineLimit(1)
        }
      }
      Spacer(minLength: 0)
    }
    .padding(.vertical, 2)
  }

  private var withheldRow: some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack(spacing: 6) {
        InterfaceIcon(systemName: "lock.slash", size: 11)
          .foregroundStyle(p.secondary)
        Text("Personal context – withheld")
          .font(AssistantType.meta)
          .foregroundStyle(p.secondary)
          .strikethrough(true, color: p.secondary)
      }
      if isHoveringWithheld {
        Text(verbatim: withheldReason)
          .font(AssistantType.meta)
          .foregroundStyle(p.faint)
          .fixedSize(horizontal: false, vertical: true)
          .transition(.opacity)
      }
    }
    .padding(.top, 2)
    .contentShape(Rectangle())
    .onHover { hovering in
      withAnimation(reduceMotion ? nil : AffectMotion.hover) {
        isHoveringWithheld = hovering
      }
    }
    .help(withheldReason)
    .accessibilityLabel("Personal context withheld")
    .accessibilityHint(withheldReason)
  }

  private static func items(from packet: HandoffPacket) -> [Item] {
    var result: [Item] = []

    for (idx, file) in packet.files.enumerated() {
      result.append(Item(
        id: "file-\(idx)-\(file.path)",
        kind: .file,
        title: file.path,
        detail: file.note.isEmpty ? nil : file.note
      ))
    }

    for (idx, step) in packet.trail.enumerated() {
      let title = step.target.isEmpty ? step.tool : step.target
      let detail = step.target.isEmpty ? nil : "\(step.tool)\(step.ok ? "" : " · failed")"
      result.append(Item(
        id: "source-\(idx)-\(title)",
        kind: .source,
        title: title,
        detail: detail
      ))
    }

    for (idx, quote) in packet.personWords.enumerated() {
      result.append(Item(
        id: "fact-\(idx)",
        kind: .fact,
        title: quote.text
      ))
    }

    for (idx, decision) in packet.decisions.enumerated() {
      result.append(Item(
        id: "decision-\(idx)",
        kind: .decision,
        title: decision
      ))
    }

    if !packet.summary.isEmpty {
      result.append(Item(
        id: "note-summary",
        kind: .note,
        title: packet.summary
      ))
    }

    for (idx, ask) in packet.openAsks.enumerated() {
      result.append(Item(
        id: "note-ask-\(idx)",
        kind: .note,
        title: ask.text,
        detail: "Open ask"
      ))
    }

    return result
  }
}
