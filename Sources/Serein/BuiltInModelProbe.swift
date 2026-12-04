#if DEBUG
import Foundation
import SereinCore

/// `--verify-builtin-model`: a first message on a Mac with no AI app, in an isolated library.
/// The chat falls back to the built-in model, which starts, connects and answers through Serein's
/// own direct route. Needs SEREIN_LLAMA_SERVER and SEREIN_BUILTIN_MODEL_FILE (nothing downloads).
enum BuiltInModelProbe {
  @MainActor static func run() async throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("serein-builtin-\(UUID().uuidString)", isDirectory: true)
    try files.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    let browser = try BrowserModel(root: root)
    let registry = HarnessRegistry.shared
    registry.probesEnabled = false
    registry.configure(library: browser.library)
    let store = ProviderStore.shared
    store.configure(library: browser.library, background: false)
    await store.setup?.value
    guard store.connection(BuiltInModel.connectionID) == nil, AgentModel.builtInUsable else {
      throw SereinError.invalid("The built-in model is already connected, or this Mac cannot run it.")
    }
    let agent = AgentModel(browser: browser, discoverProviders: false)
    agent.mode = .answer
    for mode in ["answer", "anywhere", "research", "page", "project"] {
      print("verdict opencode \(mode): \(registry.verdict(.opencode, mode: mode, edits: false, permission: .supervised).reason ?? "allowed")")
    }
    print("assistant refusal opencode: \(RelayOrchestrator.assistantRouteRefusal(.opencode) ?? "none")")
    if ProcessInfo.processInfo.environment["SEREIN_PROBE_VERDICTS_ONLY"] != nil { return }

    // The model picker lists it, selectable, before anything is downloaded.
    let listed = HarnessRegistry.shared.models(.opencode)
    guard listed.first?.id == BuiltInModel.modelID, listed.first?.name == BuiltInModel.displayName else {
      throw SereinError.invalid("The picker does not list the built-in model first under OpenCode: \(listed.map(\.id))")
    }
    guard let route = agent.routes(.opencode, models: [BuiltInModel.modelID]).first, route.selectable, route.installed else {
      throw SereinError.invalid("The built-in model's row is greyed in the picker.")
    }
    guard agent.canThink(.opencode) else { throw SereinError.invalid("Serein says it cannot think with the built-in model.") }
    print("PASS: the picker lists \(BuiltInModel.displayName), selectable, before its download")
    // Another AI app is set up and OpenCode is not: a task sent to the built-in model before its
    // server is up stays on it (it went to the other app's default model, unasked).
    agent.available[.claude] = "/usr/bin/true"
    let other = agent.standIn(for: .opencode, .answer, edits: false)
    let kept = try await agent.dispatch("Reply with exactly these words and nothing else: KEPT OK", into: nil, create: true,
      as: AgentModel.DispatchTarget(mode: .answer, provider: .opencode, model: BuiltInModel.modelID))
    agent.available[.claude] = nil
    let keptAt = Date()
    func keptReply() -> String? {
      agent.conversations.first { $0.id == kept }?.messages.last { $0.role == "assistant" && !$0.text.isEmpty }?.text
    }
    while Date().timeIntervalSince(keptAt) < 240 {
      if keptReply() != nil && agent.hub.run(for: kept) == nil { break }
      try await Task.sleep(nanoseconds: 200_000_000)
    }
    let keptChat = agent.conversations.first { $0.id == kept }
    print("kept: stand-in=\(other?.rawValue ?? "none") provider=\(keptChat?.provider.rawValue ?? "-") model=\(keptChat?.model ?? "-") reply=\(keptReply() ?? "none")")
    guard other == .claude else { throw SereinError.invalid("No other AI app stood ready to take the task, so this step proves nothing.") }
    guard keptChat?.provider == .opencode, keptChat?.model == BuiltInModel.modelID, keptReply() != nil else {
      throw SereinError.invalid("A task on the built-in model left it for \(keptChat?.provider.rawValue ?? "-") \(keptChat?.model ?? "-").")
    }
    print("PASS: with another AI app set up, a task on the built-in model stays on it")
    // The steps below start from a stopped server, as before.
    BuiltInModelHost.shared.quit()
    agent.clear()
    agent.mode = .answer
    print("before: provider=\(agent.provider.rawValue) model=\(agent.model.isEmpty ? "-" : agent.model)")
    var statuses: [String] = []
    let watch = agent.$status.sink { if statuses.last != $0 { statuses.append($0) } }
    defer { watch.cancel() }
    let started = Date()
    agent.send("Reply with exactly these words and nothing else: BUILT-IN OK")
    // Starting the server, then the turn; a cold load can take a while.
    func replied() -> AgentMessage? { agent.messages.last { $0.role == "assistant" && !$0.text.isEmpty } }
    while Date().timeIntervalSince(started) < 240 {
      if agent.error != nil || (replied() != nil && !agent.running) { break }
      try await Task.sleep(nanoseconds: 200_000_000)
    }
    print("statuses: \(statuses)")
    print("after: provider=\(agent.provider.rawValue) model=\(agent.model) host=\(BuiltInModelHost.shared.state)")
    print("connection: \(store.connection(BuiltInModel.connectionID).map { "\($0.baseURL) direct=\($0.directHTTP ?? false) models=\($0.models)" } ?? "none")")
    print("seconds: \(Int(Date().timeIntervalSince(started)))")
    print("first: running=\(agent.running) last=\(agent.messages.suffix(2).map { $0.role + ":" + $0.text.prefix(120) })")
    if let error = agent.error { throw SereinError.invalid("The chat refused: \(error)") }
    guard let reply = replied() else { throw SereinError.invalid("No reply within 240 s.") }
    print("reply: \(reply.text)")
    guard agent.provider == .opencode, agent.model == BuiltInModel.modelID, reply.text.contains("BUILT-IN OK") else {
      throw SereinError.invalid("The reply did not come from the built-in model as asked.")
    }
    print("PASS: a first message with no AI app is answered by the built-in model")

    // The server stops (as after a relaunch or a crash): the next message starts it again.
    BuiltInModelHost.shared.quit()
    guard !BuiltInModelHost.shared.serving else { throw SereinError.invalid("A stopped server still counts as serving.") }
    let count = agent.messages.filter { $0.role == "assistant" }.count
    let again = Date()
    agent.send("Reply with exactly these words and nothing else: AGAIN OK")
    while Date().timeIntervalSince(again) < 240 {
      if agent.error != nil || (agent.messages.filter { $0.role == "assistant" }.count > count && !agent.running) { break }
      try await Task.sleep(nanoseconds: 200_000_000)
    }
    if let error = agent.error { throw SereinError.invalid("The second message was refused: \(error)") }
    print("second: \(Int(Date().timeIntervalSince(again))) s serving=\(BuiltInModelHost.shared.serving) host=\(BuiltInModelHost.shared.state) running=\(agent.running) status=\(agent.status) last=\(agent.messages.suffix(2).map { $0.role + ":" + $0.text.prefix(120) })")
    guard let second = replied(), agent.messages.filter({ $0.role == "assistant" }).count > count, BuiltInModelHost.shared.serving else {
      throw SereinError.invalid("The second message got no reply from a restarted server.")
    }
    print("second followed the words exactly: \(second.text.contains("AGAIN OK"))")
    print("PASS: after the server stops, the next message starts it again (\(Int(Date().timeIntervalSince(again))) s)")

    // An assistant's task (dispatch) with no AI app runs on the built-in model too.
    let task = try await agent.dispatch("Reply with exactly these words and nothing else: TASK OK", into: nil, create: true,
      as: AgentModel.DispatchTarget(mode: .answer, provider: .codex))
    let begun = Date()
    func taskReply() -> String? {
      agent.conversations.first { $0.id == task }?.messages.last { $0.role == "assistant" && !$0.text.isEmpty }?.text
    }
    while Date().timeIntervalSince(begun) < 240 {
      if taskReply() != nil && agent.hub.run(for: task) == nil { break }
      try await Task.sleep(nanoseconds: 200_000_000)
    }
    let saved = agent.conversations.first { $0.id == task }
    print("task: \(Int(Date().timeIntervalSince(begun))) s provider=\(saved?.provider.rawValue ?? "-") model=\(saved?.model ?? "-") reply=\(taskReply() ?? "none")")
    guard let words = taskReply(), saved?.model == BuiltInModel.modelID else {
      throw SereinError.invalid("The task got no reply from the built-in model.")
    }
    print("task followed the words exactly: \(words.contains("TASK OK"))")
    print("PASS: an assistant's task with no AI app runs on the built-in model (thread \(task.prefix(8)))")

    // A new chat on another app, moved onto the built-in model in the picker, answers with it.
    agent.clear()
    agent.mode = .answer
    agent.provider = .codex
    agent.model = ""
    agent.switchModel(chat: agent.conversationID, route: route)
    guard agent.provider == .opencode, agent.model == BuiltInModel.modelID else {
      throw SereinError.invalid("Picking the built-in model left the chat on \(agent.provider.rawValue) \(agent.model).")
    }
    let picked = Date()
    agent.send("Reply with exactly these words and nothing else: PICKED OK")
    while Date().timeIntervalSince(picked) < 240 {
      if agent.error != nil || (replied() != nil && !agent.running) { break }
      try await Task.sleep(nanoseconds: 200_000_000)
    }
    if let error = agent.error { throw SereinError.invalid("The picked model was refused: \(error)") }
    guard replied()?.text.contains("PICKED OK") == true else {
      throw SereinError.invalid("The picked model gave no reply: \(agent.messages.suffix(1).map(\.text))")
    }
    print("PASS: a chat moved onto the built-in model in the picker answers with it")
    try await large(agent)
    BuiltInModelHost.shared.quit()
  }

  /// With SEREIN_BUILTIN_LARGE_MODEL_FILE set: a task on the 27B restarts the server with it and
  /// answers, saying its own name; a task on the 8B after it switches back.
  @MainActor private static func large(_ agent: AgentModel) async throws {
    guard ProcessInfo.processInfo.environment["SEREIN_BUILTIN_LARGE_MODEL_FILE"] != nil else {
      print("SKIP: no SEREIN_BUILTIN_LARGE_MODEL_FILE, so the 27B is not tried")
      return
    }
    let host = BuiltInModelHost.shared
    guard HarnessRegistry.shared.models(.opencode).prefix(2).map(\.id) == BuiltInModel.all.map(\.modelID) else {
      throw SereinError.invalid("The picker does not list both built-in models first: \(HarnessRegistry.shared.models(.opencode).map(\.id))")
    }
    func run(_ words: String, on model: BuiltInModel.Model) async throws -> (String, Int) {
      let begun = Date()
      let thread = try await agent.dispatch(words, into: nil, create: true,
        as: AgentModel.DispatchTarget(mode: .answer, provider: .opencode, model: model.modelID))
      func reply() -> String? {
        agent.conversations.first { $0.id == thread }?.messages.last { $0.role == "assistant" && !$0.text.isEmpty }?.text
      }
      while Date().timeIntervalSince(begun) < 480 {
        if reply() != nil && agent.hub.run(for: thread) == nil { break }
        try await Task.sleep(nanoseconds: 200_000_000)
      }
      let saved = agent.conversations.first { $0.id == thread }
      guard let text = reply(), saved?.model == model.modelID, host.loaded == model else {
        throw SereinError.invalid("No reply from \(model.displayName): chat on \(saved?.model ?? "-"), server on \(host.loaded?.alias ?? "none").")
      }
      return (text, Int(Date().timeIntervalSince(begun)))
    }
    let (named, took) = try await run("Which model are you? Answer in one short sentence.", on: BuiltInModel.large)
    print("large: \(took) s, server=\(host.loaded?.alias ?? "-") reply=\(named)")
    guard named.contains("3.8") else { throw SereinError.invalid("The 27B did not say its own name.") }
    print("PASS: a task on Qwen3.8 27B restarts the server with it and answers with its own name (\(took) s)")
    let (back, again) = try await run("Reply with exactly these words and nothing else: BACK OK", on: BuiltInModel.standard)
    print("back: \(again) s, server=\(host.loaded?.alias ?? "-") reply=\(back)")
    print("PASS: a task on the 8B after it switches the server back (\(again) s)")
  }
}
#endif
