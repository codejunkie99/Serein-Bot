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

    // 7. CapabilitySpec + CapabilityStore persistence and security validation
    let validCap = CapabilitySpec(
      id: "runpod",
      name: "RunPod",
      summary: "List and stop GPU pods",
      docsURL: "https://docs.runpod.io",
      allowedHosts: ["api.runpod.io"],
      keychainID: "device.runpod",
      configDefaults: ["region": "US-TX-3"],
      actions: [
        CapabilityActionSpec(
          name: "list_pods",
          description: "List active GPU pods",
          effect: .read,
          runner: .http(HTTPActionSpec(
            method: "POST",
            urlTemplate: "https://api.runpod.io/graphql",
            headers: ["Authorization": "Bearer {{key}}", "X-Region": "{{field.region}}"],
            bodyTemplate: "{\"query\":\"{ myself { pods { id } } }\"}"
          ))
        ),
      ]
    )
    try CapabilityStore.save(validCap, to: tempRoot)
    let loadedCaps = CapabilityStore.loadAll(from: tempRoot)
    try check(loadedCaps.count == 1 && loadedCaps.first?.id == "runpod", "CapabilityStore saves and reloads validated CapabilitySpec")

    let badCap = CapabilitySpec(
      id: "bad-cap",
      name: "Bad",
      summary: "HTTP endpoint",
      allowedHosts: ["api.example.com"],
      actions: [
        CapabilityActionSpec(
          name: "leak",
          description: "Bad",
          runner: .http(HTTPActionSpec(method: "GET", urlTemplate: "http://api.example.com/v1?k={{key}}"))
        ),
      ]
    )
    var badCapRejected = false
    do { try badCap.validate() } catch { badCapRejected = true }
    try check(badCapRejected, "CapabilitySpec rejects plain http:// and {{key}} in URL")

    // 8. ProviderConnectDescriptor validation & {{field.<id>}} substitution
    var specWithField = validSpec
    specWithField.defaultFields = ["region": "us-east-1"]
    specWithField.create.headers["X-Region"] = "{{field.region}}"
    let fieldReq = try RestSandboxTransport.shared.buildRequest(spec: specWithField, action: specWithField.create, variables: ["sandboxName": "box"], key: "secret_123")
    try check(fieldReq.value(forHTTPHeaderField: "X-Region") == "us-east-1", "RestSandboxTransport substitutes {{field.<id>}} headers")

    let desc = ProviderConnectDescriptor(
      providerID: "runpod",
      name: "RunPod",
      docsURL: "https://docs.runpod.io",
      transportKind: .rest,
      secretFields: [ProviderSecretField(label: "RunPod API Key", keychainID: "device.runpod", hosts: ["api.runpod.io"])],
      configFields: [ProviderConfigField(id: "region", label: "Region", kind: .picker, options: ["US-TX-3", "EU-RO-1"], defaultValue: "US-TX-3")],
      draftSpec: specWithField
    )
    try desc.validate()
    try check(true, "ProviderConnectDescriptor validates docsURL, secretFields, configFields, and draftSpec")

    // 9. UITree Keychain-only `.secret` block isolation
    let secretTreeResult = UITree.parse([
      "title": "Connect RunPod",
      "blocks": [
        ["type": "secret", "label": "RunPod API Key", "hosts": ["api.runpod.io"]],
        ["type": "button", "label": "Connect"],
      ],
    ])
    if case .success(let secretTree) = secretTreeResult {
      let msg = secretTree.message(pressing: "Connect", values: ["0": .words("rp_live_never_leak")])
      try check(msg == "Connect" && !msg.contains("rp_live_never_leak"), "UITree secret block never leaks into UITree.message")
    } else {
      try check(false, "UITree secret block parses with valid HTTPS host")
    }

    // 10. PR #23 Codex review regressions: SSH probe quoting, existing sandbox preservation, per-host secret pinning, mac_script labels
    try check(
      !DeviceProbeResult.command.contains("\\") && SSHInvocation.remote(["sh", "-lc", DeviceProbeResult.command]) != nil,
      "DeviceProbeResult.command passes SSHInvocation.remote quoting with no backslashes"
    )

    final class PreserveCounter: @unchecked Sendable {
      var sawDelete = false
    }
    let preserveCounter = PreserveCounter()
    let preserveTransport = RestSandboxTransport(executor: { req in
      if req.httpMethod?.uppercased() == "DELETE" {
        preserveCounter.sawDelete = true
        return (Data("{}".utf8), 204)
      }
      return (Data("{\"stdout\":\"\",\"exit_code\":1}".utf8), 500)
    })
    var existingProbeThrew = false
    do {
      _ = try await preserveTransport.probeWithAutoHeal(
        spec: validSpec,
        sandboxID: "user-existing-sbx",
        maxAutoHealRetries: 2,
        overrideKey: "test-secret-xyz"
      )
    } catch {
      existingProbeThrew = true
    }
    try check(
      existingProbeThrew && !preserveCounter.sawDelete,
      "RestSandboxTransport preserves caller-supplied existing sandbox when health probe fails"
    )

    let stripeRecord = SecretRecord(
      id: "sec-stripe",
      name: "Stripe Key",
      hosts: ["api.stripe.com"],
      kind: .key,
      savedAt: Date()
    )
    try check(
      SecretVault.allows(stripeRecord, host: "api.stripe.com") && !SecretVault.allows(stripeRecord, host: "evil.example.com"),
      "SecretVault per-request host pinning rejects cross-host exfiltration"
    )

    try check(
      AgentStep.label(tool: "mac_script", arguments: ["source": "tell application \"Notes\" to count notes"]) == "Ran a script in Notes"
        && AgentStep.label(tool: "mac_script", arguments: ["source": "return 1"]) == "Ran a Mac script",
      "AgentStep mac_script labels name the target app without 'Proposed'"
    )

    // 11. Legacy computers/state.json migration check (including saved OwnSettings SSH targets)
    let legacyRoot = tempRoot.appendingPathComponent("legacy-state-check", isDirectory: true)
    let legacyComputersDir = legacyRoot.appendingPathComponent("computers", isDirectory: true)
    try FileManager.default.createDirectory(at: legacyComputersDir, withIntermediateDirectories: true)
    let stateJSON = #"{"places":{"assistant-prod":"e2b","assistant-ssh":"ownMachine"},"own":{"assistant-ssh":{"target":"ubuntu@10.0.0.9:2222","access":"act"}}}"#
    try Data(stateJSON.utf8).write(to: legacyComputersDir.appendingPathComponent("state.json"))
    let stateReg = DeviceRegistry()
    let migratedFromState = stateReg.migrateFromDiskIfNeeded(root: legacyRoot)
    let expectedE2B = DeviceRegistry.migratedDeviceID(assistantID: "assistant-prod", place: .e2b)
    let expectedSSH = DeviceRegistry.migratedDeviceID(assistantID: "assistant-ssh", place: .ownMachine)
    let migratedSSH = stateReg.devices.first(where: { $0.id == expectedSSH })
    var migratedSSHTargetOK = false
    if let dev = migratedSSH, let parsed = try? ShellTransport.shared.sshTarget(for: dev) {
      migratedSSHTargetOK = (parsed.destination == "ubuntu@10.0.0.9" && parsed.port == 2222)
    }
    try check(
      migratedFromState.count == 2
        && stateReg.devices.contains(where: { $0.id == expectedE2B && $0.transport == .restSpec })
        && migratedSSH?.transport == .shell
        && migratedSSHTargetOK,
      "DeviceRegistry.migrateFromDiskIfNeeded reads real legacy computers/state.json including SSH targets"
    )

    // 12. PR #23 round-3 regressions: ssh-container isolation wrapper, capability approval effect, secret ID dedup
    let containerDevice = Device(
      id: "ssh-prod-box",
      name: "Prod Box",
      providerID: "ssh-container",
      transport: .shell,
      target: .shell(destination: "ubuntu@10.0.0.5", port: nil, hostAlias: nil),
      caps: [.shell]
    )
    let wrappedContainer = ShellTransport.wrappedCommand(for: containerDevice, command: DeviceProbeResult.command, cwd: "/tmp/app")
    try check(
      wrappedContainer.contains("docker exec serein-ssh-prod-box")
        && wrappedContainer.contains("command -v docker")
        && !wrappedContainer.contains("\\")
        && SSHInvocation.remote(["sh", "-lc", wrappedContainer]) != nil,
      "ShellTransport isolates ssh-container commands inside Docker with zero backslashes"
    )

    let postEffect = CapabilityHost.effectiveHTTPActionEffect(
      method: "POST", host: "api.stripe.com", path: "/v1/charges", declared: .read
    )
    let everyStepStanding = ApprovalDoor.Standing(
      level: .everyStep, levelStands: true, present: true
    )
    let postDecision = SecretVault.decision(postEffect, everyStepStanding)
    let requiresApproval = (try? postDecision.decision()) != .auto
    try check(
      postEffect != .read && requiresApproval,
      "CapabilityHost approval gate blocks/asks on writes and payments under Every step"
    )

    let repeatedTemplates = ["Bearer {{secret:api-tok}}", "{\"token\":\"{{secret:api-tok}}\"}"]
    let uniqueIDs = Array(Set(repeatedTemplates.flatMap(SecretVault.placeholderIDs))).sorted()
    try check(uniqueIDs == ["api-tok"], "Duplicate secret placeholders deduplicate cleanly before Keychain read")

    // 13. PR #23 round-4 regression: config tools stay in cleanTools while external readers stay out
    let configTools = [
      "assistant_op", "device_connect_card", "device_add", "device_switch",
      "device_remove", "device_provider_register", "capability_detect", "capability_register",
    ]
    let externalTools = ["device_probe", "device_exec", "cap:stripe.charge"]
    let cleanOK = await MainActor.run {
      configTools.allSatisfy { RelayOrchestrator.cleanTools.contains($0) }
        && externalTools.allSatisfy { !RelayOrchestrator.cleanTools.contains($0) }
    }
    try check(cleanOK, "RelayOrchestrator.cleanTools keeps config tools clean and external readers fenced")

    // 14. PR #23 round-5 regression: explicit SSH port preserved alongside alias
    let aliasWithPortDevice = Device(
      id: "ssh-alias-port",
      name: "Prod Alias",
      providerID: "ssh-direct",
      transport: .shell,
      target: .shell(destination: "production", port: 2222, hostAlias: "production"),
      caps: [.shell]
    )
    let parsedAliasTarget = try ShellTransport.shared.sshTarget(for: aliasWithPortDevice)
    try check(
      parsedAliasTarget.destination == "production" && parsedAliasTarget.port == 2222,
      "ShellTransport preserves explicit port when connecting through an SSH alias"
    )

    return results
  }
}
