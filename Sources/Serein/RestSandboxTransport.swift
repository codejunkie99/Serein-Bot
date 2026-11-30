import Foundation
import SereinCore

/// Active remote sandbox session created by `RestSandboxTransport`.
public struct RestSandboxSession: Codable, Equatable, Sendable {
  public var providerID: String
  public var sandboxID: String
  public var sshHost: String?
  public var createdAt: Date

  public init(providerID: String, sandboxID: String, sshHost: String? = nil, createdAt: Date = Date()) {
    self.providerID = providerID
    self.sandboxID = sandboxID
    self.sshHost = sshHost
    self.createdAt = createdAt
  }
}

/// Generic REST sandbox executor reading `SandboxSpec` (Rung 3).
/// - Keys are read from Keychain (`device.<slug>`) in memory only and never written to JSON,
///   prompts, logs, or error messages.
/// - Every URL is checked against `spec.allowedHosts` and `ProviderAddress` (`place: .cloud`)
///   and sent over `EphemeralHTTP` (no redirects, no cookies, no cache).
/// - Enforces mandatory `device_probe` with up to 3 auto-heal retries before saving.
final class RestSandboxTransport {
  static let shared = RestSandboxTransport()
  static let keychainService = "serein.device"
  static let responseLimit = 4 * 1024 * 1024

  typealias RequestExecutor = @Sendable (URLRequest) async throws -> (Data, Int)

  private let session: URLSession
  private let executor: RequestExecutor?

  init(session: URLSession = EphemeralHTTP.session(resourceTimeout: 60), executor: RequestExecutor? = nil) {
    self.session = session
    self.executor = executor
  }

  // MARK: - Host-only Keychain

  func keychainItem(for spec: SandboxSpec) -> KeychainItem {
    KeychainItem(service: Self.keychainService, account: spec.keychainID)
  }

  func hasKey(for spec: SandboxSpec) -> Bool {
    keychainItem(for: spec).mayExist
  }

  @discardableResult
  func saveKey(_ raw: String, for spec: SandboxSpec) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    return keychainItem(for: spec).replace(with: trimmed)
  }

  @discardableResult
  func removeKey(for spec: SandboxSpec) -> Bool {
    keychainItem(for: spec).replace(with: nil)
  }

  // MARK: - Request Building (in-memory {{key}} injection)

  func buildRequest(
    spec: SandboxSpec,
    action: HTTPActionSpec,
    variables: [String: String],
    key: String
  ) throws -> URLRequest {
    try spec.validate()
    guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw SereinError.invalid("Missing Keychain secret for '\(spec.keychainID)'.")
    }

    var mergedVariables: [String: String] = [:]
    if let defaults = spec.defaultFields {
      for (k, v) in defaults {
        mergedVariables["field.\(k)"] = v
      }
    }
    for (k, v) in variables {
      mergedVariables[k] = v
    }

    var renderedURL = action.urlTemplate
    for (k, v) in mergedVariables {
      let encoded = v.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? v
      renderedURL = renderedURL.replacingOccurrences(of: "{{\(k)}}", with: encoded)
    }
    // Ensure no secret ever enters the URL.
    if renderedURL.contains("{{key}}") || renderedURL.contains(key) {
      throw SereinError.invalid("API key must never be placed in a request URL.")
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

    var request = URLRequest(url: url, timeoutInterval: 60)
    request.httpMethod = action.method.uppercased()

    for (headerName, templateValue) in action.headers {
      var val = templateValue
      for (k, v) in mergedVariables {
        val = val.replacingOccurrences(of: "{{\(k)}}", with: v)
      }
      val = val.replacingOccurrences(of: "{{key}}", with: key)
      request.setValue(val, forHTTPHeaderField: headerName)
    }

    if let bodyTemplate = action.bodyTemplate {
      var body = bodyTemplate
      for (k, v) in mergedVariables {
        body = body.replacingOccurrences(of: "{{\(k)}}", with: Self.jsonEscaped(v))
      }
      body = body.replacingOccurrences(of: "{{key}}", with: Self.jsonEscaped(key))
      request.httpBody = Data(body.utf8)
    }

    return request
  }

  // MARK: - Lifecycle Actions

  func createSandbox(
    spec: SandboxSpec,
    sandboxName: String = "serein",
    overrideKey: String? = nil
  ) async throws -> RestSandboxSession {
    let key = try resolveKey(for: spec, overrideKey: overrideKey)
    let request = try buildRequest(
      spec: spec,
      action: spec.create,
      variables: ["sandboxName": sandboxName],
      key: key
    )
    let (data, status) = try await perform(request, spec: spec, action: spec.create, secret: key)
    let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    let idPath = spec.create.responseIDPath ?? "id"
    guard let sandboxID = Self.extractString(at: idPath, from: json), !sandboxID.isEmpty else {
      throw SereinError.invalid("\(spec.name) create returned status \(status) without sandbox id at '\(idPath)'.")
    }
    let sshHost = spec.create.responseSSHHostPath.flatMap { Self.extractString(at: $0, from: json) }
    return RestSandboxSession(providerID: spec.id, sandboxID: sandboxID, sshHost: sshHost)
  }

  func exec(
    spec: SandboxSpec,
    sandboxID: String,
    command: String,
    cwd: String? = nil,
    overrideKey: String? = nil
  ) async throws -> ShellExecResult {
    guard let execAction = spec.exec else {
      throw SereinError.invalid("\(spec.name) does not define an HTTP exec action.")
    }
    let key = try resolveKey(for: spec, overrideKey: overrideKey)
    let request = try buildRequest(
      spec: spec,
      action: execAction,
      variables: [
        "sandboxId": sandboxID,
        "command": command,
        "cwd": cwd ?? "/tmp",
      ],
      key: key
    )
    let (data, _) = try await perform(request, spec: spec, action: execAction, secret: key)
    let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    let outputPath = execAction.responseOutputPath ?? "output"
    let exitPath = execAction.responseExitCodePath ?? "exit_code"
    let stdout = Self.extractString(at: outputPath, from: json) ?? String(decoding: data, as: UTF8.self)
    let exitCode = Self.extractInt(at: exitPath, from: json) ?? 0
    return ShellExecResult(exitCode: exitCode, stdout: stdout, stderr: "")
  }

  func pause(spec: SandboxSpec, sandboxID: String, overrideKey: String? = nil) async throws {
    guard let pauseAction = spec.pause else { return }
    let key = try resolveKey(for: spec, overrideKey: overrideKey)
    let request = try buildRequest(spec: spec, action: pauseAction, variables: ["sandboxId": sandboxID], key: key)
    _ = try await perform(request, spec: spec, action: pauseAction, secret: key)
  }

  func delete(spec: SandboxSpec, sandboxID: String, overrideKey: String? = nil) async throws {
    guard let deleteAction = spec.delete else { return }
    let key = try resolveKey(for: spec, overrideKey: overrideKey)
    let request = try buildRequest(spec: spec, action: deleteAction, variables: ["sandboxId": sandboxID], key: key)
    _ = try await perform(request, spec: spec, action: deleteAction, secret: key)
  }

  /// Mandatory `device_probe` (`echo serein_ok && uname -sm` + temp file round-trip) with up to 3
  /// auto-heal retries before saving a `SandboxSpec` or `Device`.
  func probeWithAutoHeal(
    spec: SandboxSpec,
    sandboxID: String? = nil,
    maxAutoHealRetries: Int = 3,
    overrideKey: String? = nil
  ) async throws -> (session: RestSandboxSession, probe: DeviceProbeResult) {
    try spec.validate()
    let totalAttempts = max(1, maxAutoHealRetries + 1)
    var currentSession: RestSandboxSession? = sandboxID.map {
      RestSandboxSession(providerID: spec.id, sandboxID: $0)
    }
    var ownedByProbe = false
    var lastError: String = "Probe did not run."

    for attempt in 1...totalAttempts {
      do {
        if currentSession == nil {
          currentSession = try await createSandbox(spec: spec, overrideKey: overrideKey)
          ownedByProbe = true
        }
        guard let active = currentSession else { continue }
        let execResult = try await exec(
          spec: spec,
          sandboxID: active.sandboxID,
          command: DeviceProbeResult.command,
          overrideKey: overrideKey
        )
        let probe = DeviceProbeResult.evaluate(
          stdout: execResult.stdout,
          exitCode: execResult.exitCode,
          attempts: attempt
        )
        if probe.ok {
          return (active, probe)
        }
        lastError = probe.detail
      } catch {
        lastError = error.localizedDescription
      }
      // Preserve caller-supplied existing sandboxes on probe failure; only auto-delete
      // sandboxes provisioned by this probe attempt before retrying.
      if let failed = currentSession {
        if !ownedByProbe {
          throw SereinError.invalid(
            "\(spec.name) existing sandbox \(failed.sandboxID) failed health probe (preserved without deletion): \(lastError)"
          )
        }
        try? await delete(spec: spec, sandboxID: failed.sandboxID, overrideKey: overrideKey)
        currentSession = nil
        ownedByProbe = false
      }
    }

    throw SereinError.invalid(
      "\(spec.name) failed mandatory device_probe after \(totalAttempts) attempts: \(lastError)"
    )
  }

  // MARK: - Helpers

  private func resolveKey(for spec: SandboxSpec, overrideKey: String?) throws -> String {
    if let overrideKey, !overrideKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return overrideKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard let stored = keychainItem(for: spec).read(), !stored.isEmpty else {
      throw SereinError.invalid("No Keychain secret saved for \(spec.name) (\(spec.keychainID)).")
    }
    return stored
  }

  private func perform(
    _ request: URLRequest,
    spec: SandboxSpec,
    action: HTTPActionSpec,
    secret: String
  ) async throws -> (Data, Int) {
    let data: Data
    let status: Int
    if let executor {
      (data, status) = try await executor(request)
    } else {
      let (bytes, response) = try await session.bytes(for: request)
      status = (response as? HTTPURLResponse)?.statusCode ?? 0
      var body = Data()
      for try await byte in bytes {
        body.append(byte)
        if body.count > Self.responseLimit {
          bytes.task.cancel()
          throw SereinError.invalid("\(spec.name) returned a response larger than Serein reads.")
        }
      }
      data = body
    }

    let allowedStatuses = action.successStatuses ?? Array(200..<300)
    guard allowedStatuses.contains(status) else {
      let raw = String(decoding: data.prefix(400), as: UTF8.self)
      let safe = Self.redact(raw, secret: secret)
      throw SereinError.invalid("\(spec.name) HTTP \(status): \(safe)")
    }
    return (data, status)
  }

  static func redact(_ text: String, secret: String?) -> String {
    guard let secret, !secret.isEmpty else { return text }
    return text.replacingOccurrences(of: secret, with: "[REDACTED]")
  }

  private static func jsonEscaped(_ value: String) -> String {
    value
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
      .replacingOccurrences(of: "\n", with: "\\n")
      .replacingOccurrences(of: "\r", with: "\\r")
      .replacingOccurrences(of: "\t", with: "\\t")
  }

  static func extractString(at path: String, from object: [String: Any]) -> String? {
    let parts = path.split(separator: ".").map(String.init)
    var current: Any = object
    for part in parts {
      guard let dict = current as? [String: Any], let next = dict[part] else { return nil }
      current = next
    }
    if let str = current as? String { return str }
    if let num = current as? NSNumber { return num.stringValue }
    return nil
  }

  static func extractInt(at path: String, from object: [String: Any]) -> Int? {
    let parts = path.split(separator: ".").map(String.init)
    var current: Any = object
    for part in parts {
      guard let dict = current as? [String: Any], let next = dict[part] else { return nil }
      current = next
    }
    if let intVal = current as? Int { return intVal }
    if let num = current as? NSNumber { return num.intValue }
    if let str = current as? String { return Int(str) }
    return nil
  }
}
