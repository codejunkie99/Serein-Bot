import Foundation
import SereinCore

/// Verification suite for Unit 4 Core (Devices, Registry migration, SandboxSpec validation,
/// device_probe gate, catalog presets, SSH/Tailscale parsing).
enum DeviceChecks {
  static func runAll() async throws -> [String] {
    var results: [String] = []
    func check(_ condition: Bool, _ label: String) throws {
      if !condition {
        throw SereinError.invalid("FAIL: \(label)\n" + results.joined(separator: "\n"))
      }
      results.append("PASS: \(label)")
    }

    // 1. DeviceRegistry migration from legacy ComputerPlace / ComputerHost.places
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("serein-device-checks-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let legacyPlaces: [String: ComputerPlace] = [
      "assistant-alpha": .docker,
      "assistant-beta": .e2b,
      "assistant-gamma": .ownMachine,
    ]
    let registry = DeviceRegistry()
    let migrated = registry.migrate(
      legacyPlaces: legacyPlaces,
      sshDestinations: ["assistant-gamma": "dev@100.64.0.12"],
      namesByAssistantID: ["assistant-alpha": "Alpha"]
    )
    try check(migrated.count == 3, "DeviceRegistry migrates all 3 legacy ComputerPlace entries")
    try check(
      registry.migrate(legacyPlaces: legacyPlaces).isEmpty,
      "DeviceRegistry migration is idempotent across repeated calls"
    )
    try registry.save(to: tempRoot)
    let reloaded = DeviceRegistry.load(from: tempRoot)
    try check(reloaded.devices.count == 3, "DeviceRegistry persists and reloads from Library/devices/registry.json")
    try check(
      reloaded.devices.contains { $0.providerID == "e2b" && $0.transport == .restSpec },
      "Legacy .e2b migrates to .restSpec transport decoupled from assistantID"
    )
    try check(
      reloaded.devices.contains {
        if case .shell(let dest, _, _) = $0.target { return dest == "dev@100.64.0.12" }
        return false
      },
      "Legacy .ownMachine migrates to .shell transport with SSH destination"
    )

    // 2. SandboxSpec secret rejection & HTTPS pinning via ProviderAddress
    let validSpec = SandboxSpec(
      id: "test-cloud",
      name: "Test Cloud",
      allowedHosts: ["api.example.com"],
      keychainID: "device.test-cloud",
      create: HTTPActionSpec(
        method: "POST",
        urlTemplate: "https://api.example.com/v1/sandboxes",
        headers: ["Authorization": "Bearer {{key}}"],
        bodyTemplate: "{}"
      ),
      exec: HTTPActionSpec(
        method: "POST",
        urlTemplate: "https://api.example.com/v1/sandboxes/{{sandboxId}}/exec",
        headers: ["Authorization": "Bearer {{key}}"],
        bodyTemplate: "{\"cmd\":\"{{command}}\"}"
      )
    )
    try validSpec.validate()
    try check(true, "Valid HTTPS SandboxSpec with {{key}} passes validation")

    var httpSpec = validSpec
    httpSpec.create.urlTemplate = "http://api.example.com/v1/sandboxes"
    var rejectedHTTP = false
    do { try httpSpec.validate() } catch SandboxSpecValidationError.insecureOrDisallowedURL { rejectedHTTP = true }
    try check(rejectedHTTP, "SandboxSpec rejects plain http:// URL via ProviderAddress")

    var metadataSpec = validSpec
    metadataSpec.allowedHosts = ["169.254.169.254"]
    metadataSpec.create.urlTemplate = "https://169.254.169.254/latest"
    var rejectedMetadata = false
    do { try metadataSpec.validate() } catch { rejectedMetadata = true }
    try check(rejectedMetadata, "SandboxSpec rejects cloud metadata IP")

    var plaintextSpec = validSpec
    plaintextSpec.create.headers = ["Authorization": "Bearer sk-real-secret-token-12345"]
    var rejectedPlaintext = false
    do { try plaintextSpec.validate() } catch SandboxSpecValidationError.plaintextSecretDetected {
      rejectedPlaintext = true
    }
    try check(rejectedPlaintext, "SandboxSpec rejects plaintext secret in Authorization header")

    var keyInURLSpec = validSpec
    keyInURLSpec.create.urlTemplate = "https://api.example.com/v1/sandboxes/{{key}}"
    var rejectedKeyInURL = false
    do { try keyInURLSpec.validate() } catch SandboxSpecValidationError.keyInURLOrSSH {
      rejectedKeyInURL = true
    }
    try check(rejectedKeyInURL, "SandboxSpec rejects {{key}} inside URL template")

    var missingKeySpec = validSpec
    missingKeySpec.create.headers = ["Content-Type": "application/json"]
    missingKeySpec.exec?.headers = ["Content-Type": "application/json"]
    var rejectedMissingKey = false
    do { try missingKeySpec.validate() } catch SandboxSpecValidationError.missingKeyTemplate {
      rejectedMissingKey = true
    }
    try check(rejectedMissingKey, "SandboxSpec requires {{key}} in at least one action")

    // 3. Bundled devices-catalog.json & Agent37 preset
    let catalog = DeviceHost.loadBundledCatalog()
    let expectedIDs: Set<String> = [
      "agent37", "e2b", "daytona", "fly-sprites", "exe-dev",
      "modal", "blaxel", "vercel-sandbox", "opensandbox",
    ]
    let loadedIDs = Set(catalog.map(\.id))
    try check(expectedIDs.isSubset(of: loadedIDs), "devices-catalog.json loads and validates all 9 presets")
    let agent37 = catalog.first { $0.id == "agent37" }
    try check(
      agent37?.allowedHosts == ["api.agent37.com"] && agent37?.keychainID == "device.agent37",
      "Agent37 preset has expected host allowlist and device.agent37 keychainID"
    )

    // 4. device_probe gate with up to 3 auto-heal retries & {{key}} injection
    final class ProbeCounter: @unchecked Sendable {
      private let lock = NSLock()
      var execCalls = 0
      var createCalls = 0
      var sawInjectedKey = false
    }
    let counter = ProbeCounter()
    let mockTransport = RestSandboxTransport(executor: { request in
      let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
      let path = request.url?.path ?? ""
      counter.sawInjectedKey = auth == "Bearer test-secret-xyz"
      if request.httpMethod == "POST", path.hasSuffix("/sandboxes") {
        counter.createCalls += 1
        let json = "{\"id\":\"sb-\(counter.createCalls)\"}"
        return (Data(json.utf8), 200)
      }
      if request.httpMethod == "POST", path.contains("/exec") {
        counter.execCalls += 1
        if counter.execCalls < 3 {
          // Simulate 2 transient failures before auto-heal succeeds on attempt 3
          return (Data("{\"output\":\"booting\",\"exit_code\":1}".utf8), 200)
        }
        let okOut = "{\"output\":\"serein_ok\\nLinux aarch64\\nserein_probe_ok\\n\",\"exit_code\":0}"
        return (Data(okOut.utf8), 200)
      }
      return (Data("{}".utf8), 200)
    })

    let probeOut = try await mockTransport.probeWithAutoHeal(
      spec: validSpec,
      maxAutoHealRetries: 3,
      overrideKey: "test-secret-xyz"
    )
    try check(
      probeOut.probe.ok && probeOut.probe.attempts == 3 && probeOut.probe.osSummary == "Linux aarch64",
      "device_probe gate auto-heals across retries and verifies uname + round-trip"
    )
    try check(counter.sawInjectedKey, "RestSandboxTransport injects {{key}} into Authorization header in memory")
    try check(
      RestSandboxTransport.redact("bad token test-secret-xyz", secret: "test-secret-xyz") == "bad token [REDACTED]",
      "RestSandboxTransport redacts secrets from error text"
    )

    // 5. SSH config alias parsing & Tailscale JSON discovery parsing
    let sshConfig = """
      Host *
        ServerAliveInterval 60
      Host devbox prod-gpu
        HostName 10.0.0.5
        User ubuntu
      Host *.internal
        User ops
      """
    let aliases = SSHConfigHosts.aliases(sshConfig)
    try check(aliases == ["devbox", "prod-gpu"], "SSHConfigHosts parses concrete aliases and skips wildcards")

    let tailscaleJSON = """
      {
        "Peer": {
          "nodekey:1": {
            "ID": "n1",
            "HostName": "gpu-box",
            "DNSName": "gpu-box.tail123.ts.net.",
            "TailscaleIPs": ["100.64.0.42"],
            "OS": "linux",
            "Online": true
          },
          "nodekey:2": {
            "ID": "n2",
            "HostName": "offline-mac",
            "DNSName": "offline-mac.tail123.ts.net.",
            "TailscaleIPs": ["100.64.0.99"],
            "OS": "macOS",
            "Online": false
          }
        }
      }
      """
    let peers = TailscaleDiscovery.parse(jsonData: Data(tailscaleJSON.utf8))
    try check(
      peers.count == 2 && peers.first?.preferredHost == "gpu-box.tail123.ts.net" && peers.first?.online == true,
      "TailscaleDiscovery parses tailscale status --json and orders online peers first"
    )

    // 6. DeviceContextCapsule round-trip
    let capsule = DeviceContextCapsule(
      fromDevice: "local-docker",
      toDevice: "rest-agent37",
      cwd: "/workspace/app",
      gitBranch: "feat/devices",
      recentFiles: ["Sources/App.swift"],
      carriedPatch: "diff --git a/a b/a"
    )
    let capsuleData = try JSONEncoder().encode(capsule)
    let decodedCapsule = try JSONDecoder().decode(DeviceContextCapsule.self, from: capsuleData)
    try check(decodedCapsule == capsule, "DeviceContextCapsule encodes and decodes cleanly")

    return results
  }
}
