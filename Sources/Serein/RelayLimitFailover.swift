import Foundation
import SereinCore

/// An assistant at its AI app's usage limit continues on a backup by itself through the same
/// path as Use another AI app… (`continueElsewhere`), and goes back at the start of its first
/// turn after the reset. The rules are pure, in SereinCore/LimitFailover.swift.
extension RelayOrchestrator {
  static let limitFailoversFile = "relay/limit-failovers.json"

  /// R20: a card waits on the person for `task`: a secure card or person step (keyed by task), or
  /// an approval in its chat. A chat with no task passes its thread id.
  func holdsCard(task: String) -> Bool {
    let thread = browser.threadID(forTask: task) ?? task
    return browser.secureCards.holdsCard(task: task) || cardThreads.contains(thread)
      || approvals.contains { $0.threadID == thread }
  }

  /// Return the held turn to resend only after the route changed and the same chat still owns it.
  func switchHeldRoute(_ id: String, step: ModelFallback.Step, assistant: String, byPerson: Bool) async -> Held? {
    // Route changes affect the assistant as well as the held chat. Recheck the actual hold
    // and both threads inside switchRoute, including after a paid-route confirmation waits.
    let current = {
      guard self.team.activeID == assistant, let item = self.held.first(where: { $0.id == id }) else { return false }
      guard !byPerson else { return true }
      return [item.message.threadID, self.knownMainThread(of: assistant)].compactMap { $0 }.allSatisfy { thread in
        !self.holdsCard(task: self.agent.hub.run(for: thread)?.taskID ?? thread)
      }
    }
    guard await switchRoute(step.route, for: assistant, isCurrent: current, byPerson: byPerson || !step.sameCost, atLimit: true),
      team.activeID == assistant, let item = held.first(where: { $0.id == id }),
      item.scheduled != nil || item.message.threadID == threadID else { return nil }
    return item
  }

  /// `switchRoute` is moving `id` off `from` at its usage limit: the move is kept until the reset,
  /// and the run says so.
  func failedOver(_ id: String, from: ModelRoute, to: ModelRoute, now: Date = Date()) {
    let reset = namedLimitResets[from.provider].flatMap { $0 > now ? $0 : nil }
    limitFailovers.record(.init(
      profileID: id, from: AssistantRoute(provider: from.provider, model: from.model),
      to: AssistantRoute(provider: to.provider, model: to.model), resetsAt: reset, at: now))
    guard let row = limitFailovers.rows.first(where: { $0.profileID == id }) else { return }
    let line = LimitFailover.line(
      hit: Provider(rawValue: from.provider).name, continued: Provider(rawValue: to.provider).name,
      back: Provider(rawValue: row.from.provider).name, resetsAt: row.resetsAt, now: now)
    note("\(profileName(id)) moved to \(ModelBackups.name(to)) at a usage limit", .auto)
    post(AgentMessage(role: "assistant", text: line, notice: true), into: mainThread(of: id))
  }

  /// Before an assistant's turn: back to the AI app it started on once that one's limit reset.
  func restoreAfterLimit(_ profileID: String, now: Date = Date()) {
    let current = team.profiles.first { $0.id == profileID }?.route
    switch limitFailovers.due(profileID, current: current, limitedUntil: { self.limitedApps[$0] }, now: now) {
    case .none, .wait:
      return
    case .moved:
      limitFailovers.forget(profileID)
    case .back(let row):
      let provider = Provider(rawValue: row.from.provider)
      let thread = knownMainThread(of: profileID)
      guard Self.assistantRouteRefusal(provider) == nil,
        agent.routes(provider, models: [row.from.model]).first?.selectable == true,
        !(thread.map { holdsCard(task: agent.hub.run(for: $0)?.taskID ?? $0) } ?? false), setProfileRoute(profileID, row.from)
      else { return }
      limitFailovers.forget(profileID)
      if let thread { agent.dropApprovals(chat: thread) }
      note("\(profileName(profileID)) is back on \(provider.name) after its usage limit", .auto)
      post(AgentMessage(role: "assistant", text: LimitFailover.backLine(provider.name), notice: true),
           into: thread ?? mainThread(of: profileID))
    }
  }

  /// A relay turn that parked on a secure card leaves its chat holding the card until a later
  /// turn there ends another way.
  func noteSecureCard(_ run: AgentRun) {
    guard run.spec.relay else { return }
    if run.record.outcome == .waiting, run.reportedSummary == EngineTurn.parked {
      cardThreads.insert(run.spec.threadID)
    } else {
      cardThreads.remove(run.spec.threadID)
    }
  }

  /// One step in the failover attempt chain for `LimitFailoverPill`.
  struct LimitFailoverAttempt: Identifiable, Equatable, Sendable {
    enum State: String, Equatable, Sendable {
      case rateLimited = "Rate limited"
      case trying = "Trying…"
      case upNext = "Up next"
      case waiting = "Waiting"
    }

    let id: String
    let name: String
    let state: State
    let reason: String?
  }

  /// Short remaining duration until a usage limit resets (e.g. "42m" or "1h 12m").
  static func resetDurationText(until resetsAt: Date?, now: Date = Date()) -> String? {
    guard let resetsAt, resetsAt > now else { return nil }
    let seconds = Int(ceil(resetsAt.timeIntervalSince(now)))
    let totalMinutes = max(1, (seconds + 59) / 60)
    if totalMinutes < 60 {
      return "\(totalMinutes)m"
    }
    let hours = totalMinutes / 60
    let minutes = totalMinutes % 60
    return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
  }

  /// Reset duration text (e.g. "42m") for `profileID`'s active failover, if known.
  func limitFailoverResetDuration(for profileID: String, now: Date = Date()) -> String? {
    guard let row = limitFailovers.rows.first(where: { $0.profileID == profileID }) else { return nil }
    let reset = row.resetsAt ?? namedLimitResets[row.from.provider]
    return Self.resetDurationText(until: reset, now: now)
  }

  /// Ordered attempt chain for `profileID`: failed provider, active backup, and remaining backups.
  func limitFailoverAttemptChain(for profileID: String, now: Date = Date()) -> [LimitFailoverAttempt] {
    guard let row = limitFailovers.rows.first(where: { $0.profileID == profileID }) else { return [] }
    let fromProvider = Provider(rawValue: row.from.provider)
    let toProvider = Provider(rawValue: row.to.provider)
    let resetText = limitFailoverResetDuration(for: profileID, now: now)
    let limitedReason = resetText.map { "limit \($0)" } ?? "usage limit"

    var chain: [LimitFailoverAttempt] = [
      LimitFailoverAttempt(
        id: "from-\(row.from.provider)",
        name: fromProvider.name,
        state: .rateLimited,
        reason: limitedReason
      ),
      LimitFailoverAttempt(
        id: "to-\(row.to.provider)",
        name: toProvider.name,
        state: .trying,
        reason: row.to.model.isEmpty ? nil : row.to.model
      ),
    ]

    var seen: Set<String> = [row.from.provider, row.to.provider]
    var addedUpNext = false
    for entry in ModelBackups.shared.entries {
      let key = entry.provider.rawValue
      guard !seen.contains(key), Self.assistantRouteRefusal(entry.provider) == nil else { continue }
      seen.insert(key)
      let isLimited = limitedApps[key].map { $0 > now } ?? false
      let state: LimitFailoverAttempt.State = isLimited ? .rateLimited : (addedUpNext ? .waiting : .upNext)
      if state == .upNext { addedUpNext = true }
      let entryReason = isLimited
        ? (Self.resetDurationText(until: namedLimitResets[key] ?? limitedApps[key], now: now).map { "limit \($0)" } ?? "usage limit")
        : (entry.model.isEmpty ? nil : entry.model)
      chain.append(LimitFailoverAttempt(
        id: "backup-\(key)",
        name: entry.provider.name,
        state: state,
        reason: entryReason
      ))
    }

    return chain
  }
}
