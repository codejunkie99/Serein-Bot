import SereinCore
import SwiftUI

/// The notebook lives with its originating chat. A stop preserves progress; Continue is a
/// person action and rechecks permissions. Finished reports also land in the chat transcript.
struct ResearchCards: View {
  @ObservedObject var research: ResearchCoordinator
  let thread: String
  @Environment(\.palette) private var p
  @State private var actionError: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let problem = research.problem {
        Text(problem).font(AssistantType.meta).foregroundStyle(p.secondary)
      }
      ForEach(research.jobs.filter { $0.thread == thread && !$0.delivered }) { job in
        DeepResearchProgressCard(job: job, research: research, actionError: $actionError)
      }
      if let actionError {
        Text(actionError).font(AssistantType.meta).foregroundStyle(p.secondary)
      }
    }
  }
}

private struct DeepResearchProgressCard: View {
  let job: ResearchJob
  @ObservedObject var research: ResearchCoordinator
  @Binding var actionError: String?

  @Environment(\.palette) private var p
  @Environment(\.reducesMotion) private var reducesMotion
  @State private var hoveredDisputedSourceID: String?

  private var modelLabel: String {
    job.model.isEmpty ? job.provider : job.model
  }

  private var primarySources: [ResearchJob.Source] {
    job.sources.filter { $0.comparisonOnly != true }
  }

  private var totalCitations: Int {
    job.sources.reduce(0) { sum, source in
      let base = source.findings.count
      let compared = source.claimCheck?.claims.reduce(0) { $0 + $1.evidence.count } ?? 0
      return sum + base + compared
    }
  }

  private var totalWords: Int {
    job.sources.reduce(0) { $0 + wordCount(for: $1) }
  }

  private var completedSections: Int {
    primarySources.filter { isSectionComplete($0) }.count
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      headerRow

      Text(job.question)
        .font(UIStyle.font(13, weight: .semibold))
        .foregroundStyle(p.ink)
        .lineLimit(2)

      sourcesSection

      if !primarySources.isEmpty {
        sectionsList
      }

      if let follow = job.followUp, follow.phase != .waiting, follow.phase != .done {
        Text(follow.reason ?? "Some claims need stronger evidence. I’m looking for another source.")
          .font(UIStyle.micro)
          .foregroundStyle(p.secondary)
      }

      if let note = job.note {
        Text(note)
          .font(UIStyle.micro)
          .foregroundStyle(p.secondary)
      }

      footerRow

      if !job.runnable {
        actionRow
      }
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .assistantCard(p)
    .accessibilityElement(children: .contain)
  }

  private var headerRow: some View {
    HStack(spacing: 8) {
      ThinkingLoader(settled: !job.runnable, size: 13, color: job.runnable ? p.accent : p.secondary)

      Text("Research agent · \(modelLabel)")
        .font(UIStyle.metaStrong)
        .foregroundStyle(p.ink)
        .lineLimit(1)

      Spacer(minLength: 6)

      if job.runnable {
        TimelineView(.periodic(from: Date(), by: 1)) { timeline in
          Text(AgentTabStatus.duration(max(0, timeline.date.timeIntervalSince(job.createdAt))))
            .font(UIStyle.microMono)
            .foregroundStyle(p.faint)
            .monospacedDigit()
        }
        Button("Stop") { research.pause(job.id) }
          .buttonStyle(QuietButton())
      } else {
        Text(statusLabel)
          .font(UIStyle.micro)
          .foregroundStyle(p.secondary)
      }
    }
  }

  private var statusLabel: String {
    job.state == .paused ? "Paused" : job.reportTitle
  }

  private var sourcesSection: some View {
    VStack(alignment: .leading, spacing: 5) {
      ForEach(Array(job.sources.enumerated()), id: \.element.id) { index, source in
        sourceRow(source, index: index)
      }
    }
  }

  private func sourceRow(_ source: ResearchJob.Source, index: Int) -> some View {
    let status = sourceStatus(source, index: index)
    let domain = hostName(source.url)
    let title = sourceTitle(source)
    let isQueued = status == .queued

    return HStack(spacing: 8) {
      SourceLogoBadge(domain: domain, size: 18)

      VStack(alignment: .leading, spacing: 1) {
        Text(title)
          .font(UIStyle.font(11.5, weight: .medium))
          .foregroundStyle(p.ink)
          .lineLimit(1)
        Text(domain)
          .font(UIStyle.microMono)
          .foregroundStyle(p.faint)
          .lineLimit(1)
      }

      Spacer(minLength: 6)

      sourceStatusView(status: status, source: source)
    }
    .padding(.vertical, 3)
    .padding(.horizontal, 6)
    .background(p.track.opacity(isQueued ? 0.25 : 0.45), in: RoundedRectangle(cornerRadius: 6))
    .opacity(isQueued ? 0.5 : 1.0)
    .onHover { hovering in
      if status == .disputed {
        hoveredDisputedSourceID = hovering ? source.id : (hoveredDisputedSourceID == source.id ? nil : hoveredDisputedSourceID)
      }
    }
    .popover(isPresented: Binding(
      get: { status == .disputed && hoveredDisputedSourceID == source.id },
      set: { if !$0 && hoveredDisputedSourceID == source.id { hoveredDisputedSourceID = nil } }
    )) {
      disputedPopover(for: source)
    }
  }

  @ViewBuilder
  private func sourceStatusView(status: SourceStatus, source: ResearchJob.Source) -> some View {
    switch status {
    case .supported:
      Image(systemName: "checkmark.circle.fill")
        .font(.system(size: 12))
        .foregroundStyle(p.success)
        .accessibilityLabel("Supported")
    case .disputed:
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.system(size: 12))
        .foregroundStyle(p.warning)
        .accessibilityLabel("Disputed")
    case .active:
      ThinkingLoader(settled: false, size: 12, color: p.accent)
        .accessibilityLabel("Checking")
    case .queued:
      Circle()
        .fill(p.faint.opacity(0.45))
        .frame(width: 6, height: 6)
        .accessibilityLabel("Queued")
    case .unavailable:
      Image(systemName: "xmark.circle")
        .font(.system(size: 12))
        .foregroundStyle(p.danger)
        .accessibilityLabel("Unavailable")
    }
  }

  private func disputedPopover(for source: ResearchJob.Source) -> some View {
    let counter = counterQuote(for: source)
    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 5) {
        Image(systemName: "exclamationmark.triangle.fill")
          .font(.system(size: 11))
          .foregroundStyle(p.warning)
        Text("Disputed claim")
          .font(UIStyle.metaStrong)
          .foregroundStyle(p.ink)
      }
      if let counter {
        Text("\u{201C}" + counter.quote + "\u{201D}")
          .font(UIStyle.meta)
          .foregroundStyle(p.ink)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.leading, 8)
          .overlay(alignment: .leading) {
            Rectangle().fill(p.warning.opacity(0.7)).frame(width: 2)
          }
        Text("Counter-source: \(counter.host)")
          .font(UIStyle.microMono)
          .foregroundStyle(p.faint)
      } else {
        Text("A cross-check found conflicting evidence for this source.")
          .font(UIStyle.meta)
          .foregroundStyle(p.secondary)
      }
    }
    .padding(12)
    .frame(width: 280, alignment: .leading)
  }

  private var sectionsList: some View {
    VStack(alignment: .leading, spacing: 4) {
      ForEach(Array(primarySources.enumerated()), id: \.element.id) { idx, source in
        let complete = isSectionComplete(source)
        let active = job.runnable && !complete && (job.sources.firstIndex(where: { $0.id == source.id }) == job.next || job.sources.firstIndex(where: { $0.id == source.id }) == job.nextCheck)
        let words = wordCount(for: source)
        let citedDomains = citedSourceDomains(for: source)

        HStack(spacing: 6) {
          Text("\(idx + 1)")
            .font(UIStyle.microMono)
            .foregroundStyle(p.faint)
            .frame(width: 14, alignment: .leading)

          Text(source.question)
            .font(UIStyle.micro)
            .foregroundStyle(complete ? p.ink : p.secondary)
            .lineLimit(1)

          Spacer(minLength: 4)

          if words > 0 {
            Text("\(words)w")
              .font(UIStyle.microMono)
              .foregroundStyle(p.faint)
          }

          Text(sectionStatusText(source: source, complete: complete, active: active))
            .font(UIStyle.font(10, weight: .medium))
            .foregroundStyle(complete ? p.success : (active ? p.accent : p.faint))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background((complete ? p.success : p.accent).opacity(complete ? 0.12 : (active ? 0.12 : 0.06)), in: Capsule())
            .affectShimmer(active: active && !reducesMotion)

          HStack(spacing: -4) {
            ForEach(citedDomains.prefix(3), id: \.self) { domain in
              SourceLogoBadge(domain: domain, size: 14)
                .overlay(Circle().strokeBorder(p.card, lineWidth: 1))
            }
          }
        }
        .padding(.vertical, 2)
      }
    }
  }

  private var footerRow: some View {
    HStack(spacing: 8) {
      Text("Sources \(job.completed)/\(job.sources.count) · Citations \(totalCitations) · Words \(totalWords)")
        .font(UIStyle.microMono)
        .foregroundStyle(p.secondary)
        .lineLimit(1)

      Spacer(minLength: 6)

      SectionProgressRing(done: completedSections, total: max(1, primarySources.count))
    }
    .padding(.top, 2)
  }

  private var actionRow: some View {
    HStack(spacing: 8) {
      if job.state == .paused {
        Button("Continue") {
          do { try research.resume(job.id); actionError = nil }
          catch { actionError = error.localizedDescription }
        }.buttonStyle(QuietButton())
        Button("End research") { research.end(job.id) }.buttonStyle(QuietButton())
      }
      if job.completed > 0 {
        ShareLink("Save findings…", item: job.report).buttonStyle(QuietButton())
      }
    }
  }

  private enum SourceStatus: Equatable {
    case supported, disputed, active, queued, unavailable
  }

  private func sourceStatus(_ source: ResearchJob.Source, index: Int) -> SourceStatus {
    if source.state == .unavailable { return .unavailable }
    if source.state == .checked {
      if hasDispute(source) { return .disputed }
      return .supported
    }
    if job.runnable && job.next == index { return .active }
    return .queued
  }

  private func hasDispute(_ source: ResearchJob.Source) -> Bool {
    if source.claimCheck?.claims.contains(where: { $0.outcome == .disputed }) == true { return true }
    return job.sources.contains { other in
      other.claimCheck?.claims.contains { claim in
        claim.evidence.contains { $0.sourceID == source.id && $0.relation == .contradicts }
      } == true
    }
  }

  private func counterQuote(for source: ResearchJob.Source) -> (quote: String, host: String)? {
    if let claim = source.claimCheck?.claims.first(where: { $0.outcome == .disputed }),
       let ev = claim.evidence.first(where: { $0.relation == .contradicts }),
       let target = job.sources.first(where: { $0.id == ev.sourceID }) {
      return (ev.quote, hostName(target.url))
    }
    for other in job.sources {
      if let claim = other.claimCheck?.claims.first(where: { $0.evidence.contains { $0.sourceID == source.id && $0.relation == .contradicts } }),
         let ev = claim.evidence.first(where: { $0.sourceID == source.id && $0.relation == .contradicts }) {
        return (ev.quote, hostName(other.url))
      }
    }
    return nil
  }

  private func isSectionComplete(_ source: ResearchJob.Source) -> Bool {
    guard source.state == .checked else { return source.state == .unavailable }
    if job.checksEnabled == true { return source.claimCheck != nil }
    return true
  }

  private func sectionStatusText(source: ResearchJob.Source, complete: Bool, active: Bool) -> String {
    if source.state == .unavailable { return "Skipped" }
    if complete { return "Done" }
    if active {
      switch source.state {
      case .pending: return "Reading…"
      case .fetched: return "Extracting…"
      case .checked: return "Checking…"
      case .unavailable: return "Skipped"
      }
    }
    return "Queued"
  }

  private func citedSourceDomains(for source: ResearchJob.Source) -> [String] {
    var domains = [hostName(source.url)]
    if let claims = source.claimCheck?.claims {
      for ev in claims.flatMap(\.evidence) {
        if let target = job.sources.first(where: { $0.id == ev.sourceID }) {
          let h = hostName(target.url)
          if !domains.contains(h) { domains.append(h) }
        }
      }
    }
    return domains
  }

  private func wordCount(for source: ResearchJob.Source) -> Int {
    source.findings.reduce(0) { sum, finding in
      sum + finding.answer.split(whereSeparator: \.isWhitespace).count
    }
  }

  private func hostName(_ url: String) -> String {
    let raw = URL(string: url)?.host ?? url
    return raw.hasPrefix("www.") ? String(raw.dropFirst(4)) : raw
  }

  private func sourceTitle(_ source: ResearchJob.Source) -> String {
    if let first = source.findings.first?.answer, !first.isEmpty { return first }
    return source.question
  }
}

private struct SourceLogoBadge: View {
  let domain: String
  let size: CGFloat
  @Environment(\.palette) private var p

  var body: some View {
    let letter = domain.first.map { String($0).uppercased() } ?? "?"
    ZStack {
      Circle().fill(p.raised)
      Text(letter)
        .font(UIStyle.font(size * 0.52, weight: .semibold))
        .foregroundStyle(p.secondary)
    }
    .frame(width: size, height: size)
    .overlay(Circle().strokeBorder(p.hairline, lineWidth: 0.75))
    .accessibilityHidden(true)
  }
}

private struct SectionProgressRing: View {
  let done: Int
  let total: Int
  @Environment(\.palette) private var p

  var body: some View {
    let fraction = total > 0 ? Double(done) / Double(total) : 0
    HStack(spacing: 4) {
      ZStack {
        Circle().stroke(p.line, lineWidth: 2)
        Circle()
          .trim(from: 0, to: fraction)
          .stroke(done == total ? p.success : p.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
          .rotationEffect(.degrees(-90))
      }
      .frame(width: 12, height: 12)
      Text("\(done)/\(total)")
        .font(UIStyle.microMono)
        .foregroundStyle(p.faint)
    }
    .accessibilityLabel("\(done) of \(total) sections complete")
  }
}

/// A checked report as claims tied to their pages (affectUI Cited Answer): each claim carries a
/// number for the page it was quoted from and for each page the claim check compared it with.
/// Pressing a number lights the claim and unfolds that page with the exact passage Serein
/// matched on its saved copy; pressing it again folds it. Hovering highlights the claim and
/// previews the quoted passage in a popover.
struct ResearchCitedReport: View {
  let job: ResearchJob
  @Environment(\.palette) private var p
  @Environment(\.reducesMotion) private var reducesMotion

  /// The open claim and which of its citations shows. `--ui-affect-cited-answer open` opens the first.
  @State private var open: (claim: Int, citation: Int)? = CommandLine.arguments.contains("--ui-preview")
    && CommandLine.arguments.drop(while: { $0 != "--ui-affect-cited-answer" }).dropFirst().first == "open" ? (claim: 0, citation: 0) : nil
  @State private var hoveredClaim: Int?
  @State private var hoveredCitation: (claim: Int, citation: Int)?

  var body: some View {
    let cited = CitedAnswer(research: job)
    VStack(alignment: .leading, spacing: 12) {
      Text("Claims and their pages").font(AssistantType.meta).foregroundStyle(p.secondary)
      ForEach(cited.claims.indices, id: \.self) { index in
        let claim = cited.claims[index]
        let lit = open?.claim == index || hoveredClaim == index || hoveredCitation?.claim == index
        VStack(alignment: .leading, spacing: 8) {
          Text(claim.text).font(AssistantType.body).foregroundStyle(p.ink)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(lit ? p.accent.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
            .animation(reducesMotion ? nil : AffectMotion.hover, value: lit)
            .onHover { hovering in
              hoveredClaim = hovering ? index : (hoveredClaim == index ? nil : hoveredClaim)
            }
          HStack(spacing: 6) {
            ForEach(claim.citations.indices, id: \.self) { place in
              let citation = claim.citations[place]
              let host = cited.source(citation.number)?.host ?? ""
              let shown = open?.claim == index && open?.citation == place
              let isHovered = hoveredCitation?.claim == index && hoveredCitation?.citation == place
              Button { open = shown ? nil : (claim: index, citation: place) } label: {
                CitationNumber(number: citation.number, open: shown || isHovered)
              }
              .buttonStyle(.plain).help("\(citation.role) \(host)")
              .accessibilityLabel("\(citation.role) source \(citation.number), \(host)")
              .onHover { hovering in
                hoveredCitation = hovering ? (claim: index, citation: place) : (isHovered ? nil : hoveredCitation)
              }
              .popover(isPresented: Binding(
                get: { isHovered && !shown },
                set: { if !$0 && isHovered { hoveredCitation = nil } }
              )) {
                quotedPassagePopover(host: host, citation: citation)
              }
            }
            if let outcome = claim.outcome {
              Text(outcome).font(UIStyle.micro).foregroundStyle(p.faint).lineLimit(1)
            }
          }
          if let open, open.claim == index, claim.citations.indices.contains(open.citation),
            let source = cited.source(claim.citations[open.citation].number)
          {
            CitedSourceCard(source: source, quote: claim.citations[open.citation].quote,
              note: claim.citations[open.citation].role + ". The passage matches Serein's saved copy of the page. That shows where the words came from, not that they are true.")
          }
        }
      }
    }
  }

  private func quotedPassagePopover(host: String, citation: CitedAnswer.Claim.Citation) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        CitationNumber(number: citation.number, open: true)
        Text(host).font(UIStyle.metaStrong).foregroundStyle(p.ink)
        Spacer(minLength: 4)
        Text(citation.role).font(UIStyle.micro).foregroundStyle(p.faint)
      }
      Text("\u{201C}" + citation.quote + "\u{201D}")
        .font(UIStyle.meta)
        .foregroundStyle(p.ink)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, 8)
        .overlay(alignment: .leading) {
          Rectangle().fill(p.accent.opacity(0.6)).frame(width: 2)
        }
    }
    .padding(12)
    .frame(width: 300, alignment: .leading)
  }
}
