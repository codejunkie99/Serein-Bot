import Foundation

/// A non-secret configuration input rendered in `DeviceConnectCard` or `CapabilitySpec`
/// (e.g. `region`, `orgId`, `template`).
public struct ProviderConfigField: Codable, Equatable, Hashable, Identifiable, Sendable {
  public enum Kind: String, Codable, CaseIterable, Sendable {
    case text
    case picker
  }

  public var id: String
  public var label: String
  public var placeholder: String?
  public var kind: Kind
  public var options: [String]?
  public var defaultValue: String?
  public var required: Bool

  public init(
    id: String,
    label: String,
    placeholder: String? = nil,
    kind: Kind = .text,
    options: [String]? = nil,
    defaultValue: String? = nil,
    required: Bool = false
  ) {
    self.id = id
    self.label = label
    self.placeholder = placeholder
    self.kind = kind
    self.options = options
    self.defaultValue = defaultValue
    self.required = required
  }
}

/// A Keychain-only secret input rendered strictly as a `SecureField` pinned to `hosts`.
public struct ProviderSecretField: Codable, Equatable, Hashable, Identifiable, Sendable {
  public var id: String
  public var label: String
  public var placeholder: String?
  public var keychainID: String
  public var hosts: [String]
  public var helpURL: String?

  public init(
    id: String = "api_key",
    label: String = "API Key",
    placeholder: String? = nil,
    keychainID: String,
    hosts: [String],
    helpURL: String? = nil
  ) {
    self.id = id
    self.label = label
    self.placeholder = placeholder
    self.keychainID = keychainID
    self.hosts = hosts
    self.helpURL = helpURL
  }
}

/// Strict typed descriptor produced after researching an unknown provider's docs in a tool turn.
/// Passed to `device_connect_card` so the native host renders the exact Keychain and config fields.
public struct ProviderConnectDescriptor: Codable, Equatable, Hashable, Sendable {
  public enum TransportKind: String, Codable, CaseIterable, Sendable {
    case mcp
    case ssh
    case rest
    case cliAdapter = "cli_adapter"
  }

  public var providerID: String
  public var name: String
  public var docsURL: String?
  public var transportKind: TransportKind
  public var secretFields: [ProviderSecretField]
  public var configFields: [ProviderConfigField]
  public var draftSpec: SandboxSpec?
  public var sshHint: String?
  public var mcpURL: String?

  public init(
    providerID: String,
    name: String,
    docsURL: String? = nil,
    transportKind: TransportKind = .rest,
    secretFields: [ProviderSecretField] = [],
    configFields: [ProviderConfigField] = [],
    draftSpec: SandboxSpec? = nil,
    sshHint: String? = nil,
    mcpURL: String? = nil
  ) {
    self.providerID = providerID
    self.name = name
    self.docsURL = docsURL
    self.transportKind = transportKind
    self.secretFields = secretFields
    self.configFields = configFields
    self.draftSpec = draftSpec
    self.sshHint = sshHint
    self.mcpURL = mcpURL
  }

  public func validate() throws {
    guard SandboxSpec.isSafeSlug(providerID) else {
      throw SereinError.invalid("ProviderConnectDescriptor providerID '\(providerID)' must be a safe lowercase slug.")
    }
    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw SereinError.invalid("ProviderConnectDescriptor name must not be empty.")
    }
    guard secretFields.count <= 3 else {
      throw SereinError.invalid("ProviderConnectDescriptor allows at most 3 secretFields.")
    }
    guard configFields.count <= 4 else {
      throw SereinError.invalid("ProviderConnectDescriptor allows at most 4 configFields.")
    }
    if let docs = docsURL?.trimmingCharacters(in: .whitespacesAndNewlines), !docs.isEmpty {
      guard docs.lowercased().hasPrefix("https://"), ProviderAddress.syntax(docs, place: .cloud) == nil else {
        throw SereinError.invalid("ProviderConnectDescriptor docsURL must be a public https:// URL.")
      }
    }
    for field in secretFields {
      guard SandboxSpec.isSafeSlug(field.id) || field.id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else {
        throw SereinError.invalid("Secret field id '\(field.id)' is invalid.")
      }
      guard !field.hosts.isEmpty, field.hosts.count <= SecretVault.maxHosts else {
        throw SereinError.invalid("Secret field '\(field.label)' must list 1 to \(SecretVault.maxHosts) HTTPS hosts.")
      }
      for host in field.hosts {
        guard let clean = SecretVault.host(host), ProviderAddress.syntax("https://\(clean)", place: .cloud) == nil else {
          throw SereinError.invalid("Secret field '\(field.label)' host '\(host)' is not a valid public HTTPS hostname.")
        }
      }
    }
    for field in configFields {
      guard !field.id.isEmpty, field.id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else {
        throw SereinError.invalid("Config field id '\(field.id)' is invalid.")
      }
      if field.kind == .picker {
        let opts = field.options ?? []
        guard opts.count >= 2, opts.count <= 12 else {
          throw SereinError.invalid("Picker field '\(field.label)' must provide 2 to 12 options.")
        }
      }
    }
    if let spec = draftSpec {
      try spec.validate()
    }
    if let mcp = mcpURL?.trimmingCharacters(in: .whitespacesAndNewlines), !mcp.isEmpty {
      guard mcp.lowercased().hasPrefix("https://"), ProviderAddress.syntax(mcp, place: .cloud) == nil else {
        throw SereinError.invalid("ProviderConnectDescriptor mcpURL must be a public https:// URL.")
      }
    }
  }
}

/// One typed parameter for a runtime `CapabilityActionSpec`.
public struct CapabilityParam: Codable, Equatable, Hashable, Sendable {
  public var name: String
  public var type: String
  public var description: String?
  public var required: Bool

  public init(name: String, type: String = "string", description: String? = nil, required: Bool = false) {
    self.name = name
    self.type = type
    self.description = description
    self.required = required
  }
}

/// How a runtime capability action executes (data-driven, never arbitrary generated Swift/JS).
public enum CapabilityActionRunner: Codable, Equatable, Hashable, Sendable {
  case http(HTTPActionSpec)
  case shell(commandTemplate: String, deviceID: String?)
  case browser(urlTemplate: String, goalTemplate: String)
}

/// One callable action inside a dynamically registered `CapabilitySpec`.
public struct CapabilityActionSpec: Codable, Equatable, Hashable, Sendable {
  public enum Effect: String, Codable, CaseIterable, Sendable {
    case read
    case change
  }

  public var name: String
  public var description: String
  public var effect: Effect
  public var params: [CapabilityParam]
  public var runner: CapabilityActionRunner

  public init(
    name: String,
    description: String,
    effect: Effect = .read,
    params: [CapabilityParam] = [],
    runner: CapabilityActionRunner
  ) {
    self.name = name
    self.description = description
    self.effect = effect
    self.params = params
    self.runner = runner
  }
}

/// Declarative runtime capability pack persisted in `Library/capabilities/<id>.json`.
/// Exposed dynamically through `tools_more` + `tool_run` without mutating `tools/list` or
/// busting prompt caching.
public struct CapabilitySpec: Codable, Identifiable, Equatable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var summary: String
  public var docsURL: String?
  public var allowedHosts: [String]
  public var keychainID: String?
  public var configDefaults: [String: String]
  public var actions: [CapabilityActionSpec]
  public var verifiedAt: Date?

  public init(
    id: String,
    name: String,
    summary: String,
    docsURL: String? = nil,
    allowedHosts: [String] = [],
    keychainID: String? = nil,
    configDefaults: [String: String] = [:],
    actions: [CapabilityActionSpec],
    verifiedAt: Date? = nil
  ) {
    self.id = id
    self.name = name
    self.summary = summary
    self.docsURL = docsURL
    self.allowedHosts = allowedHosts
    self.keychainID = keychainID
    self.configDefaults = configDefaults
    self.actions = actions
    self.verifiedAt = verifiedAt
  }

  public static func toolName(capabilityID: String, actionName: String) -> String {
    "cap:\(capabilityID).\(actionName)"
  }

  public static func parseToolName(_ full: String) -> (capabilityID: String, actionName: String)? {
    guard full.hasPrefix("cap:") else { return nil }
    let body = String(full.dropFirst(4))
    guard let dot = body.lastIndex(of: ".") else { return nil }
    let capID = String(body[..<dot])
    let action = String(body[body.index(after: dot)...])
    guard !capID.isEmpty, !action.isEmpty else { return nil }
    return (capID, action)
  }

  public func validate() throws {
    guard SandboxSpec.isSafeSlug(id) else {
      throw SereinError.invalid("CapabilitySpec id '\(id)' must use lowercase letters, digits, dots, or hyphens.")
    }
    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw SereinError.invalid("CapabilitySpec name must not be empty.")
    }
    guard !actions.isEmpty, actions.count <= 16 else {
      throw SereinError.invalid("CapabilitySpec '\(id)' must define 1 to 16 actions.")
    }
    if let docs = docsURL?.trimmingCharacters(in: .whitespacesAndNewlines), !docs.isEmpty {
      guard docs.lowercased().hasPrefix("https://"), ProviderAddress.syntax(docs, place: .cloud) == nil else {
        throw SereinError.invalid("CapabilitySpec '\(id)' docsURL must be a public https:// URL.")
      }
    }
    let normalizedHosts = Set(allowedHosts.map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) })
    for host in normalizedHosts {
      guard let valid = SecretVault.host(host), ProviderAddress.syntax("https://\(valid)", place: .cloud) == nil else {
        throw SereinError.invalid("CapabilitySpec '\(id)' host '\(host)' is not a valid public HTTPS hostname.")
      }
    }
    var seenActions: Set<String> = []
    for action in actions {
      guard !action.name.isEmpty, action.name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else {
        throw SereinError.invalid("Capability action name '\(action.name)' is invalid.")
      }
      guard seenActions.insert(action.name).inserted else {
        throw SereinError.invalid("Duplicate capability action '\(action.name)' in '\(id)'.")
      }
      switch action.runner {
      case .http(let http):
        let probeURL = SandboxSpec.replacePlaceholders(http.urlTemplate, with: "sample")
        if http.urlTemplate.contains("{{key}}") {
          throw SereinError.invalid("Action '\(action.name)' must never put {{key}} in urlTemplate.")
        }
        if let refused = ProviderAddress.syntax(probeURL, place: .cloud) {
          throw SereinError.invalid("Action '\(action.name)' URL refused: \(refused)")
        }
        guard let host = URL(string: probeURL)?.host?.lowercased(), normalizedHosts.contains(host) else {
          throw SereinError.invalid("Action '\(action.name)' host is not in allowedHosts for '\(id)'.")
        }
        for (hName, hVal) in http.headers {
          if hName.lowercased() == "authorization", !hVal.contains("{{key}}"), !hVal.contains("{{secret:"), !hVal.trimmingCharacters(in: .whitespaces).isEmpty {
            throw SereinError.invalid("Action '\(action.name)' Authorization header must use {{key}} or {{secret:<id>}}.")
          }
          if SandboxSpec.containsPlaintextSecret(hVal) {
            throw SereinError.invalid("Plaintext secret detected in '\(action.name)' header '\(hName)'.")
          }
        }
        if let body = http.bodyTemplate, SandboxSpec.containsPlaintextSecret(body) {
          throw SereinError.invalid("Plaintext secret detected in '\(action.name)' bodyTemplate.")
        }
      case .shell(let template, _):
        guard !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw SereinError.invalid("Shell action '\(action.name)' commandTemplate must not be empty.")
        }
      case .browser(let urlTemplate, let goalTemplate):
        let probeURL = SandboxSpec.replacePlaceholders(urlTemplate, with: "sample")
        guard probeURL.lowercased().hasPrefix("https://"), ProviderAddress.syntax(probeURL, place: .cloud) == nil else {
          throw SereinError.invalid("Browser action '\(action.name)' urlTemplate must be a public https:// URL.")
        }
        guard !goalTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw SereinError.invalid("Browser action '\(action.name)' goalTemplate must not be empty.")
        }
      }
    }
  }

  /// Generates MCP-compatible tool schema entries for `tools_more` / `tool_run`.
  public func toolDefinitions() -> [[String: Any]] {
    actions.map { action in
      var props: [String: Any] = [:]
      var req: [String] = []
      for p in action.params {
        var entry: [String: Any] = ["type": p.type]
        if let desc = p.description, !desc.isEmpty { entry["description"] = desc }
        props[p.name] = entry
        if p.required { req.append(p.name) }
      }
      return [
        "name": Self.toolName(capabilityID: id, actionName: action.name),
        "description": "[\(name)] \(action.description)",
        "inputSchema": [
          "type": "object",
          "properties": props,
          "required": req,
          "additionalProperties": false,
        ],
      ]
    }
  }
}

/// Persists validated `CapabilitySpec` files at `Library/capabilities/*.json`.
public enum CapabilityStore {
  public static let relativeFolder = "capabilities"

  public static func folderURL(in root: URL) -> URL {
    root.appendingPathComponent(relativeFolder, isDirectory: true)
  }

  public static func fileURL(id: String, in root: URL) -> URL {
    folderURL(in: root).appendingPathComponent("\(id).json")
  }

  public static func loadAll(from root: URL) -> [CapabilitySpec] {
    let dir = folderURL(in: root)
    guard let entries = try? FileManager.default.contentsOfDirectory(
      at: dir,
      includingPropertiesForKeys: nil,
      options: [.skipsHiddenFiles]
    ) else {
      return []
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    var loaded: [CapabilitySpec] = []
    for url in entries where url.pathExtension.lowercased() == "json" {
      guard let data = try? Data(contentsOf: url),
        let spec = try? decoder.decode(CapabilitySpec.self, from: data),
        (try? spec.validate()) != nil
      else { continue }
      loaded.append(spec)
    }
    return loaded.sorted { $0.id < $1.id }
  }

  public static func save(_ spec: CapabilitySpec, to root: URL) throws {
    try spec.validate()
    let dir = folderURL(in: root)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(spec)
    let url = fileURL(id: spec.id, in: root)
    try data.write(to: url, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  public static func remove(id: String, from root: URL) throws {
    let url = fileURL(id: id, in: root)
    if FileManager.default.fileExists(atPath: url.path) {
      try FileManager.default.removeItem(at: url)
    }
  }
}
