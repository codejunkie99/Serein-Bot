import Foundation

/// Errors thrown when a `SandboxSpec` violates Serein's HTTPS pinning, secret, or template rules.
public enum SandboxSpecValidationError: LocalizedError, Equatable, Sendable {
  case invalidID(String)
  case emptyName
  case invalidKeychainID(String)
  case emptyAllowedHosts
  case invalidAllowedHost(String)
  case insecureOrDisallowedURL(action: String, reason: String)
  case hostNotAllowlisted(action: String, host: String)
  case plaintextSecretDetected(location: String)
  case keyInURLOrSSH(location: String)
  case missingKeyTemplate
  case malformedTemplate(location: String)

  public var errorDescription: String? {
    switch self {
    case .invalidID(let id):
      return "SandboxSpec id '\(id)' must use lowercase letters, digits, dots, or hyphens."
    case .emptyName:
      return "SandboxSpec name must not be empty."
    case .invalidKeychainID(let id):
      return "SandboxSpec keychainID '\(id)' must be of the form 'device.<slug>'."
    case .emptyAllowedHosts:
      return "SandboxSpec allowedHosts must list at least one HTTPS host."
    case .invalidAllowedHost(let host):
      return "Allowed host '\(host)' is not a valid public hostname."
    case .insecureOrDisallowedURL(let action, let reason):
      return "Action '\(action)' URL failed ProviderAddress check: \(reason)"
    case .hostNotAllowlisted(let action, let host):
      return "Action '\(action)' host '\(host)' is not in allowedHosts."
    case .plaintextSecretDetected(let location):
      return "Plaintext secret or un-templated auth header detected in \(location). Use {{key}} instead."
    case .keyInURLOrSSH(let location):
      return "{{key}} must never appear in URLs or SSH host templates (\(location))."
    case .missingKeyTemplate:
      return "SandboxSpec must reference {{key}} in at least one action header or body."
    case .malformedTemplate(let location):
      return "Malformed {{...}} template placeholder in \(location)."
    }
  }
}

/// One HTTP call in a `SandboxSpec` (create, exec, pause, or delete).
public struct HTTPActionSpec: Codable, Equatable, Hashable, Sendable {
  public var method: String
  public var urlTemplate: String
  public var headers: [String: String]
  public var bodyTemplate: String?
  public var responseIDPath: String?
  public var responseOutputPath: String?
  public var responseExitCodePath: String?
  public var responseSSHHostPath: String?
  public var successStatuses: [Int]?

  public init(
    method: String = "POST",
    urlTemplate: String,
    headers: [String: String] = [:],
    bodyTemplate: String? = nil,
    responseIDPath: String? = nil,
    responseOutputPath: String? = nil,
    responseExitCodePath: String? = nil,
    responseSSHHostPath: String? = nil,
    successStatuses: [Int]? = nil
  ) {
    self.method = method
    self.urlTemplate = urlTemplate
    self.headers = headers
    self.bodyTemplate = bodyTemplate
    self.responseIDPath = responseIDPath
    self.responseOutputPath = responseOutputPath
    self.responseExitCodePath = responseExitCodePath
    self.responseSSHHostPath = responseSSHHostPath
    self.successStatuses = successStatuses
  }
}

/// Declarative REST specification for any cloud sandbox provider (Rung 3).
public struct SandboxSpec: Codable, Identifiable, Equatable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var allowedHosts: [String]
  public var keychainID: String
  public var create: HTTPActionSpec
  public var exec: HTTPActionSpec?
  public var pause: HTTPActionSpec?
  public var delete: HTTPActionSpec?
  public var sshHostTemplate: String?
  public var caps: Set<DeviceCap>?
  public var docsURL: String?
  public var notes: String?
  public var configFields: [ProviderConfigField]?
  public var defaultFields: [String: String]?

  public init(
    id: String,
    name: String,
    allowedHosts: [String],
    keychainID: String,
    create: HTTPActionSpec,
    exec: HTTPActionSpec? = nil,
    pause: HTTPActionSpec? = nil,
    delete: HTTPActionSpec? = nil,
    sshHostTemplate: String? = nil,
    caps: Set<DeviceCap>? = nil,
    docsURL: String? = nil,
    notes: String? = nil,
    configFields: [ProviderConfigField]? = nil,
    defaultFields: [String: String]? = nil
  ) {
    self.id = id
    self.name = name
    self.allowedHosts = allowedHosts
    self.keychainID = keychainID
    self.create = create
    self.exec = exec
    self.pause = pause
    self.delete = delete
    self.sshHostTemplate = sshHostTemplate
    self.caps = caps
    self.docsURL = docsURL
    self.notes = notes
    self.configFields = configFields
    self.defaultFields = defaultFields
  }

  /// Validates HTTPS pinning via `ProviderAddress`, host allowlisting, plaintext secret
  /// rejection, and `{{key}}` template usage.
  public func validate() throws {
    guard Self.isSafeSlug(id) else { throw SandboxSpecValidationError.invalidID(id) }
    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw SandboxSpecValidationError.emptyName
    }
    guard keychainID.hasPrefix("device."), Self.isSafeSlug(String(keychainID.dropFirst(7))) else {
      throw SandboxSpecValidationError.invalidKeychainID(keychainID)
    }
    guard !allowedHosts.isEmpty else {
      throw SandboxSpecValidationError.emptyAllowedHosts
    }

    let normalizedAllowed = Set(allowedHosts.map { $0.lowercased() })
    for host in allowedHosts {
      let lower = host.lowercased()
      guard !lower.contains("*"), !lower.contains("/"), !lower.contains(":"), lower.contains("."),
        ProviderAddress.syntax("https://\(lower)/", place: .cloud) == nil
      else {
        throw SandboxSpecValidationError.invalidAllowedHost(host)
      }
    }

    var keyReferenced = false
    let actions: [(String, HTTPActionSpec?)] = [
      ("create", create),
      ("exec", exec),
      ("pause", pause),
      ("delete", delete),
    ]

    for (label, maybeAction) in actions {
      guard let action = maybeAction else { continue }
      try Self.validateTemplateSyntax(action.urlTemplate, location: "\(label).urlTemplate")
      if action.urlTemplate.contains("{{key}}") {
        throw SandboxSpecValidationError.keyInURLOrSSH(location: "\(label).urlTemplate")
      }
      if Self.looksLikePlaintextSecret(action.urlTemplate) {
        throw SandboxSpecValidationError.plaintextSecretDetected(location: "\(label).urlTemplate")
      }

      let sanitizedURL = Self.replacePlaceholders(action.urlTemplate, with: "placeholder")
      if let reason = ProviderAddress.syntax(sanitizedURL, place: .cloud) {
        throw SandboxSpecValidationError.insecureOrDisallowedURL(action: label, reason: reason)
      }
      guard let parsed = URL(string: sanitizedURL), let host = parsed.host?.lowercased(),
        normalizedAllowed.contains(host)
      else {
        let host = URL(string: sanitizedURL)?.host ?? ""
        throw SandboxSpecValidationError.hostNotAllowlisted(action: label, host: host)
      }

      for (headerName, headerValue) in action.headers {
        let loc = "\(label).headers[\(headerName)]"
        try Self.validateTemplateSyntax(headerValue, location: loc)
        if headerValue.contains("{{key}}") { keyReferenced = true }
        if Self.isAuthHeader(headerName) && !headerValue.contains("{{key}}")
          && !headerValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
          throw SandboxSpecValidationError.plaintextSecretDetected(location: loc)
        }
        if Self.looksLikePlaintextSecret(headerValue) {
          throw SandboxSpecValidationError.plaintextSecretDetected(location: loc)
        }
      }

      if let body = action.bodyTemplate {
        let loc = "\(label).bodyTemplate"
        try Self.validateTemplateSyntax(body, location: loc, allowClosingBraces: true)
        if body.contains("{{key}}") { keyReferenced = true }
        if Self.looksLikePlaintextSecret(body) {
          throw SandboxSpecValidationError.plaintextSecretDetected(location: loc)
        }
      }
    }

    if let ssh = sshHostTemplate {
      try Self.validateTemplateSyntax(ssh, location: "sshHostTemplate")
      if ssh.contains("{{key}}") {
        throw SandboxSpecValidationError.keyInURLOrSSH(location: "sshHostTemplate")
      }
      if Self.looksLikePlaintextSecret(ssh) {
        throw SandboxSpecValidationError.plaintextSecretDetected(location: "sshHostTemplate")
      }
    }

    guard keyReferenced else {
      throw SandboxSpecValidationError.missingKeyTemplate
    }
  }

  public static func isSafeSlug(_ value: String) -> Bool {
    guard !value.isEmpty, value.count <= 64,
      let first = value.unicodeScalars.first,
      CharacterSet.lowercaseLetters.union(.decimalDigits).contains(first)
    else { return false }
    return value.unicodeScalars.allSatisfy {
      CharacterSet.lowercaseLetters.union(.decimalDigits).contains($0) || $0 == "." || $0 == "-"
    }
  }

  private static func isAuthHeader(_ name: String) -> Bool {
    let lower = name.lowercased()
    return [
      "authorization", "x-api-key", "api-key", "x-auth-token", "x-access-token", "token",
      "x-e2b-api-key", "x-daytona-api-key",
    ].contains(lower)
  }

  public static func containsPlaintextSecret(_ value: String) -> Bool {
    looksLikePlaintextSecret(value)
  }

  private static func looksLikePlaintextSecret(_ value: String) -> Bool {
    let stripped = replacePlaceholders(value, with: "")
    let prefixes = [
      "sk-", "sk_", "pk_live_", "pk_test_", "rk_", "ghp_", "gho_", "github_pat_",
      "xoxb-", "xoxp-", "AIza", "AKIA", "e2b_", "daytona_", "modal_", "flyv1_", "fm2_",
    ]
    if prefixes.contains(where: { stripped.contains($0) }) { return true }
    if stripped.range(of: "eyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}", options: .regularExpression) != nil {
      return true
    }
    return false
  }

  private static func validateTemplateSyntax(_ text: String, location: String, allowClosingBraces: Bool = false) throws {
    var index = text.startIndex
    while index < text.endIndex {
      if text[index...].hasPrefix("{{") {
        let nameStart = text.index(index, offsetBy: 2)
        guard let close = text[nameStart...].range(of: "}}") else {
          throw SandboxSpecValidationError.malformedTemplate(location: location)
        }
        let token = String(text[nameStart..<close.lowerBound])
        guard !token.isEmpty,
          token.unicodeScalars.allSatisfy({
            CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "."
          })
        else {
          throw SandboxSpecValidationError.malformedTemplate(location: location)
        }
        index = close.upperBound
      } else if !allowClosingBraces && text[index...].hasPrefix("}}") {
        throw SandboxSpecValidationError.malformedTemplate(location: location)
      } else {
        index = text.index(after: index)
      }
    }
  }

  public static func replacePlaceholders(_ text: String, with replacement: String) -> String {
    text.replacingOccurrences(of: "\\{\\{[A-Za-z0-9_.:-]+\\}\\}", with: replacement, options: .regularExpression)
  }
}

/// Persists custom `SandboxSpec` files at `Library/devices/providers/*.json`.
public enum SandboxSpecStore {
  public static let relativeFolder = "devices/providers"

  public static func folderURL(in root: URL) -> URL {
    root.appendingPathComponent(relativeFolder, isDirectory: true)
  }

  public static func fileURL(id: String, in root: URL) -> URL {
    folderURL(in: root).appendingPathComponent("\(id).json")
  }

  public static func loadAll(from root: URL) -> [SandboxSpec] {
    let dir = folderURL(in: root)
    guard let entries = try? FileManager.default.contentsOfDirectory(
      at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
    ) else { return [] }
    let decoder = JSONDecoder()
    var specs: [SandboxSpec] = []
    for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.pathExtension == "json" {
      guard let data = try? Data(contentsOf: url),
        let spec = try? decoder.decode(SandboxSpec.self, from: data),
        (try? spec.validate()) != nil
      else { continue }
      specs.append(spec)
    }
    return specs
  }

  public static func save(_ spec: SandboxSpec, to root: URL) throws {
    try spec.validate()
    let dir = folderURL(in: root)
    try FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
    )
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(spec)
    let url = fileURL(id: spec.id, in: root)
    try data.write(to: url, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  @discardableResult
  public static func delete(id: String, from root: URL) -> Bool {
    guard SandboxSpec.isSafeSlug(id) else { return false }
    let url = fileURL(id: id, in: root)
    guard FileManager.default.fileExists(atPath: url.path) else { return false }
    return (try? FileManager.default.removeItem(at: url)) != nil
  }
}
