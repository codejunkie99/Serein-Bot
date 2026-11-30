import Foundation
import SereinCore

/// The 5-method JSON-RPC 2.0 contract for Rung 4 sandboxed stdio device adapters.
public enum DeviceAdapterMethod: String, CaseIterable, Sendable {
  case probe = "device/probe"
  case exec = "device/exec"
  case readFile = "device/readFile"
  case writeFile = "device/writeFile"
  case stop = "device/stop"
}

/// Runs Rung 4 5-method stdio JSON-RPC adapters inside `PluginSandbox` + `PluginEgress`,
/// and discovers compute-capable MCP connections from `PluginHost`.
final class DeviceAdapterBridge {
  static let shared = DeviceAdapterBridge()

  private static let computeToolKeywords = [
    "exec", "shell", "bash", "run_command", "sandbox", "terminal",
    "computer", "vm", "container", "ssh", "code_interpreter",
  ]

  /// Executes a single JSON-RPC 2.0 method against a sandboxed stdio adapter.
  func call(
    adapterID: String,
    command: [String],
    allowedHosts: [String],
    method: DeviceAdapterMethod,
    params: [String: Any] = [:],
    libraryRoot: URL,
    timeout: TimeInterval = 20
  ) async throws -> [String: Any] {
    guard !command.isEmpty else {
      throw SereinError.invalid("Adapter '\(adapterID)' has no executable command.")
    }

    let adapterFolder = libraryRoot
      .appendingPathComponent(DeviceRegistry.folderName, isDirectory: true)
      .appendingPathComponent("adapters", isDirectory: true)
      .appendingPathComponent(adapterID, isDirectory: true)
    try FileManager.default.createDirectory(
      at: adapterFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
    )

    let egress: PluginEgress?
    if allowedHosts.isEmpty {
      egress = nil
    } else {
      egress = try PluginEgress(allowed: allowedHosts)
    }
    defer { egress?.stop() }

    let profile = PluginSandbox.profile(
      home: FileManager.default.homeDirectoryForCurrentUser,
      plugin: adapterFolder,
      data: adapterFolder,
      network: false,
      proxyPort: egress?.port
    )

    var env: [String: String] = [
      "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
      "HOME": adapterFolder.path,
    ]
    if let port = egress?.port {
      let proxy = "http://127.0.0.1:\(port)"
      env["HTTPS_PROXY"] = proxy
      env["HTTP_PROXY"] = proxy
      env["https_proxy"] = proxy
      env["http_proxy"] = proxy
    }

    let sandboxArgs = ["-p", profile] + command
    return try await Task.detached(priority: .userInitiated) {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
      process.arguments = sandboxArgs
      process.currentDirectoryURL = adapterFolder
      process.environment = env

      let stdinPipe = Pipe()
      let stdoutPipe = Pipe()
      let stderrPipe = Pipe()
      process.standardInput = stdinPipe
      process.standardOutput = stdoutPipe
      process.standardError = stderrPipe

      try ProcessGroup.configure(process)
      try process.run()
      defer {
        try? stdinPipe.fileHandleForWriting.close()
        ProcessGroup.terminate(process)
      }

      let payload: [String: Any] = [
        "jsonrpc": "2.0",
        "id": 1,
        "method": method.rawValue,
        "params": params,
      ]
      let requestData = try JSONSerialization.data(withJSONObject: payload)
      var lineData = requestData
      lineData.append(10)
      try stdinPipe.fileHandleForWriting.write(contentsOf: lineData)

      let reader = stdoutPipe.fileHandleForReading
      let deadline = Date().addingTimeInterval(timeout)
      var buffer = Data()

      while true {
        if let newline = buffer.firstIndex(of: 10) {
          let line = buffer.prefix(upTo: newline)
          buffer.removeSubrange(...newline)
          if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            (object["id"] as? Int) == 1
          {
            if let error = object["error"] as? [String: Any] {
              let msg = error["message"] as? String ?? "Adapter error"
              throw SereinError.invalid("Adapter '\(adapterID)' error: \(msg)")
            }
            return object["result"] as? [String: Any] ?? [:]
          }
          continue
        }
        guard Date() < deadline else {
          throw SereinError.invalid("Adapter '\(adapterID)' timed out after \(Int(timeout))s.")
        }
        var pfd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pfd, 1, Int32(max(1, min(250, deadline.timeIntervalSinceNow * 1000))))
        if ready <= 0 { continue }
        let chunk = reader.availableData
        guard !chunk.isEmpty else {
          let errText = String(decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile().prefix(400), as: UTF8.self)
          throw SereinError.invalid("Adapter '\(adapterID)' exited before answering. \(errText)")
        }
        buffer.append(chunk)
        guard buffer.count <= 4 * 1024 * 1024 else {
          throw SereinError.invalid("Adapter '\(adapterID)' response exceeded 4 MB.")
        }
      }
    }.value
  }

  /// Runs `device/probe` against a Rung 4 sandboxed adapter.
  func probeAdapter(
    adapterID: String,
    command: [String],
    allowedHosts: [String],
    libraryRoot: URL
  ) async throws -> DeviceProbeResult {
    let result = try await call(
      adapterID: adapterID,
      command: command,
      allowedHosts: allowedHosts,
      method: .probe,
      params: [:],
      libraryRoot: libraryRoot
    )
    let ok = result["ok"] as? Bool ?? false
    let osSummary = (result["osSummary"] as? String) ?? (result["os"] as? String) ?? "sandboxed-adapter"
    let roundTrip = result["roundTripVerified"] as? Bool ?? ok
    return DeviceProbeResult(
      ok: ok && roundTrip,
      osSummary: osSummary,
      roundTripVerified: roundTrip,
      attempts: 1,
      detail: ok ? "Verified (\(osSummary))" : "Adapter probe returned ok=false"
    )
  }

  /// Tags compute-capable MCP connections in `PluginHost` as `Device` entries (Rung 1).
  @MainActor
  func discoverMCPDevices(from host: PluginHost? = nil) -> [Device] {
    let host = host ?? .shared
    var out: [Device] = []
    for package in host.packages where host.isEnabled(package) {
      let state = host.states[package.id]
      let toolsData = Data((state?.toolsJSON ?? "[]").utf8)
      let tools = (try? JSONSerialization.jsonObject(with: toolsData) as? [[String: Any]]) ?? []
      let toolNames = tools.compactMap { ($0["name"] as? String)?.lowercased() }
      let isCompute = toolNames.contains { name in
        Self.computeToolKeywords.contains { keyword in name.contains(keyword) }
      }
      guard isCompute else { continue }

      var caps: Set<DeviceCap> = [.shell]
      if toolNames.contains(where: { $0.contains("browser") || $0.contains("page") }) {
        caps.insert(.browser)
      }
      if toolNames.contains(where: { $0.contains("screen") || $0.contains("desktop") || $0.contains("mouse") }) {
        caps.insert(.desktop)
      }

      out.append(Device(
        id: "mcp-\(package.id)",
        name: package.manifest?.name ?? package.id,
        providerID: package.id,
        transport: .mcp,
        target: .mcp(serverID: package.id, endpoint: state?.address),
        caps: caps,
        probeVerified: true
      ))
    }
    return out
  }
}
