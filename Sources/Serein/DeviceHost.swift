import Combine
import Foundation
import SereinCore

/// Central coordinator bridging `DeviceRegistry`, `ComputerHost`, `ShellTransport`,
/// `RestSandboxTransport`, and `DeviceAdapterBridge`.
/// Manages per-thread active device selection, live status dots, and `DeviceContextCapsule`
/// handoffs across devices.
@MainActor
final class DeviceHost: ObservableObject {
  static let shared = DeviceHost()

  @Published private(set) var devices: [Device] = []
  @Published private(set) var activeDeviceByThread: [String: String] = [:]
  @Published private(set) var statuses: [String: DeviceRuntimeState] = [:]
  @Published private(set) var customSpecs: [SandboxSpec] = []
  @Published private(set) var catalogSpecs: [SandboxSpec] = []
  @Published private(set) var sshAliases: [String] = []
  @Published private(set) var tailscalePeers: [TailscalePeer] = []
  @Published private(set) var lastCapsule: DeviceContextCapsule?

  private var registry = DeviceRegistry()
  private var library: Library?
  private weak var computerHost: ComputerHost?

  init() {
    catalogSpecs = Self.loadBundledCatalog()
  }

  /// Loads `Library/devices/registry.json`, migrates legacy `ComputerHost.places` if needed,
  /// and loads custom `SandboxSpec` files from `Library/devices/providers/*.json`.
  func attach(library: Library, computerHost: ComputerHost? = nil) {
    self.library = library
    self.computerHost = computerHost

    let loaded = DeviceRegistry.load(from: library.root)
    let migrated = loaded.migrateFromDiskIfNeeded(root: library.root)
    let ensured = loaded.ensureDefaultLocalDevice(
      dockerAvailable: DockerSocket.installed(),
      builtInAvailable: BuiltInImage.shared.ready
    )
    if !migrated.isEmpty || ensured != nil {
      try? loaded.save(to: library.root)
    }

    self.registry = loaded
    self.customSpecs = SandboxSpecStore.loadAll(from: library.root)
    self.devices = loaded.devices
    seedInitialStatuses()
  }

  // MARK: - Catalog & Specs

  nonisolated static func loadBundledCatalog() -> [SandboxSpec] {
    guard let url = Bundle.assets.url(forResource: "devices-catalog", withExtension: "json", subdirectory: "Catalog"),
      let data = try? Data(contentsOf: url),
      let specs = try? JSONDecoder().decode([SandboxSpec].self, from: data)
    else { return [] }
    return specs.filter { (try? $0.validate()) != nil }
  }

  var allSpecs: [SandboxSpec] {
    var byID: [String: SandboxSpec] = [:]
    for spec in catalogSpecs { byID[spec.id] = spec }
    for spec in customSpecs { byID[spec.id] = spec }
    return byID.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  func spec(for providerID: String) -> SandboxSpec? {
    customSpecs.first { $0.id == providerID } ?? catalogSpecs.first { $0.id == providerID }
  }

  // MARK: - Per-Thread Active Device & Context Capsule

  func activeDevice(for threadID: String) -> Device? {
    if let id = activeDeviceByThread[threadID], let found = devices.first(where: { $0.id == id }) {
      return found
    }
    return devices.first
  }

  /// Returns an explicitly selected remote (`.restSpec` or `.shell`) device for `threadID` (or
  /// persisted for `assistantID` via `assistant_op set_device`), or nil when the thread uses
  /// the assistant's default local `ComputerHost` backend.
  func selectedRemoteDevice(for threadID: String, assistantID: String? = nil) -> Device? {
    let explicitID = activeDeviceByThread[threadID]
      ?? assistantID.flatMap { GateSettings.shared.string(forKey: RelayOrchestrator.assistantDevicePrefix + $0) }
        .flatMap { $0.isEmpty ? nil : $0 }
    guard let id = explicitID,
      let found = devices.first(where: { $0.id == id }),
      found.transport == .restSpec || found.transport == .shell
    else { return nil }
    return found
  }

  func clearActiveDevice(for threadID: String) {
    activeDeviceByThread.removeValue(forKey: threadID)
  }

  func status(for deviceID: String) -> DeviceRuntimeState {
    statuses[deviceID] ?? DeviceRuntimeState(status: .disconnected)
  }

  @discardableResult
  func setActiveDevice(
    _ deviceID: String,
    for threadID: String,
    carryContext: Bool = true,
    cwd: String? = nil,
    gitBranch: String? = nil,
    recentFiles: [String] = [],
    carriedPatch: String? = nil
  ) -> DeviceContextCapsule? {
    guard let target = devices.first(where: { $0.id == deviceID }) else { return nil }
    let previous = activeDevice(for: threadID)
    activeDeviceByThread[threadID] = target.id

    var updated = target
    updated.lastUsedAt = Date()
    registry.upsert(updated)
    devices = registry.devices
    if let root = library?.root {
      try? registry.save(to: root)
    }

    guard carryContext, let previous, previous.id != target.id else { return nil }
    let capsule = DeviceContextCapsule(
      fromDevice: previous.id,
      toDevice: target.id,
      cwd: cwd,
      gitBranch: gitBranch,
      recentFiles: recentFiles,
      carriedPatch: carriedPatch
    )
    lastCapsule = capsule
    return capsule
  }

  /// Applies a `DeviceContextCapsule` on the destination device (creates cwd / applies carried patch
  /// when shell execution is available).
  func applyContextCapsule(_ capsule: DeviceContextCapsule) async throws {
    guard let destination = registry.device(id: capsule.toDevice) else {
      throw SereinError.invalid("Destination device '\(capsule.toDevice)' not found.")
    }
    var commands: [String] = []
    if let cwd = capsule.cwd, !cwd.isEmpty {
      let quoted = "'" + cwd.replacingOccurrences(of: "'", with: "'\\''") + "'"
      commands.append("mkdir -p \(quoted) && cd \(quoted)")
    }
    if let patch = capsule.carriedPatch, !patch.isEmpty {
      let b64 = Data(patch.utf8).base64EncodedString()
      commands.append("printf '%s' '\(b64)' | base64 -d | git apply --check && printf '%s' '\(b64)' | base64 -d | git apply")
    }
    guard !commands.isEmpty else { return }
    _ = try await exec(device: destination, command: commands.joined(separator: " && "), cwd: capsule.cwd)
  }

  // MARK: - Discovery & Verified Registration

  func refreshDiscovery() async {
    sshAliases = ShellTransport.shared.sshAliases()
    tailscalePeers = await TailscaleDiscovery.discover()
    let mcpDevices = DeviceAdapterBridge.shared.discoverMCPDevices()
    for mcp in mcpDevices where registry.device(id: mcp.id) == nil {
      registry.upsert(mcp)
      statuses[mcp.id] = DeviceRuntimeState(status: .ready, detail: "MCP connected")
    }
    devices = registry.devices
  }

  /// Probes a device and updates its live status dot.
  @discardableResult
  func probeDevice(_ deviceID: String) async throws -> DeviceProbeResult {
    guard let device = registry.device(id: deviceID) else {
      throw SereinError.invalid("Unknown device '\(deviceID)'.")
    }
    guard let root = library?.root else {
      throw SereinError.invalid("Serein Library is not attached.")
    }

    statuses[deviceID] = DeviceRuntimeState(status: .connecting, detail: "Probing…")
    do {
      let result: DeviceProbeResult
      switch device.transport {
      case .local:
        result = DeviceProbeResult(
          ok: device.legacyPlace != .unavailable,
          osSummary: "local",
          roundTripVerified: true,
          attempts: 1,
          detail: "Local runtime"
        )
      case .shell:
        result = try await ShellTransport.shared.probe(device: device, libraryRoot: root)
      case .restSpec:
        guard let spec = spec(for: device.providerID) else {
          throw SereinError.invalid("No SandboxSpec found for provider '\(device.providerID)'.")
        }
        let sandboxID: String?
        if case .restSpec(_, let id, _) = device.target { sandboxID = id } else { sandboxID = nil }
        let out = try await RestSandboxTransport.shared.probeWithAutoHeal(spec: spec, sandboxID: sandboxID)
        var updated = device
        updated.target = .restSpec(providerID: spec.id, sandboxID: out.session.sandboxID, sshHost: out.session.sshHost)
        updated.probeVerified = true
        updated.osSummary = out.probe.osSummary
        registry.upsert(updated)
        devices = registry.devices
        try? registry.save(to: root)
        result = out.probe
      case .mcp:
        result = DeviceProbeResult(ok: true, osSummary: "mcp", roundTripVerified: true, attempts: 1, detail: "MCP server")
      case .sandboxedAdapter:
        guard case .sandboxedAdapter(let adapterID, let command, let allowedHosts) = device.target else {
          throw SereinError.invalid("Invalid adapter target.")
        }
        result = try await DeviceAdapterBridge.shared.probeAdapter(
          adapterID: adapterID,
          command: command,
          allowedHosts: allowedHosts,
          libraryRoot: root
        )
      }

      statuses[deviceID] = DeviceRuntimeState(
        status: result.ok ? .ready : .error,
        detail: result.detail,
        osSummary: result.osSummary,
        lastProbedAt: Date()
      )
      return result
    } catch {
      statuses[deviceID] = DeviceRuntimeState(
        status: .error,
        detail: error.localizedDescription,
        lastProbedAt: Date()
      )
      throw error
    }
  }

  /// Validates and probes a custom `SandboxSpec` before saving it to `Library/devices/providers/`.
  @discardableResult
  func saveCustomSpec(
    _ spec: SandboxSpec,
    apiKey: String? = nil,
    probeBeforeSave: Bool = true
  ) async throws -> Device {
    try spec.validate()
    guard let root = library?.root else {
      throw SereinError.invalid("Serein Library is not attached.")
    }
    if let apiKey, !apiKey.isEmpty {
      _ = RestSandboxTransport.shared.saveKey(apiKey, for: spec)
    }

    var sandboxID: String?
    var sshHost: String?
    var osSummary: String?
    if probeBeforeSave {
      let result = try await RestSandboxTransport.shared.probeWithAutoHeal(spec: spec)
      sandboxID = result.session.sandboxID
      sshHost = result.session.sshHost
      osSummary = result.probe.osSummary
    }

    try SandboxSpecStore.save(spec, to: root)
    customSpecs = SandboxSpecStore.loadAll(from: root)

    let device = Device(
      id: "rest-\(spec.id)",
      name: spec.name,
      providerID: spec.id,
      transport: .restSpec,
      target: .restSpec(providerID: spec.id, sandboxID: sandboxID, sshHost: sshHost),
      caps: spec.caps ?? [.shell],
      probeVerified: probeBeforeSave,
      osSummary: osSummary
    )
    registry.upsert(device)
    devices = registry.devices
    try registry.save(to: root)
    statuses[device.id] = DeviceRuntimeState(
      status: probeBeforeSave ? .ready : .disconnected,
      detail: probeBeforeSave ? "Verified (\(osSummary ?? "remote"))" : "Saved",
      osSummary: osSummary,
      lastProbedAt: probeBeforeSave ? Date() : nil
    )
    return device
  }

  /// Executes a shell command on any non-local device.
  func exec(device: Device, command: String, cwd: String? = nil) async throws -> ShellExecResult {
    guard let root = library?.root else {
      throw SereinError.invalid("Serein Library is not attached.")
    }
    switch device.transport {
    case .shell:
      return try await ShellTransport.shared.exec(device: device, command: command, cwd: cwd, libraryRoot: root)
    case .restSpec:
      guard let spec = spec(for: device.providerID) else {
        throw SereinError.invalid("Missing SandboxSpec for '\(device.providerID)'.")
      }
      let sandboxID: String
      if case .restSpec(_, let id, _) = device.target, let id, !id.isEmpty {
        sandboxID = id
      } else {
        let session = try await RestSandboxTransport.shared.createSandbox(spec: spec)
        sandboxID = session.sandboxID
        // Persist newly created sandbox ID so subsequent commands reuse the same session.
        var updated = device
        let existingSSH: String?
        if case .restSpec(_, _, let host) = device.target { existingSSH = host } else { existingSSH = nil }
        updated.target = .restSpec(providerID: spec.id, sandboxID: sandboxID, sshHost: session.sshHost ?? existingSSH)
        updated.lastUsedAt = Date()
        registry.upsert(updated)
        devices = registry.devices
        try? registry.save(to: root)
      }
      return try await RestSandboxTransport.shared.exec(spec: spec, sandboxID: sandboxID, command: command, cwd: cwd)
    case .sandboxedAdapter:
      guard case .sandboxedAdapter(let adapterID, let cmd, let allowedHosts) = device.target else {
        throw SereinError.invalid("Invalid sandboxed adapter target.")
      }
      let res = try await DeviceAdapterBridge.shared.call(
        adapterID: adapterID,
        command: cmd,
        allowedHosts: allowedHosts,
        method: .exec,
        params: ["command": command, "cwd": cwd ?? "/tmp"],
        libraryRoot: root
      )
      return ShellExecResult(
        exitCode: res["exitCode"] as? Int ?? 0,
        stdout: res["stdout"] as? String ?? "",
        stderr: res["stderr"] as? String ?? ""
      )
    case .local, .mcp:
      throw SereinError.invalid("Use ComputerHost or MCP tool calls for \(device.transport.rawValue) devices.")
    }
  }

  private func seedInitialStatuses() {
    for device in devices where statuses[device.id] == nil {
      let status: DeviceStatus
      if device.legacyPlace == .unavailable {
        status = .unavailable
      } else if device.probeVerified || device.transport == .local {
        status = .ready
      } else {
        status = .disconnected
      }
      statuses[device.id] = DeviceRuntimeState(status: status, osSummary: device.osSummary)
    }
  }
}
