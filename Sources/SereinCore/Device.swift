import Foundation

/// How Serein reaches a compute device.
public enum DeviceTransportKind: String, Codable, CaseIterable, Hashable, Sendable {
  /// Local container, built-in Linux VM, or macOS guest managed by ComputerHost.
  case local
  /// Remote host reached over SSH or local CLI (`ShellTransport`).
  case shell
  /// Remote sandbox managed via an HTTP/REST `SandboxSpec` (`RestSandboxTransport`).
  case restSpec
  /// Compute-capable MCP server (`DeviceAdapterBridge` / `PluginHost`).
  case mcp
  /// Sandboxed 5-method stdio JSON-RPC adapter (`DeviceAdapterBridge`).
  case sandboxedAdapter
}

/// Capabilities a device exposes to Serein and the user.
public enum DeviceCap: String, Codable, CaseIterable, Hashable, Sendable {
  case shell
  case desktop
  case browser
  case checkpoint
}

/// Connection target details for each `DeviceTransportKind`.
public enum DeviceTarget: Codable, Hashable, Sendable {
  case local(place: ComputerPlace, assistantID: String?)
  case shell(destination: String, port: Int?, hostAlias: String?)
  case restSpec(providerID: String, sandboxID: String?, sshHost: String?)
  case mcp(serverID: String, endpoint: String?)
  case sandboxedAdapter(adapterID: String, command: [String], allowedHosts: [String])

  public var transportKind: DeviceTransportKind {
    switch self {
    case .local: return .local
    case .shell: return .shell
    case .restSpec: return .restSpec
    case .mcp: return .mcp
    case .sandboxedAdapter: return .sandboxedAdapter
    }
  }
}

/// Live connection status for a device, powering status dots in the UI.
public enum DeviceStatus: String, Codable, Hashable, Sendable {
  case disconnected
  case connecting
  case ready
  case paused
  case error
  case unavailable
}

/// Runtime status snapshot for a device.
public struct DeviceRuntimeState: Equatable, Sendable {
  public var status: DeviceStatus
  public var detail: String?
  public var osSummary: String?
  public var lastProbedAt: Date?

  public init(
    status: DeviceStatus = .disconnected,
    detail: String? = nil,
    osSummary: String? = nil,
    lastProbedAt: Date? = nil
  ) {
    self.status = status
    self.detail = detail
    self.osSummary = osSummary
    self.lastProbedAt = lastProbedAt
  }
}

/// A compute device that any thread can target, decoupled from `assistantID`.
public struct Device: Codable, Identifiable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var providerID: String
  public var transport: DeviceTransportKind
  public var target: DeviceTarget
  public var caps: Set<DeviceCap>
  public var legacyPlace: ComputerPlace?
  public var migratedFromAssistantID: String?
  public var probeVerified: Bool
  public var osSummary: String?
  public var createdAt: Date
  public var lastUsedAt: Date?

  public init(
    id: String,
    name: String,
    providerID: String,
    transport: DeviceTransportKind,
    target: DeviceTarget,
    caps: Set<DeviceCap>,
    legacyPlace: ComputerPlace? = nil,
    migratedFromAssistantID: String? = nil,
    probeVerified: Bool = false,
    osSummary: String? = nil,
    createdAt: Date = Date(),
    lastUsedAt: Date? = nil
  ) {
    self.id = id
    self.name = name
    self.providerID = providerID
    self.transport = transport
    self.target = target
    self.caps = caps
    self.legacyPlace = legacyPlace
    self.migratedFromAssistantID = migratedFromAssistantID
    self.probeVerified = probeVerified
    self.osSummary = osSummary
    self.createdAt = createdAt
    self.lastUsedAt = lastUsedAt
  }
}

/// Portable working-context snapshot carried when switching a thread between devices.
public struct DeviceContextCapsule: Codable, Equatable, Sendable {
  public var fromDevice: String
  public var toDevice: String
  public var cwd: String?
  public var gitBranch: String?
  public var recentFiles: [String]
  public var carriedPatch: String?
  public var createdAt: Date

  public init(
    fromDevice: String,
    toDevice: String,
    cwd: String? = nil,
    gitBranch: String? = nil,
    recentFiles: [String] = [],
    carriedPatch: String? = nil,
    createdAt: Date = Date()
  ) {
    self.fromDevice = fromDevice
    self.toDevice = toDevice
    self.cwd = cwd
    self.gitBranch = gitBranch
    self.recentFiles = recentFiles
    self.carriedPatch = carriedPatch
    self.createdAt = createdAt
  }
}
