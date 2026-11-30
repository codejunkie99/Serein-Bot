import SereinCore
import SwiftUI

/// Two-tab sheet for adding a Ready-made local/cloud compute device or connecting Your own VM over SSH.
struct AddDeviceSheet: View {
  enum Tab: Hashable {
    case readyMade
    case ownVM
  }

  enum SSHMode: Hashable {
    case direct
    case isolatedContainer
  }

  private struct LocalPreset: Identifiable {
    let id: String
    let name: String
    let subtitle: String
    let icon: String
    let place: ComputerPlace
    let caps: Set<DeviceCap>
  }

  private static let localPresets: [LocalPreset] = [
    LocalPreset(
      id: "local-builtIn",
      name: "Built-in Linux",
      subtitle: "Debian VM via Apple Virtualization · Free",
      icon: "serein.mark",
      place: .builtIn,
      caps: [.shell, .desktop, .browser, .checkpoint]
    ),
    LocalPreset(
      id: "local-docker",
      name: "Docker",
      subtitle: "Hardened local container · Needs Docker",
      icon: "shippingbox",
      place: .docker,
      caps: [.shell, .desktop, .browser, .checkpoint]
    ),
    LocalPreset(
      id: "local-macOS",
      name: "Virtual Mac",
      subtitle: "macOS guest VM · Stays between tasks",
      icon: "desktopcomputer",
      place: .macOS,
      caps: [.shell, .desktop, .browser]
    ),
  ]

  var threadID: String? = nil
  let done: () -> Void

  @ObservedObject private var deviceHost = DeviceHost.shared
  @State private var tab: Tab = .readyMade
  @State private var selectedSpec: SandboxSpec?
  @State private var apiKey = ""
  @State private var sshInput = ""
  @State private var sshMode: SSHMode = .direct
  @State private var busy = false
  @State private var errorMessage: String?
  @Environment(\.palette) private var p

  private var parsedSSH: (destination: String, port: Int?, hostAlias: String?)? {
    Self.parseSSHInput(sshInput)
  }

  private var canConnect: Bool {
    switch tab {
    case .readyMade:
      guard let spec = selectedSpec else { return false }
      let hasSavedKey = RestSandboxTransport.shared.hasKey(for: spec)
      return hasSavedKey || !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .ownVM:
      return parsedSSH != nil
    }
  }

  var body: some View {
    SereinSheet(title: "Add computer or VM") {
      Button("Cancel") { done() }
        .keyboardShortcut(.cancelAction)
      Spacer()
      if tab == .ownVM || selectedSpec != nil {
        Button(busy ? "Connecting…" : "Connect") {
          Task { await connectSelected() }
        }
        .buttonStyle(PrimaryButtonStyle())
        .keyboardShortcut(.defaultAction)
        .disabled(!canConnect || busy)
      }
    } content: {
      SereinSegmentedPicker(
        "Add computer or VM",
        selection: $tab,
        options: [
          (Tab.readyMade, "Ready-made"),
          (Tab.ownVM, "Your own VM"),
        ]
      )

      if tab == .readyMade {
        readyMadeTab
      } else {
        ownVMTab
      }

      if let errorMessage {
        Text(errorMessage)
          .font(UIStyle.meta)
          .foregroundStyle(p.danger)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(width: 520, height: 540)
    .onAppear {
      if deviceHost.devices.isEmpty, let library = RelayController.shared?.relay.browser.library {
        deviceHost.attach(library: library, computerHost: ComputerHost.shared)
      }
      Task { await deviceHost.refreshDiscovery() }
    }
  }

  // MARK: - Tab 1: Ready-made

  @ViewBuilder
  private var readyMadeTab: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("On this Mac")
        .font(UIStyle.meta)
        .foregroundStyle(p.secondary)
      ForEach(Self.localPresets) { preset in
        let existing = deviceHost.devices.first { $0.legacyPlace == preset.place || $0.id == preset.id }
        let isCurrent = threadID.flatMap { deviceHost.activeDevice(for: $0)?.id } == existing?.id && existing != nil
        SereinChoiceCard(selected: isCurrent) {
          addLocalPreset(preset)
        } content: {
          HStack(spacing: 10) {
            InterfaceIcon(systemName: preset.icon, size: 16)
              .foregroundStyle(p.accent)
              .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
              Text(preset.name)
                .font(UIStyle.body)
                .foregroundStyle(p.ink)
              Text(preset.subtitle)
                .role(.meta)
            }
            Spacer()
            if existing != nil {
              Text(isCurrent ? "Active" : "Added")
                .font(UIStyle.micro)
                .foregroundStyle(isCurrent ? p.accent : p.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .overlay(Capsule().strokeBorder(isCurrent ? p.accent : p.line))
            }
          }
        }
      }
    }

    VStack(alignment: .leading, spacing: 8) {
      Text("Cloud sandboxes & providers")
        .font(UIStyle.meta)
        .foregroundStyle(p.secondary)
      ForEach(deviceHost.allSpecs) { spec in
        let isSelected = selectedSpec?.id == spec.id
        let hasKey = RestSandboxTransport.shared.hasKey(for: spec)
        let isRegistered = deviceHost.devices.contains { $0.providerID == spec.id }
        VStack(alignment: .leading, spacing: 8) {
          SereinChoiceCard(selected: isSelected) {
            errorMessage = nil
            if isRegistered && hasKey {
              activateExistingSpec(spec)
            } else {
              selectedSpec = isSelected ? nil : spec
              apiKey = ""
            }
          } content: {
            HStack(spacing: 10) {
              InterfaceIcon(systemName: "cloud", size: 15)
                .foregroundStyle(p.secondary)
                .frame(width: 22)
              VStack(alignment: .leading, spacing: 2) {
                Text(spec.name)
                  .font(UIStyle.body)
                  .foregroundStyle(p.ink)
                Text(spec.notes ?? spec.allowedHosts.first ?? "Cloud sandbox")
                  .role(.meta)
                  .lineLimit(2)
              }
              Spacer()
              if isRegistered {
                Text("Connected")
                  .font(UIStyle.micro)
                  .foregroundStyle(p.success)
                  .padding(.horizontal, 8)
                  .padding(.vertical, 2)
                  .overlay(Capsule().strokeBorder(p.line))
              } else if hasKey {
                Text("Key saved")
                  .font(UIStyle.micro)
                  .foregroundStyle(p.secondary)
                  .padding(.horizontal, 8)
                  .padding(.vertical, 2)
                  .overlay(Capsule().strokeBorder(p.line))
              }
            }
          }

          if isSelected {
            HStack(spacing: 8) {
              SecureField(hasKey ? "Key saved in Keychain (optional new key)" : "Paste \(spec.name) API key", text: $apiKey)
                .textFieldStyle(.serein)
                .accessibilityLabel("\(spec.name) API key")
            }
            .padding(.leading, 4)
          }
        }
      }
    }
  }

  // MARK: - Tab 2: Your own VM

  @ViewBuilder
  private var ownVMTab: some View {
    VStack(alignment: .leading, spacing: 10) {
      TextField("user@host or pasted ssh command", text: $sshInput)
        .textFieldStyle(.serein)
        .accessibilityLabel("SSH destination or command")

      if !deviceHost.sshAliases.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          Text("~/.ssh/config aliases")
            .font(UIStyle.micro)
            .foregroundStyle(p.faint)
          FlowChipRow(items: deviceHost.sshAliases) { alias in
            sshInput = alias
            errorMessage = nil
          } label: { alias in
            Text(alias)
              .font(UIStyle.monoMeta)
              .foregroundStyle(p.ink)
          }
        }
      }

      if !deviceHost.tailscalePeers.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          Text("Tailscale peers")
            .font(UIStyle.micro)
            .foregroundStyle(p.faint)
          FlowChipRow(items: deviceHost.tailscalePeers) { peer in
            sshInput = peer.preferredHost
            errorMessage = nil
          } label: { peer in
            HStack(spacing: 5) {
              Circle()
                .fill(peer.online ? p.success : p.faint)
                .frame(width: 5, height: 5)
              Text(peer.hostName.isEmpty ? peer.preferredHost : peer.hostName)
                .font(UIStyle.monoMeta)
                .foregroundStyle(p.ink)
            }
          }
        }
      }

      VStack(alignment: .leading, spacing: 8) {
        SereinChoiceCard(selected: sshMode == .direct) {
          sshMode = .direct
        } content: {
          VStack(alignment: .leading, spacing: 2) {
            Text("Control directly")
              .font(UIStyle.body)
              .foregroundStyle(p.ink)
            Text("Uses the machine's OS and shell over SSH.")
              .role(.meta)
          }
        }
        SereinChoiceCard(selected: sshMode == .isolatedContainer) {
          sshMode = .isolatedContainer
        } content: {
          VStack(alignment: .leading, spacing: 2) {
            Text("Isolated container")
              .font(UIStyle.body)
              .foregroundStyle(p.ink)
            Text("Runs a Linux container over SSH. Needs Docker on host.")
              .role(.meta)
          }
        }
      }

      Text("Uses your SSH setup. Host key verified on first connect.")
        .role(.meta)
    }
  }

  // MARK: - Actions

  private func addLocalPreset(_ preset: LocalPreset) {
    errorMessage = nil
    guard let library = RelayController.shared?.relay.browser.library else {
      errorMessage = "Serein Library is not attached."
      return
    }
    let existing = deviceHost.devices.first { $0.legacyPlace == preset.place || $0.id == preset.id }
    let device = existing ?? Device(
      id: preset.id,
      name: preset.name,
      providerID: preset.place.rawValue,
      transport: .local,
      target: .local(place: preset.place, assistantID: nil),
      caps: preset.caps,
      legacyPlace: preset.place,
      probeVerified: true
    )
    if existing == nil {
      let registry = DeviceRegistry.load(from: library.root)
      registry.upsert(device)
      try? registry.save(to: library.root)
      deviceHost.attach(library: library, computerHost: ComputerHost.shared)
    }
    if let threadID {
      let capsule = deviceHost.setActiveDevice(device.id, for: threadID)
      if let capsule {
        Task { try? await deviceHost.applyContextCapsule(capsule) }
      }
    }
    Task { try? await deviceHost.probeDevice(device.id) }
    done()
  }

  private func activateExistingSpec(_ spec: SandboxSpec) {
    if let device = deviceHost.devices.first(where: { $0.providerID == spec.id }), let threadID {
      let capsule = deviceHost.setActiveDevice(device.id, for: threadID)
      if let capsule {
        Task { try? await deviceHost.applyContextCapsule(capsule) }
      }
    }
    done()
  }

  private func connectSelected() async {
    errorMessage = nil
    busy = true
    defer { busy = false }

    switch tab {
    case .readyMade:
      guard let spec = selectedSpec else { return }
      do {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = try await deviceHost.saveCustomSpec(
          spec,
          apiKey: trimmedKey.isEmpty ? nil : trimmedKey,
          probeBeforeSave: true
        )
        if let threadID {
          let capsule = deviceHost.setActiveDevice(device.id, for: threadID)
          if let capsule {
            try? await deviceHost.applyContextCapsule(capsule)
          }
        }
        done()
      } catch {
        errorMessage = error.localizedDescription
      }

    case .ownVM:
      guard let parsed = parsedSSH else {
        errorMessage = "Enter a valid user@host, SSH alias, or ssh command."
        return
      }
      guard let library = RelayController.shared?.relay.browser.library else {
        errorMessage = "Serein Library is not attached."
        return
      }
      let slug = Self.slugify(parsed.destination)
      let device = Device(
        id: "ssh-\(slug)",
        name: parsed.hostAlias ?? parsed.destination,
        providerID: sshMode == .isolatedContainer ? "ssh-container" : "ssh-direct",
        transport: .shell,
        target: .shell(destination: parsed.destination, port: parsed.port, hostAlias: parsed.hostAlias),
        caps: [.shell]
      )
      let registry = DeviceRegistry.load(from: library.root)
      registry.upsert(device)
      do {
        try registry.save(to: library.root)
        deviceHost.attach(library: library, computerHost: ComputerHost.shared)
        _ = try await deviceHost.probeDevice(device.id)
        if let threadID {
          let capsule = deviceHost.setActiveDevice(device.id, for: threadID)
          if let capsule {
            try? await deviceHost.applyContextCapsule(capsule)
          }
        }
        done()
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }

  // MARK: - Helpers

  static func parseSSHInput(_ raw: String) -> (destination: String, port: Int?, hostAlias: String?)? {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    // Strip leading "ssh " and common single/value flags if user pasted an ssh command.
    var port: Int?
    if trimmed.hasPrefix("ssh ") {
      let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
      var idx = 1
      var candidate: String?
      let valueFlags: Set<String> = ["-p", "-i", "-l", "-o", "-J", "-F", "-b", "-c", "-D", "-L", "-R", "-W"]
      while idx < parts.count {
        let token = parts[idx]
        if token == "-p", idx + 1 < parts.count {
          port = Int(parts[idx + 1])
          idx += 2
          continue
        }
        if valueFlags.contains(token), idx + 1 < parts.count {
          idx += 2
          continue
        }
        if token.hasPrefix("-") {
          idx += 1
          continue
        }
        candidate = token
        break
      }
      guard let candidate else { return nil }
      trimmed = candidate
    }

    if let sshTarget = SSHTarget.parse(trimmed) {
      return (sshTarget.text, port, sshTarget.text.contains("@") ? nil : sshTarget.text)
    }

    // Also allow host:port or plain hostname/IP if SSHTarget rejects anything valid.
    let colonParts = trimmed.split(separator: ":", maxSplits: 1).map(String.init)
    if colonParts.count == 2, let parsedPort = Int(colonParts[1]), !colonParts[0].isEmpty {
      return (colonParts[0], port ?? parsedPort, nil)
    }
    return nil
  }

  private static func slugify(_ value: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
    let lowered = value.lowercased().map { ch -> Character in
      let scalars = String(ch).unicodeScalars
      return scalars.allSatisfy { allowed.contains($0) } ? ch : "-"
    }
    let collapsed = String(lowered).replacingOccurrences(of: "--+", with: "-", options: .regularExpression)
    return collapsed.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
  }
}

/// Wrapping chip row for SSH aliases and Tailscale peers.
private struct FlowChipRow<Item: Hashable, Label: View>: View {
  let items: [Item]
  let onTap: (Item) -> Void
  @ViewBuilder let label: (Item) -> Label
  @Environment(\.palette) private var p

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 6) {
        ForEach(items, id: \.self) { item in
          Button {
            onTap(item)
          } label: {
            label(item)
              .padding(.horizontal, 10)
              .padding(.vertical, 5)
              .background(p.track, in: Capsule())
              .overlay(Capsule().strokeBorder(p.line, lineWidth: UIStyle.hairline))
          }
          .buttonStyle(.pressable)
        }
      }
    }
  }
}
