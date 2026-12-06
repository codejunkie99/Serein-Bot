import AppKit
import Foundation
import SereinCore

/// Local `0600` Unix socket host inside the LaunchServices-launched `Serein.app` GUI process.
/// When `--bench-bridge` is passed, `Serein.app` exposes `mac_observe`, `mac_act`, and `mac_repl`
/// over this socket so a child `--mcp-bench` process (spawned by `claude -p`, where macOS TCC
/// attributes Accessibility to the parent CLI instead of `Serein.app`) can proxy calls into the
/// TCC-authorized `Serein.app` process.
@MainActor final class BenchBridgeHost {
  static let shared = BenchBridgeHost()
  static var isActive = false

  static var bridgeDirectory: URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Serein/bench-bridge", isDirectory: true)
  }
  static var socketURL: URL { bridgeDirectory.appendingPathComponent("bench.sock") }
  static var capabilityURL: URL { bridgeDirectory.appendingPathComponent("bench-cap.json") }

  private var server: SocketServer?

  private init() {}

  func start() {
    stop()
    let dir = Self.bridgeDirectory
    let sockURL = Self.socketURL
    let capURL = Self.capabilityURL
    do {
      try FileManager.default.createDirectory(
        at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
      )
      try? FileManager.default.removeItem(at: sockURL)
      try? FileManager.default.removeItem(at: capURL)
      let cap = Capability(socket: sockURL.path, task: "mcp-bench")
      let expectedToken = cap.token
      server = try SocketServer(path: sockURL.path, concurrent: false) { request, _, reply in
        guard (request["token"] as? String) == expectedToken else {
          reply(["ok": false, "error": "Unauthorized bench bridge request."])
          return
        }
        let name = request["name"] as? String ?? ""
        let arguments = request["arguments"] as? [String: Any] ?? [:]
        Task { @MainActor in
          do {
            let out = try await BenchMCPServer.shared.callToolLocal(name: name, arguments: arguments)
            reply(["ok": true, "result": out])
          } catch {
            reply(["ok": false, "error": error.localizedDescription])
          }
        }
      }
      try cap.write(to: capURL)
      Self.isActive = true
    } catch {
      fputs("BenchBridgeHost failed to start: \(error.localizedDescription)\n", stderr)
    }
  }

  func stop() {
    server?.stop()
    server = nil
    Self.isActive = false
    try? FileManager.default.removeItem(at: Self.socketURL)
    try? FileManager.default.removeItem(at: Self.capabilityURL)
  }
}

private struct BenchPayload: @unchecked Sendable {
  let dict: [String: Any]
}

/// Headless stdio JSON-RPC 2.0 MCP server (`Serein --mcp-bench`) exposing `mac_observe`, `mac_act`,
/// and `mac_repl` directly over `MacControl.shared` and `DesktopRepl(mode: .mac, defaultBackground: true)`
/// with pre-approved bench policy and background pre-admit, keeping `MacSecureCard` and `SitePolicy` intact.
@MainActor final class BenchMCPServer {
  static let shared = BenchMCPServer()

  private let taskID = "mcp-bench"
  private let repl = DesktopRepl(mode: .mac, defaultBackground: true)
  private let writeQueue = DispatchQueue(label: "serein.mcp-bench.stdout")
  private let benchAsk = MacBackgroundAsk(
    thread: "mcp-bench",
    unattended: { false },
    allowsAll: { true },
    ask: { _, _, _ in .yes }
  )

  private init() {}

  func runLoop() {
    Task.detached(priority: .userInitiated) {
      let stdin = FileHandle.standardInput
      var buffer = Data()
      while true {
        let chunk = stdin.availableData
        if chunk.isEmpty {
          if !buffer.isEmpty, let line = String(data: buffer, encoding: .utf8) {
            await self.processLine(line)
          }
          await MainActor.run { exit(0) }
          return
        }
        buffer.append(chunk)
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
          let lineData = buffer.subdata(in: buffer.startIndex..<newlineIndex)
          buffer.removeSubrange(buffer.startIndex...newlineIndex)
          if let line = String(data: lineData, encoding: .utf8) {
            await self.processLine(line)
          }
        }
      }
    }
  }

  private func processLine(_ rawLine: String) async {
    let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    guard let data = trimmed.data(using: .utf8),
          let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
      return
    }
    let id = req["id"]
    guard let method = req["method"] as? String else {
      if let id {
        send(["jsonrpc": "2.0", "id": id, "error": ["code": -32600, "message": "Invalid Request"]])
      }
      return
    }
    if method.hasPrefix("notifications/") { return }
    let params = req["params"] as? [String: Any] ?? [:]
    let response = await handle(method: method, params: params, id: id)
    if let response { send(response) }
  }

  private func handle(method: String, params: [String: Any], id: Any?) async -> [String: Any]? {
    guard let id else { return nil }
    switch method {
    case "initialize":
      let clientVersion = (params["protocolVersion"] as? String) ?? "2024-11-05"
      return [
        "jsonrpc": "2.0",
        "id": id,
        "result": [
          "protocolVersion": clientVersion,
          "capabilities": ["tools": ["listChanged": false]],
          "serverInfo": ["name": "serein-mcp-bench", "version": "1.0.0"],
          "instructions":
            "Use mac_repl to complete Mac tasks in 1-2 turns (defaults to background=true; pass app(name,{background:false}) for foreground hover/drag/tooltip/Calc/GnuCash). Idioms: (1) await a.state() or await a.compact(); (2) await a.readScreen() or await a.readPages(8) for canvas/document apps; (3) await a.fillForm({Label:value, CheckLabel:true, PopupLabel:'Option'}, {submit:'Next'}) — automatically handles checkboxes/popups without re-walking and halts with {halted:'sheet', sheet_controls} if a modal sheet appears; (4) await a.select(target, option) for PopUpButton/ComboBox; (5) await a.doubleClick(target|{x,y}), await a.rightClick(target|{x,y}), await a.typeText(text) for focused Calc/GnuCash cells, await a.keys(['Tab', {type:'x'}, 'Return']); (6) await a.drag(from, to, {position:'above'|'below'}) with {background:false}; (7) await a.hover(target,{observe:true,tooltip:true}) or await a.tooltip(target); (8) await Promise.all([app('A').read(), app('B').read()]) for multi-app tasks. Direct mac_observe defaults to compact_only=true; mac_act returns inline delta, sheet_controls, and ocr_readback.",
        ],
      ]
    case "ping":
      return ["jsonrpc": "2.0", "id": id, "result": [:]]
    case "tools/list":
      let tools: [[String: Any]] = [
        ToolSchema.macObserveDefinition(background: true),
        ToolSchema.macActDefinition(background: true),
        ToolSchema.macReplTool,
      ]
      return ["jsonrpc": "2.0", "id": id, "result": ["tools": tools]]
    case "tools/call":
      let name = params["name"] as? String ?? ""
      let args = params["arguments"] as? [String: Any] ?? [:]
      do {
        let out = try await callTool(name: name, arguments: args)
        let content: [[String: Any]] = (out["content"] as? [[String: Any]])
          ?? [["type": "text", "text": jsonString(out)]]
        return [
          "jsonrpc": "2.0",
          "id": id,
          "result": [
            "content": content,
            "isError": false,
          ],
        ]
      } catch {
        return [
          "jsonrpc": "2.0",
          "id": id,
          "result": [
            "content": [["type": "text", "text": error.localizedDescription]],
            "isError": true,
          ],
        ]
      }
    default:
      return [
        "jsonrpc": "2.0",
        "id": id,
        "error": ["code": -32601, "message": "Method not found: \(method)"],
      ]
    }
  }

  private func callTool(name: String, arguments: [String: Any]) async throws -> [String: Any] {
    if !MacControl.accessibilityGranted(prompt: false),
       FileManager.default.fileExists(atPath: BenchBridgeHost.capabilityURL.path),
       let cap = try? Capability.read(from: BenchBridgeHost.capabilityURL.path)
    {
      let payload = BenchPayload(dict: ["name": name, "arguments": arguments])
      let response = try await Task.detached(priority: .userInitiated) {
        BenchPayload(dict: try LocalSocket.request(payload.dict, capability: cap))
      }.value.dict
      if response["ok"] as? Bool == true, let result = response["result"] as? [String: Any] {
        return result
      }
      throw SereinError.invalid(response["error"] as? String ?? "Bench bridge error")
    }
    return try await callToolLocal(name: name, arguments: arguments)
  }

  func callToolLocal(name: String, arguments: [String: Any], fromRepl: Bool = false) async throws -> [String: Any] {
    switch name {
    case "mac_observe":
      let bg = (arguments["background"] as? Bool) ?? true
      var obsArgs = arguments
      if !fromRepl && obsArgs["compact_only"] == nil {
        obsArgs["compact_only"] = true
      }
      return try await MacControl.shared.observe(
        obsArgs,
        taskID: taskID,
        background: bg ? benchAsk : nil
      )
    case "mac_act":
      let appName = (arguments["app"] as? String) ?? ""
      let kind = (arguments["kind"] as? String) ?? ""
      let bg: Bool
      if let explicitBg = arguments["background"] as? Bool {
        bg = explicitBg
      } else if let remembered = MacControl.shared.lastObservedBackground(for: appName, taskID: taskID) {
        bg = remembered
      } else {
        bg = (kind != "drag" && kind != "hover" && kind != "double_click" && kind != "right_click")
      }
      return try await MacControl.shared.act(
        arguments,
        taskID: taskID,
        stillAllowed: { true },
        policy: { _ in .auto },
        ask: { _, _ in .yes },
        background: bg ? benchAsk : nil,
        secureCard: nil,
        allowForegroundFallback: !bg
      )
    case "mac_repl":
      guard let code = arguments["code"] as? String else {
        throw SereinError.invalid("mac_repl requires code.")
      }
      return await repl.run(code) { [weak self] tool, toolArgs in
        guard let self else { throw SereinError.invalid("BenchMCPServer ended.") }
        if tool == "mac_elevate" {
          let intent = toolArgs["intent"] as? String ?? ""
          let req = ProtocolElevation.Request(
            intent: intent,
            app: toolArgs["app"] as? String,
            url: toolArgs["url"] as? String,
            activeConnectors: [],
            localCDPPort: toolArgs["cdp_port"] as? Int,
            allowShell: true
          )
          if let plan = ProtocolElevation.route(req) {
            return ["elevated": true, "tier": plan.tier.rawValue, "route": String(describing: plan.route), "estimated_ms": plan.estimatedMs]
          }
          return ["elevated": false]
        }
        return try await self.callToolLocal(name: tool, arguments: toolArgs, fromRepl: true)
      }
    default:
      throw SereinError.invalid("Unknown tool: \(name)")
    }
  }

  private nonisolated func send(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
    var line = data
    line.append(0x0A)
    writeQueue.sync {
      FileHandle.standardOutput.write(line)
    }
  }
}
