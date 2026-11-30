import Foundation
import SereinCore

/// Single host owner for dynamically registered runtime capabilities (`Library/capabilities/*.json`).
/// Handles local credential/CLI auto-detection, live probe-before-save, Keychain secret injection,
/// redacted errors, and live `tools_more` / `tool_run` dispatch.
@MainActor final class CapabilityHost: ObservableObject {
  static let shared = CapabilityHost()

  @Published private(set) var capabilities: [CapabilitySpec] = []
  private var libraryRoot: URL?

  private init() {}

  func attach(library: Library) {
    libraryRoot = library.root
    capabilities = CapabilityStore.loadAll(from: library.root)
  }

  func reload() {
    guard let root = libraryRoot else { return }
    capabilities = CapabilityStore.loadAll(from: root)
  }

  func capability(id: String) -> CapabilitySpec? {
    capabilities.first { $0.id == id }
  }

  // MARK: - Local Auto-Detection ("if you can do it for them, do it for them")

  struct LocalDetection: Sendable {
    var hasKeychainSecret: Bool
    var secretPlaceholder: String?
    var hasLocalCLI: Bool
    var cliPath: String?
    var sshHostAliases: [String]
    var tailscalePeers: [String]
  }

  /// Checks what is already available on this Mac for `providerSlug` and `hosts` without ever
  /// reading raw secret values into prompts or logs.
  func detectLocal(providerSlug: String, hosts: [String]) -> LocalDetection {
    let cleanSlug = providerSlug.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedHosts = hosts.compactMap(SecretVault.host)

    var hasKey = false
    var placeholder: String?
    if let relay = RelayOrchestrator.shared {
      if let match = relay.desk.secrets.first(where: { rec in
        rec.savedAt != nil && rec.kind == .key
          && (rec.id == cleanSlug || normalizedHosts.contains { SecretVault.allows(rec, host: $0) })
      }) {
        hasKey = true
        placeholder = SecretVault.placeholder(match.id)
      }
    }
    if !hasKey {
      let deviceItem = KeychainItem(service: RestSandboxTransport.keychainService, account: "device.\(cleanSlug)")
      if deviceItem.mayExist {
        hasKey = true
      }
    }

    var cliPath: String?
    if SandboxSpec.isSafeSlug(cleanSlug), !cleanSlug.contains(".") {
      let candidates = [
        "/opt/homebrew/bin/\(cleanSlug)",
        "/usr/local/bin/\(cleanSlug)",
        "/usr/bin/\(cleanSlug)",
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/\(cleanSlug)").path,
      ]
      cliPath = candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    let sshAliases = DeviceHost.shared.sshAliases.filter {
      cleanSlug.isEmpty || $0.lowercased().contains(cleanSlug)
    }
    let tailscale = DeviceHost.shared.tailscalePeers.map(\.dnsName).filter {
      cleanSlug.isEmpty || $0.lowercased().contains(cleanSlug)
    }

    return LocalDetection(
      hasKeychainSecret: hasKey,
      secretPlaceholder: placeholder,
      hasLocalCLI: cliPath != nil,
      cliPath: cliPath,
      sshHostAliases: Array(sshAliases.prefix(8)),
      tailscalePeers: Array(tailscale.prefix(8))
    )
  }

  // MARK: - Register (Probe-Before-Save)

  func register(
    _ rawSpec: CapabilitySpec,
    apiKey: String? = nil,
    probeActionName: String? = nil,
    probeArguments: [String: Any] = [:],
    standing: ApprovalDoor.Standing,
    allowShell: @escaping @MainActor () throws -> Void,
    confirm: @escaping @MainActor (
      _ title: String, _ detail: String, _ shown: String, _ effect: ApprovalGate.Effect
    ) async -> ApprovalGate.HumanAnswer
  ) async throws -> (spec: CapabilitySpec, probeOutput: [String: Any]?) {
    var spec = rawSpec
    try spec.validate()

    // Store secret straight into Keychain if provided directly via secure flow.
    if let rawKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !rawKey.isEmpty {
      let account = spec.keychainID ?? "cap.\(spec.id)"
      spec.keychainID = account
      guard KeychainItem(service: RestSandboxTransport.keychainService, account: account).replace(with: rawKey) else {
        throw SereinError.invalid("Failed to save secret for \(spec.name) into macOS Keychain.")
      }
    }

    var probeResult: [String: Any]?
    if let probeName = probeActionName,
      let action = spec.actions.first(where: { $0.name == probeName })
    {
      probeResult = try await executeAction(
        spec: spec,
        action: action,
        arguments: probeArguments,
        standing: standing,
        allowShell: allowShell,
        confirm: confirm
      )
    }

    spec.verifiedAt = Date()
    if let root = libraryRoot {
      try CapabilityStore.save(spec, to: root)
    }
    capabilities.removeAll { $0.id == spec.id }
    capabilities.append(spec)
    capabilities.sort { $0.id < $1.id }
    return (spec, probeResult)
  }

  func remove(id: String) throws {
    if let root = libraryRoot {
      try CapabilityStore.remove(id: id, from: root)
    }
    capabilities.removeAll { $0.id == id }
  }

  // MARK: - Live `tools_more` / `tool_run` Integration

  func dynamicGroups() -> [ToolGroups.Group] {
    capabilities.map { spec in
      ToolGroups.Group(
        id: "cap:\(spec.id)",
        line: "\(spec.name): \(spec.summary)",
        tools: spec.actions.map { CapabilitySpec.toolName(capabilityID: spec.id, actionName: $0.name) }
      )
    }
  }

  func dynamicToolSchemas() -> [[String: Any]] {
    capabilities.flatMap { $0.toolDefinitions() }
  }

  func promptIndexLine() -> String? {
    let names = capabilities.map { "\($0.id)(\($0.actions.count))" }
    guard !names.isEmpty else { return nil }
    return "Runtime capability packs via tools_more: \(names.joined(separator: ", "))."
  }

  func handles(toolName: String) -> Bool {
    guard let parsed = CapabilitySpec.parseToolName(toolName) else { return false }
    return capability(id: parsed.capabilityID)?.actions.contains(where: { $0.name == parsed.actionName }) == true
  }

  func execute(
    toolName: String,
    arguments: [String: Any],
    standing: ApprovalDoor.Standing,
    allowShell: @escaping @MainActor () throws -> Void,
    confirm: @escaping @MainActor (
      _ title: String, _ detail: String, _ shown: String, _ effect: ApprovalGate.Effect
    ) async -> ApprovalGate.HumanAnswer
  ) async throws -> [String: Any] {
    guard let parsed = CapabilitySpec.parseToolName(toolName),
      let spec = capability(id: parsed.capabilityID),
      let action = spec.actions.first(where: { $0.name == parsed.actionName })
    else {
      throw SereinError.invalid("Unknown runtime capability tool '\(toolName)'.")
    }
    return try await executeAction(
      spec: spec,
      action: action,
      arguments: arguments,
      standing: standing,
      allowShell: allowShell,
      confirm: confirm
    )
  }

  // MARK: - Runners (HTTP + Shell + Browser Fallback)

  private func executeAction(
    spec: CapabilitySpec,
    action: CapabilityActionSpec,
    arguments: [String: Any],
    standing: ApprovalDoor.Standing,
    allowShell: @escaping @MainActor () throws -> Void,
    confirm: @escaping @MainActor (
      _ title: String, _ detail: String, _ shown: String, _ effect: ApprovalGate.Effect
    ) async -> ApprovalGate.HumanAnswer
  ) async throws -> [String: Any] {
    var vars: [String: String] = [:]
    for (k, v) in spec.configDefaults {
      vars["field.\(k)"] = v
    }
    for (k, v) in arguments {
      if let s = v as? String {
        vars["arg.\(k)"] = s
        vars[k] = s
      } else if let n = v as? NSNumber {
        vars["arg.\(k)"] = n.stringValue
        vars[k] = n.stringValue
      }
    }

    switch action.runner {
    case .http(let http):
      return try await runHTTP(
        spec: spec,
        action: action,
        http: http,
        vars: vars,
        standing: standing,
        confirm: confirm
      )
    case .shell(let template, let deviceID):
      // Enforce the calling turn's computer-enabled switch, scope, and personal-read guard
      // before dispatching any remote shell command.
      try allowShell()
      let rendered = renderPlain(template, vars: vars)
      let effect: ApprovalGate.Effect = action.effect == .change ? .change : .read
      let decision = SecretVault.decision(effect, standing)
      if try decision == .blocked(.pay(ref: "")) || decision.decision() == .ask {
        let human = await confirm(
          "Run \(spec.name) (\(action.name))?",
          ApprovalGate.askLine(effect),
          rendered,
          effect
        )
        guard human == .yes else {
          throw SereinError.invalid(human == .no ? ActionAdmission.declined : ActionAdmission.needsPerson)
        }
      }
      let targetDevice = deviceID.flatMap { id in DeviceHost.shared.devices.first { $0.id == id } }
      if let device = targetDevice, device.transport == .shell {
        let res = try await DeviceHost.shared.exec(device: device, command: rendered)
        return [
          "ok": res.exitCode == 0,
          "exit_code": res.exitCode,
          "stdout": String(res.stdout.prefix(12_000)),
          "stderr": String(res.stderr.prefix(4_000)),
        ]
      }
      throw SereinError.invalid("Shell capability '\(spec.id).\(action.name)' needs a connected SSH/VM device.")
    case .browser(let urlTemplate, let goalTemplate):
      let url = renderPlain(urlTemplate, vars: vars)
      let goal = renderPlain(goalTemplate, vars: vars)
      return [
        "ok": true,
        "runner": "browser",
        "url": url,
        "goal": goal,
        "note": "No public API is available for \(spec.name). Open \(url) in Serein's background browser to complete: \(goal)",
      ]
    }
  }

  /// Combines HTTP method/host/path risk classification with the declared action effect so
  /// a registered capability pack can never downgrade a write, delete, or payment to `.read`.
  nonisolated static func effectiveHTTPActionEffect(
    method: String,
    host: String,
    path: String,
    declared: CapabilityActionSpec.Effect
  ) -> ApprovalGate.Effect {
    let requestEffect = ApprovalGate.requestEffect(method: method.uppercased(), host: host, path: path)
    if requestEffect == .read && declared == .change { return .change }
    return requestEffect
  }

  private func runHTTP(
    spec: CapabilitySpec,
    action: CapabilityActionSpec,
    http: HTTPActionSpec,
    vars: [String: String],
    standing: ApprovalDoor.Standing,
    confirm: @escaping @MainActor (
      _ title: String, _ detail: String, _ shown: String, _ effect: ApprovalGate.Effect
    ) async -> ApprovalGate.HumanAnswer
  ) async throws -> [String: Any] {
    var renderedURL = http.urlTemplate
    for (k, v) in vars {
      let encoded = v.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? v
      renderedURL = renderedURL.replacingOccurrences(of: "{{\(k)}}", with: encoded)
    }
    if renderedURL.contains("{{key}}") || !SecretVault.placeholderIDs(renderedURL).isEmpty {
      throw SereinError.invalid("Secrets must never be placed in a request URL.")
    }
    if let refused = ProviderAddress.syntax(renderedURL, place: .cloud) {
      throw SereinError.invalid(refused)
    }
    guard let url = URL(string: renderedURL),
      let host = url.host?.lowercased(),
      spec.allowedHosts.map({ $0.lowercased() }).contains(host)
    else {
      throw SereinError.invalid("Request host is not in \(spec.name)'s allowedHosts.")
    }

    // Apply Serein's approval gate before touching Keychain secrets or sending any request.
    let effect = Self.effectiveHTTPActionEffect(
      method: http.method,
      host: host,
      path: url.path,
      declared: action.effect
    )
    let answer = SecretVault.decision(effect, standing)
    if try answer == .blocked(.pay(ref: "")) || answer.decision() == .ask {
      var previewLines = ["\(http.method.uppercased()) \(renderedURL)"]
      if let bodyTemplate = http.bodyTemplate, !bodyTemplate.isEmpty {
        previewLines.append(renderJSON(bodyTemplate, vars: vars))
      }
      let human = await confirm(
        "Send \(spec.name) request to \(host)?",
        ApprovalGate.askLine(effect),
        previewLines.joined(separator: "\n\n"),
        effect
      )
      guard human == .yes else {
        throw SereinError.invalid(human == .no ? ActionAdmission.declined : ActionAdmission.needsPerson)
      }
    }

    // Resolve Keychain secrets referenced by {{key}} or {{secret:<id>}}, pinning each secret
    // to the actual rendered request host (not merely any host in spec.allowedHosts).
    var secretValues: [String: String] = [:]
    if let kid = spec.keychainID, !kid.isEmpty,
      let val = KeychainItem(service: RestSandboxTransport.keychainService, account: kid).read(),
      !val.isEmpty
    {
      secretValues["{{key}}"] = val
    }
    let templates = [http.bodyTemplate ?? ""] + Array(http.headers.values)
    let vaultIDs = Array(Set(templates.flatMap(SecretVault.placeholderIDs))).sorted()
    if !vaultIDs.isEmpty, let relay = RelayOrchestrator.shared {
      let readSecrets = SecretKeys.read(vaultIDs)
      for id in vaultIDs {
        guard let record = relay.desk.secrets.first(where: { $0.id == id && $0.savedAt != nil && $0.kind == .key }),
          let value = readSecrets[id]
        else {
          throw SereinError.invalid("Missing Keychain secret {{secret:\(id)}} for \(spec.name). Show a UITree secret card to save it.")
        }
        guard SecretVault.allows(record, host: host) else {
          throw SereinError.invalid("Secret {{secret:\(id)}} is not pinned to request host \(host).")
        }
        secretValues[SecretVault.placeholder(id)] = value
      }
    }
    for (_, secret) in secretValues where renderedURL.contains(secret) {
      throw SereinError.invalid("Secrets must never be placed in a request URL.")
    }

    var request = URLRequest(url: url, timeoutInterval: 45)
    request.httpMethod = http.method.uppercased()
    for (headerName, templateVal) in http.headers {
      var val = renderPlain(templateVal, vars: vars)
      for (placeholder, secret) in secretValues {
        val = val.replacingOccurrences(of: placeholder, with: secret)
      }
      request.setValue(val, forHTTPHeaderField: headerName)
    }
    if let bodyTemplate = http.bodyTemplate {
      var body = renderJSON(bodyTemplate, vars: vars)
      for (placeholder, secret) in secretValues {
        body = body.replacingOccurrences(of: placeholder, with: escapeJSON(secret))
      }
      request.httpBody = Data(body.utf8)
    }

    let session = EphemeralHTTP.session(resourceTimeout: 45)
    let (data, response) = try await session.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    let allowed = Set(http.successStatuses ?? [200, 201, 202, 204])
    var text = String(decoding: data.prefix(SecretVault.answerLimit), as: UTF8.self)
    for (placeholder, secret) in secretValues where !secret.isEmpty {
      text = text.replacingOccurrences(of: secret, with: "[redacted:\(placeholder)]")
    }

    guard allowed.contains(status) else {
      throw SereinError.invalid("\(spec.name).\(action.name) returned HTTP \(status): \(String(text.prefix(400)))")
    }
    if let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
      return ["ok": true, "status": status, "data": json]
    }
    return ["ok": true, "status": status, "body": text]
  }

  private func renderPlain(_ template: String, vars: [String: String]) -> String {
    var out = template
    for (k, v) in vars {
      out = out.replacingOccurrences(of: "{{\(k)}}", with: v)
    }
    return out
  }

  private func renderJSON(_ template: String, vars: [String: String]) -> String {
    var out = template
    for (k, v) in vars {
      out = out.replacingOccurrences(of: "{{\(k)}}", with: escapeJSON(v))
    }
    return out
  }

  private func escapeJSON(_ raw: String) -> String {
    guard let data = try? JSONEncoder().encode(raw),
      let s = String(data: data, encoding: .utf8),
      s.count >= 2
    else { return raw }
    return String(s.dropFirst().dropLast())
  }
}
