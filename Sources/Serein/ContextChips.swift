import AppKit
import SereinCore
import SwiftUI
import UniformTypeIdentifiers

/// Removable chips for what goes with the next message, plus "Show what will be sent".
struct ContextChips: View {
  @ObservedObject var browser: BrowserModel
  @ObservedObject var agent: AgentModel
  @ObservedObject var context = ComposerContext.shared
  /// The task panel shows its own eye toggle for "what will be sent" instead.
  var sentToggle = true
  /// Shows the 4-slice context budget meter and "Compact now" control.
  var showsBudget = false
  @State private var showSent = false
  @Environment(\.palette) var p
  var awaitingApproval: Bool {
    context.awaitingApproval.contains(agent.conversationID) && !agent.running
  }
  var lastSent: String? {
    context.lastSent[agent.conversationID].flatMap { $0.isEmpty ? nil : $0 }
  }
  var visible: Bool {
    context.hasChips || context.planMode || awaitingApproval || context.pointing
      || context.notice != nil || (sentToggle && lastSent != nil) || showsBudget
  }
  var body: some View {
    // A task reply's plan while it waits for the person's yes: the plan to edit, then Start.
    let reply: AgentMessage? = awaitingApproval ? agent.messages.last(where: { $0.role == "assistant" }) : nil
    let plan: PlanDraft? = reply.flatMap { PlanDraft(reply: $0.text) }
    if visible {
      VStack(alignment: .leading, spacing: 8) {
        if context.hasChips || context.planMode || context.pointing {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) { chips }
          }
        }
        if let plan, let reply {
          PlanDraftCard(draft: plan, start: { agent.send($0) }).id(reply.id)
        }
        HStack(spacing: 10) {
          if sentToggle && (context.hasChips || context.planMode || lastSent != nil) {
            Button(showSent ? "Hide details" : context.hasChips || context.planMode ? "Show what will be sent" : "Show what was sent") {
              showSent.toggle()
            }.buttonStyle(.pressable).font(UIStyle.meta).foregroundStyle(p.secondary)
              .accessibilityHint("Shows the exact text that goes to the agent with your message")
          }
          if awaitingApproval, plan == nil {
            Button("Go ahead with the plan") { agent.send("Go ahead") }
              .buttonStyle(QuietButton()).font(UIStyle.meta)
              .help("Sends “Go ahead”. In a project, the agent may edit files for this one reply.")
          }
          if let notice = context.notice {
            Text(notice).role(.meta).lineLimit(2)
            Button {
              context.notice = nil
            } label: {
              InterfaceIcon(systemName: "xmark", size: 10).frame(width: 20, height: 20)
            }.buttonStyle(QuietButton()).accessibilityLabel("Dismiss")
          }
          Spacer(minLength: 0)
        }
        if showSent {
          ScrollView {
            Text(sentText).font(UIStyle.microMono).foregroundStyle(p.secondary)
              .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10)
          }.frame(maxHeight: 220).background(
            p.track, in: RoundedRectangle(cornerRadius: UIStyle.controlRadius)
          )
        }
        if showsBudget {
          ContextBudgetMeter(agent: agent, context: context)
        }
      }.padding(.horizontal, 16).padding(.top, 12)
    }
  }
  var sentText: String {
    if context.hasChips || context.planMode {
      let text = context.preview(browser: browser, agent: agent, draft: agent.draft)
      return text.isEmpty ? "Only your message." : text
    }
    return lastSent ?? "Only your message."
  }
  @ViewBuilder var chips: some View {
    if context.pointing {
      ContextChip(icon: "scope", text: "Pointing… click part of the page", detail: "Esc cancels") {
        if let tab = browser.active { PagePointer.cancel(tab) }
      }
    }
    if let page = context.page {
      ContextChip(
        icon: "globe", text: page.title.isEmpty ? page.url : page.title,
        detail: page.sensitive
          ? "Page text not included: password or payment fields"
          : page.unavailable ? "Only the address and title" : "Page") { context.page = nil }
    }
    if let selection = context.selection {
      ContextChip(
        icon: "text.quote",
        text: "Selected text · “\(selection.text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40))”",
        detail: nil
      ) { context.selection = nil }
    }
    ForEach(Array(context.elements.enumerated()), id: \.element.id) { index, element in
      ContextChip(
        icon: "cursorarrow.rays", text: "\(index + 1) · \(element.label)",
        detail: element.sensitive
          ? "Position and styles only" : element.picture == nil ? "Details only" : "With a picture"
      ) { context.elements.removeAll { $0.id == element.id } }
    }
    ForEach(context.tabs) { tab in
      ContextChip(
        icon: "rectangle.on.rectangle", text: tab.title.isEmpty ? tab.url : tab.title,
        detail: tab.sensitive ? "Text not included" : tab.unavailable ? "Reading…" : "Tab"
      ) { context.tabs.removeAll { $0.id == tab.id } }
    }
    ForEach(context.pictures) { picture in
      ContextChip(icon: "photo", text: picture.name, detail: "Picture") {
        context.pictures.removeAll { $0.id == picture.id }
      }
    }
    ForEach(context.documents) { document in
      ContextChip(icon: "doc.text", text: document.name, detail: DocumentText.detail(document)) {
        context.documents.removeAll { $0.id == document.id }
      }
    }
    if let console = context.console {
      ContextChip(
        icon: "exclamationmark.triangle", text: "Page errors (\(console.entries.count))",
        detail: "From \(console.title.isEmpty ? console.url : console.title)"
      ) { context.console = nil }
    }
    if context.planMode {
      ContextChip(icon: "list.number", text: "Plan first", detail: "Proposes changes and makes none") {
        context.planMode = false
      }
    }
  }
}

struct ContextChip: View {
  var icon: String
  var text: String
  var detail: String?
  var remove: () -> Void
  @Environment(\.palette) var p
  var body: some View {
    HStack(spacing: 6) {
      InterfaceIcon(systemName: icon, size: 12).foregroundStyle(p.secondary)
      Text(text).font(UIStyle.meta).lineLimit(1).truncationMode(.middle)
        .frame(maxWidth: 200, alignment: .leading)
      Button(action: remove) {
        InterfaceIcon(systemName: "xmark", size: 9).foregroundStyle(p.secondary)
          .frame(width: 20, height: 20).contentShape(Rectangle())
      }.buttonStyle(.pressable).help("Remove").accessibilityLabel("Remove \(text)")
    }.padding(.leading, 10).padding(.trailing, 3).frame(height: 26)
      .background(p.track, in: Capsule())
      .help(detail.map { "\(text) · \($0)" } ?? text)
      .accessibilityElement(children: .contain)
      .accessibilityLabel(detail.map { "\(text), \($0)" } ?? text)
  }
}

/// Pictures and documents dropped or pasted into the composer; dropped links go into the draft.
struct ComposerDrop: ViewModifier {
  @ObservedObject var agent: AgentModel
  @State private var targeted = false
  @Environment(\.palette) var p
  func body(content: Content) -> some View {
    content
      .overlay {
        if targeted {
          RoundedRectangle(cornerRadius: UIStyle.composerRadius).stroke(p.accent, lineWidth: 2)
            .allowsHitTesting(false)
        }
      }
      .onDrop(of: [.image, .fileURL, .url], isTargeted: $targeted) { providers in
        Self.accept(providers, agent: agent)
      }
      .onPasteCommand(of: [.png, .tiff, .image, .fileURL]) { providers in
        _ = Self.accept(providers, agent: agent)
      }
  }
  @MainActor static func accept(_ providers: [NSItemProvider], agent: AgentModel) -> Bool {
    var handled = false
    for provider in providers {
      if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        handled = true
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
          guard let url else { return }
          let isImage = (UTType(filenameExtension: url.pathExtension)?.conforms(to: .image)) == true
          let data = isImage ? try? Data(contentsOf: url) : nil
          Task { @MainActor in
            if let data {
              ComposerContext.shared.attachPicture(data, name: url.lastPathComponent)
            } else if DocumentText.kind(url) != nil {
              ComposerContext.shared.attachDocument(url)
            } else {
              ComposerContext.shared.notice =
                "Serein attaches pictures and PDF, text, Markdown, CSV, RTF or Word files."
            }
          }
        }
      } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
        handled = true
        provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
          guard let data else { return }
          Task { @MainActor in ComposerContext.shared.attachPicture(data, name: "Pasted picture") }
        }
      } else if provider.canLoadObject(ofClass: URL.self) {
        handled = true
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
          guard let url, ["http", "https"].contains(url.scheme ?? "") else { return }
          Task { @MainActor in
            agent.draft += (agent.draft.isEmpty || agent.draft.hasSuffix(" ") ? "" : " ")
              + url.absoluteString
          }
        }
      }
    }
    return handled
  }
  @MainActor static func chooseFiles() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.allowedContentTypes = [.image] + DocumentText.types
    panel.prompt = "Attach"
    panel.message = "Choose pictures or documents to send with your message. Serein reads documents on this Mac."
    guard panel.runModal() == .OK else { return }
    for url in panel.urls {
      if UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true {
        if let data = try? Data(contentsOf: url) {
          ComposerContext.shared.attachPicture(data, name: url.lastPathComponent)
        }
      } else {
        ComposerContext.shared.attachDocument(url)
      }
    }
  }
}

extension View {
  func composerDrop(_ agent: AgentModel) -> some View { modifier(ComposerDrop(agent: agent)) }
}

/// 4-slice context budget bar (instructions / memory / files / chat) with an 80% dashed mark,
/// expandable rows with ↑/↓ highlighting, and a "Compact now" action folding into `ChatCondense`.
struct ContextBudgetMeter: View {
  enum Slice: String, CaseIterable, Identifiable {
    case instructions = "Instructions"
    case memory = "Memory"
    case files = "Files"
    case chat = "Chat"
    var id: String { rawValue }
  }

  struct Snapshot: Equatable {
    var instructions: Int
    var memory: Int
    var files: Int
    var chat: Int
    var limit: Int

    var used: Int { max(0, instructions + memory + files + chat) }
    var left: Int { max(0, limit - used) }
    var ratio: Double { Double(used) / Double(max(limit, 1)) }
    var isPastWarning: Bool { ratio > 0.8 }

    func tokens(for slice: Slice) -> Int {
      switch slice {
      case .instructions: instructions
      case .memory: memory
      case .files: files
      case .chat: chat
      }
    }

    var summaryText: String {
      "\(Self.formatK(used)) of \(Self.formatK(limit)) · \(Self.formatK(left)) left"
    }

    static func formatK(_ tokens: Int) -> String {
      if tokens >= 1_000 {
        return "\(tokens / 1_000)K"
      }
      return "\(tokens)"
    }
  }

  struct CompactSummary: Equatable {
    let entries: Int
    let before: Int
    let after: Int

    var text: String {
      "\(entries) entries · \(Snapshot.formatK(before)) → \(Snapshot.formatK(after))"
    }
  }

  @ObservedObject var agent: AgentModel
  @ObservedObject var context: ComposerContext
  var overrideSnapshot: Snapshot? = nil

  @State private var isExpanded = false
  @State private var highlightedSlice: Slice? = nil
  @State private var isCompacting = false
  @State private var compactSummary: CompactSummary? = nil
  @Environment(\.palette) private var p
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var snapshot: Snapshot {
    if let overrideSnapshot { return overrideSnapshot }
    let limit = ContextMeter.knownWindow(agent.provider.driver, model: agent.model) ?? 200_000
    let fileChars = context.documents.reduce(0) { $0 + $1.name.count * 4 }
      + (context.page?.title.count ?? 0)
      + (context.selection?.text.count ?? 0)
      + context.tabs.reduce(0) { $0 + $1.title.count }
    let filesTokens = max(0, fileChars / 4)
    let chatEstimate = ChatCondense.estimate(agent.messages)
    let reported = agent.hub.latest(for: agent.conversationID)?.contextTokens
    let totalUsed = reported ?? (chatEstimate + filesTokens)
    let instructionsTokens = min(totalUsed, 2_400)
    let memoryTokens = min(max(0, totalUsed - instructionsTokens), 1_600)
    let chatTokens = max(0, totalUsed - instructionsTokens - memoryTokens - filesTokens)
    return Snapshot(
      instructions: instructionsTokens,
      memory: memoryTokens,
      files: filesTokens,
      chat: chatTokens,
      limit: limit
    )
  }

  var body: some View {
    let current = snapshot
    VStack(alignment: .leading, spacing: 6) {
      Button {
        withAnimation(reduceMotion ? AffectMotion.fade : AffectMotion.move) {
          isExpanded.toggle()
        }
      } label: {
        HStack(spacing: 8) {
          proportionalBar(current)
            .frame(height: 6)
            .affectShimmer(active: isCompacting)

          Text(verbatim: current.summaryText)
            .font(AssistantType.figures)
            .foregroundStyle(current.isPastWarning ? p.warning : p.secondary)
            .fixedSize()

          Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(p.faint)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.pressable)
      .accessibilityLabel("Context budget: \(current.summaryText)")
      .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

      if isExpanded {
        expandedRows(current)
          .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
      }

      if let compactSummary {
        HStack(spacing: 6) {
          InterfaceIcon(systemName: "checkmark.circle", size: 11)
            .foregroundStyle(p.accent)
          Text(verbatim: compactSummary.text)
            .font(AssistantType.meta)
            .foregroundStyle(p.secondary)
        }
        .transition(.opacity)
      }
    }
    .focusable()
    .onKeyPress(.upArrow) {
      moveHighlight(delta: -1)
    }
    .onKeyPress(.downArrow) {
      moveHighlight(delta: 1)
    }
  }

  private func proportionalBar(_ snap: Snapshot) -> some View {
    GeometryReader { geo in
      let width = max(geo.size.width, 1)
      let total = CGFloat(max(snap.limit, 1))
      ZStack(alignment: .leading) {
        Capsule()
          .fill(p.track)

        HStack(spacing: 1) {
          ForEach(Slice.allCases) { slice in
            let tokens = snap.tokens(for: slice)
            if tokens > 0 {
              let fraction = CGFloat(tokens) / total
              let segWidth = max(2, width * fraction)
              Rectangle()
                .fill(sliceColor(slice, snap: snap))
                .opacity(highlightedSlice == nil || highlightedSlice == slice ? 1 : 0.35)
                .frame(width: segWidth)
            }
          }
        }
        .clipShape(Capsule())

        // Dashed 0.8 (80%) threshold mark
        DashedThresholdMark()
          .stroke(
            snap.isPastWarning ? p.warning : p.faint,
            style: StrokeStyle(lineWidth: 1, dash: [2, 2])
          )
          .frame(width: 1, height: geo.size.height + 4)
          .offset(x: width * 0.8)
          .allowsHitTesting(false)
      }
    }
  }

  private func expandedRows(_ snap: Snapshot) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      ForEach(Slice.allCases) { slice in
        let tokens = snap.tokens(for: slice)
        let selected = highlightedSlice == slice
        HStack(spacing: 8) {
          Circle()
            .fill(sliceColor(slice, snap: snap))
            .frame(width: 6, height: 6)
          Text(slice.rawValue)
            .font(selected ? AssistantType.name : AssistantType.meta)
            .foregroundStyle(selected ? p.ink : p.secondary)
          Spacer(minLength: 8)
          Text(verbatim: Snapshot.formatK(tokens))
            .font(AssistantType.figures)
            .foregroundStyle(selected ? p.ink : p.secondary)
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(
          selected ? p.selected : Color.clear,
          in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
          highlightedSlice = hovering ? slice : (highlightedSlice == slice ? nil : highlightedSlice)
        }
        .onTapGesture {
          highlightedSlice = (highlightedSlice == slice) ? nil : slice
        }
      }

      HStack {
        Spacer(minLength: 0)
        Button("Compact now") {
          triggerCompact(snap)
        }
        .buttonStyle(QuietButton())
        .font(UIStyle.meta)
        .disabled(isCompacting)
      }
      .padding(.top, 2)
    }
    .padding(8)
    .background(p.track, in: RoundedRectangle(cornerRadius: UIStyle.controlRadius, style: .continuous))
  }

  private func sliceColor(_ slice: Slice, snap: Snapshot) -> Color {
    if snap.isPastWarning && slice == .chat {
      return p.warning
    }
    switch slice {
    case .instructions: return p.secondary
    case .memory: return p.accentStrong
    case .files: return p.accent
    case .chat: return p.ink.opacity(0.65)
    }
  }

  private func moveHighlight(delta: Int) -> KeyPress.Result {
    guard isExpanded else { return .ignored }
    let all = Slice.allCases
    if let current = highlightedSlice, let idx = all.firstIndex(of: current) {
      let next = (idx + delta + all.count) % all.count
      highlightedSlice = all[next]
    } else {
      highlightedSlice = delta > 0 ? all.first : all.last
    }
    return .handled
  }

  private func triggerCompact(_ beforeSnap: Snapshot) {
    guard !isCompacting else { return }
    let beforeTokens = beforeSnap.used
    let beforeCount = agent.messages.count
    withAnimation(reduceMotion ? nil : AffectMotion.fade) {
      isCompacting = true
    }

    Task { @MainActor in
      if !reduceMotion {
        try? await Task.sleep(for: .milliseconds(220))
      }
      let didCompact = agent.compactNow(agent.conversationID)
      let afterCount = agent.messages.count
      let entries = max(0, beforeCount - afterCount)
      let afterTokens = didCompact ? ChatCondense.estimate(agent.messages) : beforeTokens

      let collapseAnim: Animation? = reduceMotion
        ? AffectMotion.fade
        : .timingCurve(0.22, 1, 0.36, 1, duration: 0.42)
      withAnimation(collapseAnim) {
        isCompacting = false
        isExpanded = false
        if didCompact {
          compactSummary = CompactSummary(entries: entries, before: beforeTokens, after: afterTokens)
        }
      }
    }
  }
}

private struct DashedThresholdMark: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    path.move(to: CGPoint(x: rect.midX, y: rect.minY))
    path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
    return path
  }
}
