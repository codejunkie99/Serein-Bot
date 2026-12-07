import AppKit
import os
import SereinCore

/// Sends Serein's assistant's message to one of the person's AI app chats (`session_send`) through
/// that app's own CLI, with no window, as the thread's reply does (LinkedSessionMonitor.reply):
/// the CLI writes the turn to the app's own store, where the app, Serein's lists and
/// `session_read` see it. What may be sent is `SessionSend.plan`; the approval card is the tool's.
/// One send per chat at a time; each ends at the relay's limits, and when Serein quits.
@MainActor final class SessionSender {
  static let shared = SessionSender()
  private var quitObserver: Any?
  private init() {
    quitObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { _ in MainActor.assumeIsolated { SessionSender.shared.stopAll() } }
  }

  struct Job {
    var process: Process
    var driver: HarnessDriver
    var app: String
    /// The chat the message went on in: the original, or the copy once known.
    var link: SessionLink
    var copy: Bool
    /// Into the live session, and when it is delivered there.
    var delivery: SessionSend.Delivery?
    var started: Date
    var ended: Date?
    var ok = false
    /// Claude Code's reply from its JSON, or why the send stopped.
    var reply: String?
    var problem: String?
  }
  /// By the chat id the assistant named ("<harness>:<id>").
  private(set) var jobs: [String: Job] = [:]
  private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

  /// One send, decided before the person is asked: where it goes and how.
  struct Prepared {
    var chatID: String
    var chat: DiscoveredSession
    var link: SessionLink
    var driver: HarnessDriver
    var app: String
    var executable: String
    var folder: String?
    var plan: SessionSend.Plan
  }

  /// Decides the send (`SessionSend.plan`) from what the chat's app says now; a refusal throws,
  /// so the person is never asked for a send that cannot happen.
  func prepare(chatID: String, chat: DiscoveredSession, link: SessionLink, after: Bool) async throws -> Prepared {
    guard let driver = HarnessDriver(rawValue: link.driver) else { throw SereinError.invalid("Serein cannot send to this chat.") }
    let app = Provider(driver).name
    if let job = jobs[chatID], job.ended == nil {
      throw SereinError.invalid("Serein is still sending a message to this \(app) chat. Wait for it with session_send and no text, or read it with session_read.")
    }
    guard let executable = HarnessRegistry.shared.executable(Provider(driver)) else {
      throw SereinError.invalid("\(app) is not installed on this Mac, so Serein cannot send to its chats.")
    }
    let folder = chat.cwd.isEmpty ? nil : chat.cwd
    var state = ExternalSessionStore.shared.sessions.first(where: { $0.id == chatID })?.state
    let live = await Self.live(driver, id: link.nativeID, executable: executable, folder: folder)
    if live == true, state == nil || state == .open { state = .running }
    // A live session gets the message in place, so whether another app holds it does not matter.
    let held = live == nil ? await Self.held(driver, link: link, executable: executable, cwd: folder) : false
    let plan = SessionSend.plan(driver, app: app, state: state, held: held, live: live != nil, after: after)
    if case .refuse(let why) = plan { throw SereinError.invalid(why) }
    return Prepared(chatID: chatID, chat: chat, link: link, driver: driver, app: app, executable: executable, folder: folder, plan: plan)
  }

  /// Starts the send and returns at once; `wait` follows it.
  func send(_ prepared: Prepared, text: String) async throws -> Job {
    let (chatID, driver, executable, folder) = (prepared.chatID, prepared.driver, prepared.executable, prepared.folder)
    if let job = jobs[chatID], job.ended == nil {
      throw SereinError.invalid("Serein is still sending a message to this \(prepared.app) chat.")
    }
    var link = prepared.link
    var fork: String?
    let command: (arguments: [String], stdin: String?)
    switch prepared.plan {
    case .refuse(let why): throw SereinError.invalid(why)
    case .steer(let delivery):
      // Into the live session; the job then follows it until its agent stops.
      guard let prompt = SessionSend.openCodePrompt(link.nativeID, text: text, delivery: delivery),
        let wait = SessionSend.openCodeWait(link.nativeID)
      else { throw SereinError.invalid("Serein cannot send to this \(prepared.app) chat.") }
      let environment = HarnessRegistry.shared.environment(Provider(driver), executable: executable)
      let result = await HarnessProbe.run(executable, prompt, environment: environment, timeout: 30, cwd: folder.map { URL(fileURLWithPath: $0) })
      guard result.code == 0, SessionSend.openCodeQueued(result.output) else {
        let last = result.output.split(separator: "\n").last.map(String.init) ?? ""
        throw SereinError.invalid("\(prepared.app) did not take the message\(last.isEmpty ? "." : ": " + AgentPrivacy.redact(last, limit: 200))")
      }
      command = (wait, nil)
    case .send, .copy:
      if prepared.plan == .copy {
        switch driver {
        case .codex:
          let copy = try await CodexAppServer.shared(executable).fork(thread: link.nativeID, cwd: folder, checkConfig: false)
          link = link.moved(to: copy, file: nil)
        case .pi, .ohMyPi:
          guard let file = link.file else { throw SereinError.invalid("Serein could not find this \(prepared.app) chat's file.") }
          let copy = try LinkedSessionMonitor.forkPi(file, driver: driver)
          link = link.moved(to: copy.id, file: copy.file)
        default:
          fork = SessionSend.forkID(driver)
        }
      }
      guard let built = SessionSend.command(driver, id: link.nativeID, file: link.file, prompt: text, fork: fork) else {
        throw SereinError.invalid("Serein cannot send to this \(prepared.app) chat.")
      }
      command = built
    }
    let app = prepared.app
    let process = LinkedSessionMonitor.replyProcess(command.arguments, driver: driver, executable: executable, folder: folder)
    let input = Pipe()
    let output = Pipe()
    process.standardInput = command.stdin == nil ? FileHandle.nullDevice : input
    process.standardOutput = output
    process.standardError = output
    let tail = OSAllocatedUnfairLock(initialState: Data())
    let lastOutput = OSAllocatedUnfairLock(initialState: Date())
    output.fileHandleForReading.readabilityHandler = { handle in
      let chunk = handle.availableData
      // Claude Code's JSON can be long: keep enough of it to read the reply.
      tail.withLock { $0 = ($0 + chunk).suffix(256_000) }
      lastOutput.withLock { $0 = Date() }
    }
    let started = Date()
    var job = Job(process: process, driver: driver, app: app, link: link, copy: prepared.plan == .copy, started: started)
    if case .steer(let delivery) = prepared.plan { job.delivery = delivery }
    process.terminationHandler = { [weak self] process in
      output.fileHandleForReading.readabilityHandler = nil
      let status = process.terminationStatus
      let reason = process.terminationReason
      let said = String(decoding: tail.withLock { $0 }, as: UTF8.self)
      Task { @MainActor in self?.ended(chatID, ok: status == 0 && reason == .exit, said: said, fork: fork) }
    }
    try ProcessGroup.configure(process)
    try process.run()
    jobs[chatID] = job
    if let stdin = command.stdin {
      let handle = input.fileHandleForWriting
      _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
      let data = Data(stdin.utf8)
      DispatchQueue.global(qos: .userInitiated).async {
        try? handle.write(contentsOf: data)
        try? handle.close()
      }
    }
    watch(chatID, process: process, file: link.file, lastOutput: { lastOutput.withLock { $0 } })
    return job
  }

  /// Waits up to `seconds` for the chat's send to end, and returns it as it is then.
  func wait(_ chatID: String, seconds: Int) async -> Job? {
    guard let job = jobs[chatID] else { return nil }
    guard job.ended == nil, seconds > 0 else { return job }
    await withTaskGroup(of: Void.self) { group in
      group.addTask { @MainActor in
        await withCheckedContinuation { self.waiters[chatID, default: []].append($0) }
      }
      group.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000) }
      await group.next()
      group.cancelAll()
      // The timer won: release the waiter so the group can end.
      self.release(chatID)
    }
    return jobs[chatID]
  }

  /// Ends every send (Serein quits).
  func stopAll() {
    for job in jobs.values where job.ended == nil { ProcessGroup.terminate(job.process) }
  }

  private func release(_ chatID: String) {
    let waiting = waiters.removeValue(forKey: chatID) ?? []
    for waiter in waiting { waiter.resume() }
  }

  private func ended(_ chatID: String, ok: Bool, said: String, fork: String?) {
    guard var job = jobs[chatID] else { return }
    job.ended = Date()
    job.ok = ok && job.problem == nil
    if job.delivery != nil {
      // A live session's reply is read from its own service when the send ends (`liveReply`).
    } else if job.driver == .claude, let result = SessionSend.claudeResult(said) {
      job.reply = result.reply
      if let session = result.session, session != job.link.nativeID {
        job.link = job.link.moved(to: session, file: LinkedSessionMonitor.claudeTranscript(session))
      }
    } else if fork != nil, let copy = LinkedSessionMonitor.copy(of: job.link, driver: job.driver, fork: fork, since: job.started.addingTimeInterval(-2)) {
      job.link = job.link.moved(to: copy.id, file: copy.file)
    }
    if !ok, job.problem == nil {
      let last = said.split(separator: "\n").last.map(String.init) ?? ""
      job.problem = "\(job.app) stopped before it answered\(last.isEmpty ? "." : ": " + String(AgentPrivacy.redact(last, limit: 300)))"
    }
    jobs[chatID] = job
    // The chat's file changed, so the session watcher reads it again by itself.
    release(chatID)
  }

  /// The relay's limits (60 min in all, 10 min with nothing new): nothing printed and nothing
  /// written beside the chat for 10 minutes ends the send, as the thread's reply does.
  private func watch(_ chatID: String, process: Process, file: String?, lastOutput: @escaping @Sendable () -> Date) {
    let folder = file.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
    Task { @MainActor [weak self] in
      while true {
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        guard let self, let job = self.jobs[chatID], job.process === process, job.ended == nil else { return }
        let written = folder.flatMap {
          try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.contentModificationDateKey])
        }?.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max()
          ?? .distantPast
        let breach = RelayOrchestrator.limits.breach(startedAt: job.started, lastEventAt: max(lastOutput(), written))
        // A live session is the person's: Serein only stops following it, never stops the session.
        if breach != nil, job.delivery != nil {
          self.jobs[chatID]?.problem = "Serein stopped following this chat; \(job.app) may still be working on it. Read it with session_read."
          ProcessGroup.terminate(process)
          return
        }
        switch breach {
        case .hard(let minutes):
          self.jobs[chatID]?.problem = "Stopped after \(minutes) minutes, the limit for one message."
        case .idle(let minutes):
          self.jobs[chatID]?.problem = TurnFailure.stoppedAnswering(job.app, minutes: minutes)
        case nil: continue
        }
        ProcessGroup.terminate(process)
        return
      }
    }
  }

  /// The session in its app's own server, where one takes messages (OpenCode 2's shared service):
  /// nil when there is none or it does not have this session; true while its agent works.
  static func live(_ driver: HarnessDriver, id: String, executable: String, folder: String?) async -> Bool? {
    guard SessionSend.liveDrivers.contains(driver), driver == .opencode,
      OpenCodeAPI(version: HarnessRegistry.shared.snapshots[driver]?.version) == .v2,
      let get = SessionSend.openCodeGet(id)
    else { return nil }
    let environment = HarnessRegistry.shared.environment(Provider(driver), executable: executable)
    let cwd = folder.map { URL(fileURLWithPath: $0) }
    // `opencode api` starts the service when it is stopped: ask first, so Serein never starts it.
    let status = await HarnessProbe.run(executable, ["service", "status"], environment: environment, timeout: 10, cwd: cwd)
    guard status.code == 0, SessionSend.openCodeServiceUp(status.output) else { return nil }
    guard await HarnessProbe.run(executable, get, environment: environment, timeout: 15, cwd: cwd).code == 0 else { return nil }
    let active = await HarnessProbe.run(executable, SessionSend.openCodeActive, environment: environment, timeout: 15, cwd: cwd)
    return SessionSend.openCodeRunning(active.output).contains(id)
  }

  /// The newest reply of a live session, from its app's own service.
  static func liveReply(_ job: Job) async -> String? {
    guard job.delivery != nil, let args = SessionSend.openCodeMessages(job.link.nativeID),
      let executable = HarnessRegistry.shared.executable(Provider(job.driver))
    else { return nil }
    let environment = HarnessRegistry.shared.environment(Provider(job.driver), executable: executable)
    let result = await HarnessProbe.run(executable, args, environment: environment, timeout: 20)
    return result.code == 0 ? SessionSend.openCodeLastReply(result.output) : nil
  }

  /// Another app may hold the chat: as `LinkedSessionMonitor.prepareSend` and `held` judge it.
  static func held(_ driver: HarnessDriver, link: SessionLink, executable: String, cwd: String?) async -> Bool {
    switch driver {
    case .claude:
      let environment = HarnessRegistry.shared.environment(.claude, executable: executable)
      return await LinkedSessionMonitor.claudeHeld(link.nativeID, executable: executable, environment: environment, cwd: cwd)
    case .codex:
      let executables = Dictionary(uniqueKeysWithValues: HarnessRegistry.shared.snapshots.compactMap { driver, snapshot in
        snapshot.path.map { (driver, $0) }
      })
      let path = link.file ?? LinkedSessionMonitor.codexRollout(link.nativeID)
      return await LinkedSessionMonitor.heldElsewhere(path: path, executables: executables)
    default:
      return await LinkedSessionMonitor.held(driver, cwd: cwd)
    }
  }
}
