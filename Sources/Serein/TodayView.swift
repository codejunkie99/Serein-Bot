import SereinCore
import SwiftUI

/// Activity (Window › Activity, “See All in Activity” under the Working strip's “+N”): live
/// 30-minute Agent Lanes timeline plus every task on one day from `sessions/runs.jsonl`, grouped
/// by project.
struct TodayView: View {
  @ObservedObject var browser: BrowserModel
  @ObservedObject var agent: AgentModel
  @ObservedObject var hub: AgentHub
  var embedded = false
  @State private var expanded: Set<String> = []
  @State private var day = Date()
  @State private var records: [RunRecord] = []
  @State private var selectedWaitingID: String?
  @Environment(\.palette) var p

  var live: Set<String> { Set(hub.active.map(\.id)) }
  var groups: [RunGroup] { RunDay.group(records) }

  private var mergedRecords: [RunRecord] {
    var byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
    for run in hub.runs {
      let r = run.record
      guard !agent.isSereinChatID(r.threadID), Calendar.current.isDate(r.startedAt, inSameDayAs: day) else { continue }
      byID[r.id] = r
    }
    return byID.values.sorted { $0.startedAt > $1.startedAt }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Group {
        if embedded {
          HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
              Text(day.formatted(.dateTime.weekday(.wide).day().month(.wide))).font(UIStyle.metaStrong)
              Text(summaryLine).role(.meta)
            }
            Spacer()
            dayControls
          }
        } else {
          PageHeader(
            Calendar.current.isDateInToday(day) ? "Activity" : day.formatted(.dateTime.weekday(.wide).day().month(.wide)),
            subtitle: summaryLine
          ) { dayControls }
        }
      }

      if Calendar.current.isDateInToday(day) {
        AgentLanesCard(
          records: mergedRecords,
          live: live,
          knownThread: { agent.openThreadItem($0) != nil },
          selectedWaitingID: $selectedWaitingID
        )
      }

      if mergedRecords.isEmpty {
        Text(Calendar.current.isDateInToday(day)
          ? "Nothing yet today. What Serein and its tasks do shows up here, with how each one ended."
          : "No tasks on this day.")
          .role(.meta).padding(.top, 8)
      }
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 20) {
          ForEach(groups) { group in
            VStack(alignment: .leading, spacing: 8) {
              HStack(alignment: .firstTextBaseline, spacing: 8) {
                ProjectProgressGlyph(runs: group.runs.map { $0.effectiveOutcome(live: live) })
                Text(group.name).role(.section)
                Text("\(group.runs.count)").font(UIStyle.microMono).foregroundStyle(p.faint)
              }.padding(.bottom, 4).accessibilityElement(children: .combine)
              ForEach(group.runs) { record in row(record) }
            }.padding(16).card(p)
          }
        }.padding(.bottom, 40)
      }
    }.pageColumn()
      .onAppear(perform: load)
      .onChange(of: day) { _, _ in load() }
      .onChange(of: hub.revision) { _, _ in load() }
  }

  var dayControls: some View {
    HStack(spacing: 2) {
      Button { shift(-1) } label: { InterfaceIcon(systemName: "chevron.left", size: 14) }
        .buttonStyle(QuietButton()).help("Previous day").accessibilityLabel("Previous day")
      Button("Today") { day = Date() }.buttonStyle(QuietButton())
        .disabled(Calendar.current.isDateInToday(day))
      Button { shift(1) } label: { InterfaceIcon(systemName: "chevron.right", size: 14) }
        .buttonStyle(QuietButton()).disabled(Calendar.current.isDateInToday(day))
        .help("Next day").accessibilityLabel("Next day")
    }
  }

  var summaryLine: String {
    let all = mergedRecords
    let outcomes = all.map { $0.effectiveOutcome(live: live) }
    let done = outcomes.filter { $0 == .done }.count
    let waiting = outcomes.filter { $0 == .waiting }.count
    let failed = outcomes.filter { $0 == .stuck }.count
    var parts = ["\(all.count) task\(all.count == 1 ? "" : "s")"]
    if done > 0 { parts.append("\(done) done") }
    if waiting > 0 { parts.append("\(waiting) waiting for you") }
    if failed > 0 { parts.append("\(failed) could not finish") }
    return "What your agents did · " + parts.joined(separator: ", ")
  }

  func row(_ record: RunRecord) -> some View {
    let outcome = record.effectiveOutcome(live: live)
    let known = agent.openThreadItem(record.threadID) != nil
    let open = expanded.contains(record.id)
    return VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .top, spacing: 8) {
        Button { SereinRouter.open(threadID: record.threadID) } label: {
          HStack(alignment: .firstTextBaseline, spacing: 10) {
            RunGlyph(outcome: outcome)
            VStack(alignment: .leading, spacing: 3) {
              Text(record.title).font(UIStyle.body).lineLimit(1).foregroundStyle(p.ink)
              if let summary = record.summary, !summary.isEmpty { Text(summary).role(.meta).lineLimit(2) }
              Text(detail(record, outcome: outcome)).role(.micro).lineLimit(1)
              if let meter = record.context { ContextMeterLine(meter: meter) }
            }
            Spacer(minLength: 0)
          }.padding(.vertical, 6).contentShape(Rectangle())
        }.buttonStyle(.pressable).disabled(!known)
          .help(known ? "Open chat" : "This chat was deleted")
        Button {
          if open { expanded.remove(record.id) } else { expanded.insert(record.id) }
        } label: {
          InterfaceIcon(systemName: open ? "chevron.down" : "chevron.right", size: 10)
            .foregroundStyle(p.secondary).frame(width: 24, height: 28).contentShape(Rectangle())
        }.buttonStyle(.pressable).help(open ? "Hide details" : "Show details")
          .accessibilityLabel("Details for " + record.title).accessibilityValue(open ? "Expanded" : "Collapsed")
      }
      if open {
        VStack(alignment: .leading, spacing: 4) {
          Text("AI app: " + record.provider)
          if !record.model.isEmpty { Text("Model: " + record.model) }
          if !record.effort.isEmpty { Text("Reasoning: " + record.effort) }
        }.font(UIStyle.monoMeta).foregroundStyle(p.secondary).textSelection(.enabled)
          .padding(.leading, 24).padding(.bottom, 8)
      }
    }
  }

  func detail(_ r: RunRecord, outcome: RunRecord.Outcome) -> String {
    let time = r.startedAt.formatted(date: .omitted, time: .shortened)
    let length = AgentTabStatus.duration((r.endedAt ?? r.lastEventAt).timeIntervalSince(r.startedAt))
    let status = outcome == .stopped && r.outcome == .running ? "Interrupted" : nil
    return ([time, length, "\(r.toolCount) step\(r.toolCount == 1 ? "" : "s")"]
      + (status.map { [$0] } ?? [])).joined(separator: " · ")
  }

  /// Serein's own replies are not tasks: only the tasks themselves are listed.
  func load() { records = browser.library.runs(on: day).filter { !agent.isSereinChatID($0.threadID) } }
  func shift(_ amount: Int) {
    day = Calendar.current.date(byAdding: .day, value: amount, to: day) ?? day
  }
}

// MARK: - Agent Lanes (30-minute live timeline)

private struct AgentLane: Identifiable {
  let id: String
  let name: String
  let model: String
  let iconName: String
  let runs: [RunRecord]
}

private struct LaneBlockLayout: Identifiable {
  let id: String
  let laneIndex: Int
  let record: RunRecord
  let outcome: RunRecord.Outcome
  let startFraction: CGFloat
  let endFraction: CGFloat
  let startDate: Date
  let endDate: Date
}

private struct AgentLanesCard: View {
  let records: [RunRecord]
  let live: Set<String>
  let knownThread: (String) -> Bool
  @Binding var selectedWaitingID: String?

  @Environment(\.palette) private var p
  @Environment(\.reducesMotion) private var reducesMotion

  private static let windowSeconds: TimeInterval = 30 * 60
  private static let laneHeight: CGFloat = 34
  private static let laneSpacing: CGFloat = 8

  var body: some View {
    TimelineView(.periodic(from: Date(), by: 1)) { timeline in
      let now = timeline.date
      let windowStart = now.addingTimeInterval(-Self.windowSeconds)
      let recent = records.filter { r in
        let outcome = r.effectiveOutcome(live: live)
        let end = outcome == .running ? now : (r.endedAt ?? r.lastEventAt)
        return end >= windowStart
      }
      let lanes = buildLanes(from: recent)
      let runningCount = recent.filter { $0.effectiveOutcome(live: live) == .running }.count
      let needsYouCount = recent.filter { $0.effectiveOutcome(live: live) == .waiting }.count

      VStack(alignment: .leading, spacing: 10) {
        header(running: runningCount, needsYou: needsYouCount)

        if lanes.isEmpty {
          Text("No agent activity in the last 30 minutes.")
            .font(UIStyle.meta)
            .foregroundStyle(p.faint)
            .padding(.vertical, 6)
        } else {
          GeometryReader { geo in
            let compact = geo.size.width < 520
            let labelWidth: CGFloat = compact ? 36 : 168
            let trackWidth = max(80, geo.size.width - labelWidth - 10)
            let blocks = computeBlocks(lanes: lanes, windowStart: windowStart, now: now)

            VStack(alignment: .leading, spacing: 6) {
              timeRuler(labelWidth: labelWidth, trackWidth: trackWidth)

              ZStack(alignment: .topLeading) {
                handoffConnectors(blocks: blocks, labelWidth: labelWidth, trackWidth: trackWidth)
                  .allowsHitTesting(false)

                VStack(alignment: .leading, spacing: Self.laneSpacing) {
                  ForEach(Array(lanes.enumerated()), id: \.element.id) { laneIdx, lane in
                    laneRow(
                      lane: lane,
                      blocks: blocks.filter { $0.laneIndex == laneIdx },
                      compact: compact,
                      labelWidth: labelWidth,
                      trackWidth: trackWidth
                    )
                  }
                }
              }
            }
          }
          .frame(height: 22 + CGFloat(lanes.count) * (Self.laneHeight + Self.laneSpacing))
        }
      }
      .padding(14)
      .card(p)
    }
  }

  private func header(running: Int, needsYou: Int) -> some View {
    HStack(spacing: 6) {
      Text("Agents").font(UIStyle.metaStrong).foregroundStyle(p.ink)
      Text("·").foregroundStyle(p.faint)
      HStack(spacing: 4) {
        Circle().fill(running > 0 ? p.accent : p.faint.opacity(0.5)).frame(width: 6, height: 6)
        Text("\(running) running").font(UIStyle.meta).foregroundStyle(p.secondary)
      }
      Text("·").foregroundStyle(p.faint)
      HStack(spacing: 4) {
        Circle().fill(needsYou > 0 ? p.warning : p.faint.opacity(0.5)).frame(width: 6, height: 6)
        Text("\(needsYou) needs you").font(UIStyle.meta).foregroundStyle(needsYou > 0 ? p.warning : p.secondary)
      }
      Spacer(minLength: 8)
      Text("Last 30m").font(UIStyle.microMono).foregroundStyle(p.faint)
    }
  }

  private func timeRuler(labelWidth: CGFloat, trackWidth: CGFloat) -> some View {
    let marks: [(String, CGFloat)] = [
      ("−25m", 5.0 / 30.0),
      ("−20m", 10.0 / 30.0),
      ("−15m", 15.0 / 30.0),
      ("−10m", 20.0 / 30.0),
      ("−5m", 25.0 / 30.0),
      ("now", 1.0)
    ]
    return HStack(spacing: 10) {
      Color.clear.frame(width: labelWidth, height: 14)
      ZStack(alignment: .leading) {
        Rectangle().fill(p.hairline).frame(height: 1).offset(y: 6)
        ForEach(marks, id: \.0) { label, frac in
          Text(label)
            .font(UIStyle.microMono)
            .foregroundStyle(label == "now" ? p.secondary : p.faint)
            .fixedSize()
            .position(
              x: label == "now" ? max(14, trackWidth - 12) : frac * trackWidth,
              y: 7
            )
        }
      }
      .frame(width: trackWidth, height: 14)
    }
  }

  private func laneRow(
    lane: AgentLane,
    blocks: [LaneBlockLayout],
    compact: Bool,
    labelWidth: CGFloat,
    trackWidth: CGFloat
  ) -> some View {
    let hasWaiting = blocks.contains { $0.outcome == .waiting }
    let hasRunning = blocks.contains { $0.outcome == .running }

    return HStack(spacing: 10) {
      laneLabel(lane: lane, compact: compact, hasWaiting: hasWaiting, hasRunning: hasRunning)
        .frame(width: labelWidth, height: Self.laneHeight, alignment: .leading)

      ZStack(alignment: .leading) {
        RoundedRectangle(cornerRadius: 6)
          .fill(p.track.opacity(0.45))
          .frame(width: trackWidth, height: Self.laneHeight - 4)

        ForEach(blocks) { block in
          blockView(block: block, trackWidth: trackWidth)
        }
      }
      .frame(width: trackWidth, height: Self.laneHeight)
    }
  }

  @ViewBuilder
  private func laneLabel(lane: AgentLane, compact: Bool, hasWaiting: Bool, hasRunning: Bool) -> some View {
    let avatar = ZStack {
      Circle().fill(p.raised)
      InterfaceIcon(systemName: lane.iconName, size: 14).foregroundStyle(p.ink)
    }
    .frame(width: 26, height: 26)
    .overlay(Circle().strokeBorder(p.hairline, lineWidth: 1))

    if compact {
      avatar
        .help("\(lane.name)\(lane.model.isEmpty ? "" : " · \(lane.model)")")
        .accessibilityLabel(lane.name)
    } else {
      HStack(spacing: 8) {
        avatar
        VStack(alignment: .leading, spacing: 1) {
          HStack(spacing: 4) {
            Text(lane.name).font(UIStyle.font(12, weight: .medium)).foregroundStyle(p.ink).lineLimit(1)
            if hasWaiting {
              Text("Needs you")
                .font(UIStyle.font(9, weight: .semibold))
                .foregroundStyle(p.warning)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(p.warning.opacity(0.14), in: Capsule())
            } else if !hasRunning {
              Text("Idle")
                .font(UIStyle.font(9, weight: .medium))
                .foregroundStyle(p.faint)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(p.track, in: Capsule())
            }
          }
          if !lane.model.isEmpty {
            Text(lane.model).font(UIStyle.micro).foregroundStyle(p.faint).lineLimit(1)
          }
        }
      }
    }
  }

  @ViewBuilder
  private func blockView(block: LaneBlockLayout, trackWidth: CGFloat) -> some View {
    let rawX = block.startFraction * trackWidth
    let rawW = (block.endFraction - block.startFraction) * trackWidth
    let width = max(10, rawW)
    let x = min(rawX, max(0, trackWidth - width))
    let style = blockColors(for: block.outcome)
    let canOpen = knownThread(block.record.threadID)

    Button {
      if block.outcome == .waiting {
        selectedWaitingID = (selectedWaitingID == block.id) ? nil : block.id
      } else if canOpen {
        SereinRouter.open(threadID: block.record.threadID)
      }
    } label: {
      ZStack {
        RoundedRectangle(cornerRadius: 5)
          .fill(style.fill)
          .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(style.stroke, lineWidth: 1))
          .affectShimmer(active: block.outcome == .running && !reducesMotion)

        if block.outcome == .waiting && width >= 66 {
          Text("Needs you")
            .font(UIStyle.font(10, weight: .semibold))
            .foregroundStyle(p.warning)
            .lineLimit(1)
        } else if width >= 76 {
          Text(block.record.title)
            .font(UIStyle.micro)
            .foregroundStyle(p.ink)
            .lineLimit(1)
            .padding(.horizontal, 6)
        }
      }
      .frame(width: width, height: Self.laneHeight - 8)
    }
    .buttonStyle(.plain)
    .offset(x: x)
    .help(blockTooltip(block))
    .accessibilityLabel("\(block.record.title), \(blockLabel(block.outcome))")
    .popover(isPresented: Binding(
      get: { selectedWaitingID == block.id },
      set: { if !$0 { selectedWaitingID = nil } }
    )) {
      waitingPopover(block: block, canOpen: canOpen)
    }
  }

  private func waitingPopover(block: LaneBlockLayout, canOpen: Bool) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Circle().fill(p.warning).frame(width: 7, height: 7)
        Text("Needs your decision").font(UIStyle.metaStrong).foregroundStyle(p.ink)
      }
      Text(block.record.title).font(UIStyle.body).foregroundStyle(p.ink).lineLimit(2)
      if let detail = block.record.attentionDetail ?? block.record.summary, !detail.isEmpty {
        Text(detail).font(UIStyle.meta).foregroundStyle(p.secondary).fixedSize(horizontal: false, vertical: true)
      }
      HStack(spacing: 8) {
        if canOpen {
          Button("Decide in chat") {
            selectedWaitingID = nil
            SereinRouter.open(threadID: block.record.threadID)
          }
          .buttonStyle(PrimaryButton())
        }
        Button("Dismiss") { selectedWaitingID = nil }
          .buttonStyle(QuietButton())
      }
    }
    .padding(14)
    .frame(width: 280, alignment: .leading)
  }

  private func handoffConnectors(blocks: [LaneBlockLayout], labelWidth: CGFloat, trackWidth: CGFloat) -> some View {
    let sorted = blocks.sorted { $0.startDate < $1.startDate }
    return Canvas { context, _ in
      guard sorted.count > 1 else { return }
      for i in 0..<(sorted.count - 1) {
        let from = sorted[i]
        let to = sorted[i + 1]
        // Connect finished/handed-off blocks to the next block that starts near or after its end.
        guard from.outcome != .running else { continue }
        let gap = to.startDate.timeIntervalSince(from.endDate)
        guard gap >= -15 && gap <= 10 * 60 else { continue }

        let fromX = labelWidth + 10 + min(trackWidth, max(10, from.endFraction * trackWidth))
        let fromY = CGFloat(from.laneIndex) * (Self.laneHeight + Self.laneSpacing) + Self.laneHeight / 2
        let toX = labelWidth + 10 + max(0, to.startFraction * trackWidth)
        let toY = CGFloat(to.laneIndex) * (Self.laneHeight + Self.laneSpacing) + Self.laneHeight / 2

        let dx = max(14, abs(toX - fromX) * 0.5)
        var path = Path()
        path.move(to: CGPoint(x: fromX, y: fromY))
        path.addCurve(
          to: CGPoint(x: toX, y: toY),
          control1: CGPoint(x: fromX + dx, y: fromY),
          control2: CGPoint(x: toX - dx, y: toY)
        )
        context.stroke(path, with: .color(p.faint.opacity(0.45)), style: StrokeStyle(lineWidth: 1, lineCap: .round))
      }
    }
  }

  private func buildLanes(from recent: [RunRecord]) -> [AgentLane] {
    var grouped: [String: [RunRecord]] = [:]
    for r in recent {
      let key = r.provider.isEmpty ? "Serein" : r.provider
      grouped[key, default: []].append(r)
    }
    return grouped.keys.sorted().map { key in
      let items = (grouped[key] ?? []).sorted { $0.startedAt < $1.startedAt }
      let model = items.last(where: { !$0.model.isEmpty })?.model ?? ""
      return AgentLane(
        id: key,
        name: key,
        model: model,
        iconName: iconName(for: key),
        runs: items
      )
    }
  }

  private func computeBlocks(lanes: [AgentLane], windowStart: Date, now: Date) -> [LaneBlockLayout] {
    var result: [LaneBlockLayout] = []
    for (laneIdx, lane) in lanes.enumerated() {
      for run in lane.runs {
        let outcome = run.effectiveOutcome(live: live)
        let start = max(run.startedAt, windowStart)
        let endRaw = outcome == .running ? now : (run.endedAt ?? run.lastEventAt)
        let end = min(max(endRaw, start), now)
        let startFrac = CGFloat(start.timeIntervalSince(windowStart) / Self.windowSeconds)
        let endFrac = CGFloat(end.timeIntervalSince(windowStart) / Self.windowSeconds)
        result.append(LaneBlockLayout(
          id: run.id,
          laneIndex: laneIdx,
          record: run,
          outcome: outcome,
          startFraction: max(0, min(1, startFrac)),
          endFraction: max(0, min(1, endFrac)),
          startDate: start,
          endDate: end
        ))
      }
    }
    return result
  }

  private func blockColors(for outcome: RunRecord.Outcome) -> (fill: Color, stroke: Color) {
    switch outcome {
    case .running: return (p.accent.opacity(0.28), p.accent)
    case .waiting: return (p.warning.opacity(0.26), p.warning)
    case .stuck: return (p.danger.opacity(0.26), p.danger)
    case .done, .stopped: return (p.secondary.opacity(0.22), p.secondary.opacity(0.45))
    }
  }

  private func blockLabel(_ outcome: RunRecord.Outcome) -> String {
    switch outcome {
    case .running: return "Running"
    case .waiting: return "Needs you"
    case .stuck: return "Failed"
    case .done: return "Done"
    case .stopped: return "Stopped"
    }
  }

  private func blockTooltip(_ block: LaneBlockLayout) -> String {
    let dur = AgentTabStatus.duration(block.endDate.timeIntervalSince(block.startDate))
    return "\(block.record.title) · \(blockLabel(block.outcome)) · \(dur)"
  }

  private func iconName(for provider: String) -> String {
    let lower = provider.lowercased()
    if lower.contains("claude") { return "harness.claude" }
    if lower.contains("codex") || lower.contains("openai") { return "harness.codex" }
    if lower.contains("cursor") { return "harness.cursor" }
    if lower.contains("gemini") { return "harness.gemini" }
    if lower.contains("grok") { return "harness.grok" }
    if lower.contains("opencode") { return "harness.opencode" }
    return "sparkles"
  }
}

/// How far a project's runs for the day have got: a ring that fills with finished runs,
/// accent while any run is still working. Shape and count, never color alone.
private struct ProjectProgressGlyph: View {
  var runs: [RunRecord.Outcome]
  @Environment(\.palette) var p
  var finished: Int { runs.filter { $0 != .running }.count }
  var body: some View {
    let share = runs.isEmpty ? 0 : Double(finished) / Double(runs.count)
    ZStack {
      Circle().stroke(p.line, lineWidth: 2)
      Circle().trim(from: 0, to: share).stroke(
        runs.contains(.running) ? p.accent : p.secondary,
        style: StrokeStyle(lineWidth: 2, lineCap: .round)
      ).rotationEffect(.degrees(-90))
    }.frame(width: 12, height: 12)
      .accessibilityLabel("\(finished) of \(runs.count) finished")
  }
}
