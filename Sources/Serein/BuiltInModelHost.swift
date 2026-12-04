import CryptoKit
import Darwin
import Foundation
import SereinCore

/// Serein's built-in model (BuiltInModel): the one Serein thinks with when no AI app is set up.
/// `ensure` downloads the pinned file the first time a turn needs it (checked by length and
/// SHA-256, as the speech model's), starts the bundled `llama-server` on 127.0.0.1, and connects it
/// as a keyless local provider on the direct route, so the turn runs inside Serein with no CLI.
/// The server stops when Serein quits.
@MainActor final class BuiltInModelHost: ObservableObject {
  static let shared = BuiltInModelHost()

  enum State: Equatable {
    case idle
    case downloading(Double)
    case checking
    case starting
    case ready
    case failed(String)
  }
  @Published private(set) var state = State.idle
  /// The model the running server serves, and the one being got ready (BuiltInModel.all).
  private(set) var loaded: BuiltInModel.Model?
  private var preparing = BuiltInModel.standard
  private var work: Task<Bool, Never>?
  private var server: Process?
  private var fetch: FileFetch?
  private var flag: CancelFlag?

  /// The bundled server, beside the app's own executable.
  nonisolated static var serverExecutable: URL? {
    #if DEBUG
    // For trying it from a debug build, which carries no server: a staged llama-server.
    if let other = ProcessInfo.processInfo.environment["SEREIN_LLAMA_SERVER"] { return URL(fileURLWithPath: other) }
    #endif
    guard let url = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("llama-server"),
      FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
    return url
  }
  nonisolated static var modelFile: URL? { modelFile(BuiltInModel.standard) }
  nonisolated static func modelFile(_ model: BuiltInModel.Model) -> URL? {
    #if DEBUG
    // A copy already fetched elsewhere; its length is still checked, as the download's is.
    let env = model == BuiltInModel.standard ? "SEREIN_BUILTIN_MODEL_FILE" : "SEREIN_BUILTIN_LARGE_MODEL_FILE"
    if let other = ProcessInfo.processInfo.environment[env] { return URL(fileURLWithPath: other) }
    #endif
    return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      .map { BuiltInModel.file(applicationSupport: $0, model: model) }
  }
  /// Why the standard model cannot run on this Mac, or nil.
  nonisolated static var refusal: String? { refusal(BuiltInModel.standard) }
  /// Why this model cannot run on this Mac, or nil.
  nonisolated static func refusal(_ model: BuiltInModel.Model) -> String? {
    #if arch(arm64)
    let arm64 = true
    #else
    let arm64 = false
    #endif
    if let refused = model.refusal(arm64: arm64, memory: ProcessInfo.processInfo.physicalMemory) { return refused }
    if serverExecutable == nil { return "This build of Serein has no built-in model. Connect an AI app in Settings › AI apps." }
    return nil
  }
  /// The built-in models this Mac can run, in the picker's order.
  nonisolated static var runnable: [BuiltInModel.Model] { BuiltInModel.all.filter { refusal($0) == nil } }
  /// The file is on this Mac, whole.
  nonisolated static func downloaded(_ model: BuiltInModel.Model) -> Bool {
    guard let file = modelFile(model), let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
    return Int64(size) == model.bytes
  }

  var working: Bool { work != nil }
  /// Ready and its server still running: a turn may go now. Otherwise `ensure` first (cheap when
  /// the file is here and a server answers).
  var serving: Bool { state == .ready && server?.isRunning == true }
  /// Serving this model: a turn on it may go now.
  func serving(_ model: BuiltInModel.Model) -> Bool { serving && loaded == model }
  /// The words the chat shows while it gets ready.
  var waitingWords: String {
    if case .downloading(let share) = state { return BuiltInModel.waiting(share: share, model: preparing) }
    return BuiltInModel.waiting(share: nil, model: preparing)
  }

  /// The model is downloaded, its server answers and its connection is saved: true. One call
  /// at a time does the work; others for the same model wait for it, others for the other model
  /// wait for it to finish and then restart the server with theirs.
  @discardableResult func ensure(_ model: BuiltInModel.Model = BuiltInModel.standard) async -> Bool {
    while let running = work {
      let wanted = preparing
      let ready = await running.value
      if wanted == model { return ready }
    }
    preparing = model
    let task = Task<Bool, Never> {
      let ready = await self.prepare(model)
      self.work = nil
      return ready
    }
    work = task
    return await task.value
  }

  private func prepare(_ model: BuiltInModel.Model) async -> Bool {
    if let refused = Self.refusal(model) { state = .failed(refused); return false }
    guard let file = Self.modelFile(model) else {
      state = .failed("This Mac gave Serein no folder to keep its built-in model in.")
      return false
    }
    do {
      if !Self.downloaded(model) { try await download(model, to: file) }
      state = .starting
      try await startServer(model, file: file)
      try await connect(model)
      state = .ready
      return true
    } catch {
      state = .failed(AgentPrivacy.redact(error.localizedDescription))
      return false
    }
  }

  // MARK: Download

  private func download(_ model: BuiltInModel.Model, to target: URL) async throws {
    let part = target.appendingPathExtension("download")
    let flag = CancelFlag()
    self.flag = flag
    defer { self.flag = nil; fetch = nil }
    do {
      let folder = target.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
        .volumeAvailableCapacityForImportantUsage
      if let free, free < model.bytes + (1 << 30) {
        throw SereinError.invalid("This Mac's disk has too little room for \(model.displayName) (\(model.size)).")
      }
      state = .downloading(0)
      let fetch = FileFetch(
        target: part, limit: model.bytes, what: "built-in model", from: "Hugging Face",
        host: model.source.host ?? "The server", follow: SpeechModel.mayFollow
      ) { [weak self] share in
        Task { @MainActor in
          if case .downloading = self?.state { self?.state = .downloading(share) }
        }
      }
      self.fetch = fetch
      try await fetch.run(model.source)
      if flag.isSet { throw SereinError.invalid("Cancelled.") }
      state = .checking
      let size = (try? part.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
      let sum = try await Task.detached { try fileDigest(part, SHA256.self, flag) }.value
      guard size == model.bytes, sum == model.sha256 else {
        throw SereinError.invalid("The download is not the file Serein expects.")
      }
      try? FileManager.default.removeItem(at: target)
      try FileManager.default.moveItem(at: part, to: target)
    } catch {
      try? FileManager.default.removeItem(at: part)
      throw error
    }
  }

  func cancel() {
    flag?.set()
    fetch?.cancel()
  }

  // MARK: Server

  private func startServer(_ model: BuiltInModel.Model, file: URL) async throws {
    if server?.isRunning == true, loaded == model, await Self.servesBuiltIn(model) { return }
    // Running with the other model: stop it, so this one can load (one server, one port).
    if let running = server, running.isRunning {
      running.terminate()
      for _ in 0..<40 where running.isRunning { try await Task.sleep(nanoseconds: 250_000_000) }
      if running.isRunning { kill(running.processIdentifier, SIGKILL) }
      if server === running { server = nil }
      loaded = nil
    }
    // The port answers: a server still closing (ours, just stopped), a server left from an earlier
    // Serein, or another program. Up to 5 s for it to close before calling it another program's.
    var tries = 0
    while await ProviderAPI.probe(port: BuiltInModel.port) {
      // shortcut: a server left from an earlier Serein (it crashed) is used as it is, and not stopped at quit.
      if server == nil, await Self.servesBuiltIn(model) { loaded = model; return }
      tries += 1
      guard tries < 10 else {
        throw SereinError.invalid("Another program is using port \(BuiltInModel.port), so Serein's built-in model cannot start.")
      }
      try await Task.sleep(nanoseconds: 500_000_000)
    }
    guard let executable = Self.serverExecutable else { throw SereinError.invalid(Self.refusal ?? "No built-in model.") }
    let process = Process()
    process.executableURL = executable
    process.arguments = BuiltInModel.arguments(model: file.path, serving: model)
    // Its own folder only; nothing of the person's environment (keys, proxies) goes to it.
    process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    #if DEBUG
    if let log = ProcessInfo.processInfo.environment["SEREIN_LLAMA_LOG"],
      FileManager.default.fileExists(atPath: log) || FileManager.default.createFile(atPath: log, contents: nil),
      let handle = FileHandle(forWritingAtPath: log) {
      handle.seekToEndOfFile()
      process.standardError = handle
      process.standardOutput = handle
    }
    #endif
    // A server that stops (a crash, memory pressure) is started again by the next turn's `ensure`.
    process.terminationHandler = { _ in
      Task { @MainActor in
        let host = BuiltInModelHost.shared
        if host.server === process {
          host.server = nil
          host.loaded = nil
          if host.state == .ready { host.state = .idle }
        }
      }
    }
    try process.run()
    server = process
    loaded = model
    // Loading 5 GB onto the graphics chip takes a few seconds, 17 GB longer; a cold disk longer still.
    for _ in 0..<480 {
      if !process.isRunning { throw SereinError.invalid("Serein's built-in model stopped while starting.") }
      if await Self.servesBuiltIn(model) { return }
      try await Task.sleep(nanoseconds: 500_000_000)
    }
    process.terminate()
    throw SereinError.invalid("Serein's built-in model took too long to start.")
  }

  /// The port answers with this built-in model's own id.
  private nonisolated static func servesBuiltIn(_ model: BuiltInModel.Model) async -> Bool {
    guard let url = URL(string: BuiltInModel.baseURL + "/models"),
      let (body, response) = try? await EphemeralHTTP.session(resourceTimeout: 2).data(for: URLRequest(url: url, timeoutInterval: 2)),
      (response as? HTTPURLResponse)?.statusCode == 200,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let data = json["data"] as? [[String: Any]] else { return false }
    return data.contains { $0["id"] as? String == model.alias }
  }

  /// Stops the server Serein started (applicationWillTerminate).
  func quit() {
    cancel()
    guard let server, server.isRunning else { return }
    server.terminate()
    self.server = nil
    loaded = nil
    if state == .ready { state = .idle }
  }

  // MARK: Connection

  private func connect(_ model: BuiltInModel.Model) async throws {
    let store = ProviderStore.shared
    if let c = store.connection(BuiltInModel.connectionID), c.enabled, c.directHTTP == true,
      c.models.contains(model.alias) {
      await store.recheck()
      return
    }
    guard let entry = ProviderTable.entries.first(where: { $0.id == BuiltInModel.connectionID }) else {
      throw SereinError.invalid("Serein's built-in model has no provider row.")
    }
    try await store.connect(entry, key: "", directHTTP: true)
  }
}
