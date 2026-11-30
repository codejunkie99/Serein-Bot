import Foundation

/// Persistent store of `Device` records at `Library/devices/registry.json`, decoupled from
/// `assistantID` so any thread can target any device. Automatically migrates legacy
/// `ComputerHost.places` (`[String: ComputerPlace]`) on first load or when new legacy entries
/// appear.
public final class DeviceRegistry {
  public static let relativePath = "devices/registry.json"
  public static let folderName = "devices"

  public struct Snapshot: Codable, Equatable, Sendable {
    public var version: Int
    public var devices: [Device]
    public var migratedAssistantIDs: [String]

    public init(version: Int = 1, devices: [Device] = [], migratedAssistantIDs: [String] = []) {
      self.version = version
      self.devices = devices
      self.migratedAssistantIDs = migratedAssistantIDs
    }
  }

  private(set) public var snapshot: Snapshot

  public var devices: [Device] { snapshot.devices }

  public init(snapshot: Snapshot = Snapshot()) {
    self.snapshot = snapshot
  }

  public static func fileURL(in root: URL) -> URL {
    root.appendingPathComponent(relativePath)
  }

  /// Loads `Library/devices/registry.json` if present, or creates an empty registry.
  public static func load(from root: URL) -> DeviceRegistry {
    let url = fileURL(in: root)
    guard let data = try? Data(contentsOf: url) else {
      return DeviceRegistry()
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    if let decoded = try? decoder.decode(Snapshot.self, from: data) {
      return DeviceRegistry(snapshot: decoded)
    }
    return DeviceRegistry()
  }

  /// Persists the registry atomically to `Library/devices/registry.json` with 0600 permissions.
  public func save(to root: URL) throws {
    let devicesDir = root.appendingPathComponent(Self.folderName, isDirectory: true)
    try FileManager.default.createDirectory(
      at: devicesDir,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: devicesDir.path)

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(snapshot)
    let url = Self.fileURL(in: root)
    try data.write(to: url, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  public func device(id: String) -> Device? {
    snapshot.devices.first { $0.id == id }
  }

  public func upsert(_ device: Device) {
    if let index = snapshot.devices.firstIndex(where: { $0.id == device.id }) {
      snapshot.devices[index] = device
    } else {
      snapshot.devices.append(device)
    }
  }

  @discardableResult
  public func remove(id: String) -> Bool {
    let before = snapshot.devices.count
    snapshot.devices.removeAll { $0.id == id }
    return snapshot.devices.count != before
  }

  /// Migrates legacy `ComputerHost.places` (`[assistantID: ComputerPlace]`) into independent
  /// `Device` entries. Safe to call repeatedly: already-migrated assistant IDs are skipped.
  /// Returns the newly created devices.
  @discardableResult
  public func migrate(
    legacyPlaces: [String: ComputerPlace],
    sshDestinations: [String: String] = [:],
    sshPorts: [String: Int] = [:],
    namesByAssistantID: [String: String] = [:]
  ) -> [Device] {
    var migrated: Set<String> = Set(snapshot.migratedAssistantIDs)
    var added: [Device] = []

    for assistantID in legacyPlaces.keys.sorted() {
      guard !migrated.contains(assistantID), let place = legacyPlaces[assistantID] else { continue }
      let deviceID = Self.migratedDeviceID(assistantID: assistantID, place: place)
      let displayName = namesByAssistantID[assistantID].map { "\($0) · \(place.label)" } ?? place.label
      let device = Self.makeDevice(
        id: deviceID,
        name: displayName,
        place: place,
        assistantID: assistantID,
        sshDestination: sshDestinations[assistantID],
        sshPort: sshPorts[assistantID]
      )
      upsert(device)
      migrated.insert(assistantID)
      added.append(device)
    }

    snapshot.migratedAssistantIDs = migrated.sorted()
    return added
  }

  /// Reads legacy `computers/state.json` (and falls back to `computers/settings.json`) from
  /// `Library` root and migrates any unmigrated `places` entries along with their saved SSH targets.
  @discardableResult
  public func migrateFromDiskIfNeeded(root: URL) -> [Device] {
    struct LegacyOwn: Decodable {
      var target: SSHTarget
    }
    struct LegacySettings: Decodable {
      var places: [String: ComputerPlace]?
      var own: [String: LegacyOwn]?
    }
    let candidates = [
      root.appendingPathComponent("computers/state.json"),
      root.appendingPathComponent("computers/settings.json"),
    ]
    for legacyURL in candidates {
      guard let data = try? Data(contentsOf: legacyURL),
        let decoded = try? JSONDecoder().decode(LegacySettings.self, from: data),
        let places = decoded.places, !places.isEmpty
      else { continue }
      let sshDestinations = (decoded.own ?? [:]).mapValues { $0.target.destination }
      let sshPorts = (decoded.own ?? [:]).compactMapValues { $0.target.port }
      return migrate(legacyPlaces: places, sshDestinations: sshDestinations, sshPorts: sshPorts)
    }
    return []
  }

  /// Ensures at least one default local device is present when the registry is empty.
  @discardableResult
  public func ensureDefaultLocalDevice(dockerAvailable: Bool, builtInAvailable: Bool) -> Device? {
    guard snapshot.devices.isEmpty else { return nil }
    let place = ComputerPlace.defaultPlace(dockerFound: dockerAvailable, builtInExists: builtInAvailable)
    let device = Self.makeDevice(
      id: "local-\(place.rawValue)",
      name: place.label,
      place: place,
      assistantID: nil,
      sshDestination: nil
    )
    upsert(device)
    return device
  }

  public static func migratedDeviceID(assistantID: String, place: ComputerPlace) -> String {
    let clean = assistantID.lowercased().replacingOccurrences(
      of: "[^a-z0-9-]+", with: "-", options: .regularExpression
    ).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    let suffix = clean.isEmpty ? "default" : clean
    return "migrated-\(place.rawValue)-\(suffix)"
  }

  public static func makeDevice(
    id: String,
    name: String,
    place: ComputerPlace,
    assistantID: String?,
    sshDestination: String?,
    sshPort: Int? = nil
  ) -> Device {
    let transport: DeviceTransportKind
    let target: DeviceTarget
    let providerID: String
    var caps: Set<DeviceCap>

    switch place {
    case .docker, .builtIn, .macOS, .unavailable:
      transport = .local
      target = .local(place: place, assistantID: assistantID)
      providerID = place.rawValue
      caps = place == .macOS ? [.desktop] : [.shell, .desktop, .browser, .checkpoint]
      if place == .unavailable { caps = [] }
    case .e2b, .daytona:
      transport = .restSpec
      target = .restSpec(providerID: place.rawValue, sandboxID: nil, sshHost: nil)
      providerID = place.rawValue
      caps = [.shell, .desktop, .browser, .checkpoint]
    case .ownDesktop:
      transport = .shell
      target = .shell(destination: sshDestination ?? "", port: sshPort, hostAlias: nil)
      providerID = "ssh-docker"
      caps = [.shell, .desktop, .browser, .checkpoint]
    case .ownMachine:
      transport = .shell
      target = .shell(destination: sshDestination ?? "", port: sshPort, hostAlias: nil)
      providerID = "ssh"
      caps = [.shell]
    }

    return Device(
      id: id,
      name: name,
      providerID: providerID,
      transport: transport,
      target: target,
      caps: caps,
      legacyPlace: place,
      migratedFromAssistantID: assistantID,
      probeVerified: transport == .local
    )
  }
}
