import SereinCore
import SwiftUI

/// Controls the inline in-chat `DeviceConnectCard` so cloud and SSH VM onboarding
/// always happens in chat rather than in Settings or modal sheets.
@MainActor final class DeviceConnectCenter: ObservableObject {
  static let shared = DeviceConnectCenter()

  enum Tab: String, CaseIterable, Hashable {
    case cloud = "Cloud VMs"
    case ownVM = "Your own VM"
  }

  @Published var openThreadID: String?
  @Published var tab: Tab = .cloud
  @Published var preselectedProviderID: String?
  @Published var descriptor: ProviderConnectDescriptor?
  /// Captured from the chat turn when opened by `device_connect_card`, so connecting
  /// automatically triggers the chat to continue (matching `SecretCard` / `ConnectChatCard`).
  @Published var continuationPrompt: String?

  func open(
    in threadID: String,
    tab: Tab = .cloud,
    providerID: String? = nil,
    descriptor: ProviderConnectDescriptor? = nil,
    continuationPrompt: String? = nil
  ) {
    self.tab = tab
    self.preselectedProviderID = providerID ?? descriptor?.providerID
    self.descriptor = descriptor
    self.continuationPrompt = continuationPrompt
    self.openThreadID = threadID
  }

  func close() {
    openThreadID = nil
    preselectedProviderID = nil
    descriptor = nil
    continuationPrompt = nil
  }
}

/// Lightweight slot mounted above the chat composer so `RelayPanelView` only re-renders
/// when `DeviceConnectCenter` opens or closes for its thread.
struct DeviceConnectCardSlot: View {
  let threadID: String
  @ObservedObject private var center = DeviceConnectCenter.shared
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    if center.openThreadID == threadID {
      DeviceConnectCard(threadID: threadID)
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
    }
  }
}

/// Inline in-chat Serein UI card for connecting cloud sandboxes (Agent37, E2B, Daytona,
/// Fly Sprites, exe.dev, Modal, Blaxel, etc.) or SSH / Tailscale VMs.
struct DeviceConnectCard: View {
  enum SSHMode: Hashable {
    case direct
    case isolatedContainer
  }

  let threadID: String

  @ObservedObject private var center = DeviceConnectCenter.shared
  @ObservedObject private var deviceHost = DeviceHost.shared
  @State private var selectedSpecID: String?
  @State private var apiKey = ""
  @State private var customName = ""
  @State private var configValues: [String: String] = [:]
  @State private var sshInput = ""
  @State private var sshMode: SSHMode = .direct
  @State private var busy = false
  @State private var connectedName: String?
  @State private var errorMessage: String?
  @Environment(\.palette) private var p
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var selectedSpec: SandboxSpec? {
    guard let id = selectedSpecID else { return nil }
    return deviceHost.allSpecs.first { $0.id == id }
  }

  private var parsedSSH: (destination: String, port: Int?, hostAlias: String?)? {
    Self.parseSSHInput(sshInput)
  }

  private var canConnect: Bool {
    switch center.tab {
    case .cloud:
      guard let spec = selectedSpec else { return false }
      let hasSavedKey = RestSandboxTransport.shared.hasKey(for: spec)
      return hasSavedKey || !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .ownVM:
      return parsedSSH != nil
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        InterfaceIcon(systemName: center.tab == .cloud ? "cloud" : "terminal", size: 13)
          .foregroundStyle(p.accent)
        Text("Connect a VM")
          .font(UIStyle.bodyStrong)
          .foregroundStyle(p.ink)
        Spacer()
        SereinSegmentedPicker(
          "Connection type",
          selection: $center.tab,
          options: [
            (DeviceConnectCenter.Tab.cloud, "Cloud VMs"),
            (DeviceConnectCenter.Tab.ownVM, "Your own VM"),
          ]
        )
        .frame(width: 210)
        Button {
          center.close()
        } label: {
          InterfaceIcon(systemName: "xmark", size: 11)
            .foregroundStyle(p.secondary)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("Close VM connection card")
      }

      if let descriptor = center.descriptor {
        dynamicDescriptorView(descriptor)
      } else if center.tab == .cloud {
        cloudTab
      } else {
        ownVMTab
      }

      if let connectedName {
        HStack(spacing: 6) {
          ThinkingLoader(settled: true, size: 13, color: p.success)
          Text("Connected \(connectedName)")
            .font(UIStyle.metaStrong)
            .foregroundStyle(p.success)
        }
      }

      if let errorMessage {
        Text(errorMessage)
          .font(UIStyle.meta)
          .foregroundStyle(p.danger)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(14)
    .background(p.card, in: RoundedRectangle(cornerRadius: AssistantMetrics.cardRadius, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: AssistantMetrics.cardRadius, style: .continuous)
        .strokeBorder(p.line, lineWidth: 1)
    )
    .padding(.horizontal, 12)
    .padding(.bottom, 8)
    .onAppear {
      if deviceHost.devices.isEmpty, let library = RelayController.shared?.relay.browser.library {
        deviceHost.attach(library: library, computerHost: ComputerHost.shared)
      }
      if let preset = center.preselectedProviderID {
        selectedSpecID = preset
      }
      if let desc = center.descriptor {
        for field in desc.configFields {
          if let def = field.defaultValue ?? field.options?.first {
            configValues[field.id] = def
          }
        }
      }
      Task { await deviceHost.refreshDiscovery() }
    }
    .onChange(of: center.preselectedProviderID) { _, next in
      if let next { selectedSpecID = next }
    }
  }

  // MARK: - Dynamic Researched Provider Mode

  @ViewBuilder
  private func dynamicDescriptorView(_ descriptor: ProviderConnectDescriptor) -> some View {
    let hosts = descriptor.draftSpec?.allowedHosts ?? descriptor.secretFields.flatMap(\.hosts)
    let hasKey: Bool = {
      if let spec = descriptor.draftSpec, RestSandboxTransport.shared.hasKey(for: spec) { return true }
      return CapabilityHost.shared.detectLocal(providerSlug: descriptor.providerID, hosts: hosts).hasKeychainSecret
    }()

    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Text(descriptor.name)
          .font(UIStyle.bodyStrong)
          .foregroundStyle(p.ink)
        if let docs = descriptor.docsURL, let host = URL(string: docs)?.host {
          UIBadge(text: host, tone: .neutral)
        }
        if let firstHost = hosts.first {
          UIBadge(text: "\(firstHost) only", tone: .success, dot: true)
        }
        Spacer()
        Button("All providers") {
          center.descriptor = nil
        }
        .buttonStyle(.plain)
        .font(UIStyle.micro)
        .foregroundStyle(p.secondary)
      }

      if !descriptor.secretFields.isEmpty || descriptor.draftSpec != nil {
        let primarySecret = descriptor.secretFields.first
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Text(primarySecret?.label ?? "\(descriptor.name) API Key")
              .font(UIStyle.meta)
              .foregroundStyle(p.secondary)
            Spacer()
            Text(hasKey ? "Saved in Keychain" : "Keychain only · never sent to model")
              .font(UIStyle.micro)
              .foregroundStyle(hasKey ? p.success : p.secondary)
          }
          SecureField(
            hasKey ? "Key saved in Keychain (leave blank to reuse)" : (primarySecret?.placeholder ?? "Paste API key"),
            text: $apiKey
          )
          .textFieldStyle(.serein)
        }
      }

      ForEach(descriptor.configFields, id: \.id) { field in
        VStack(alignment: .leading, spacing: 4) {
          Text(field.label)
            .font(UIStyle.meta)
            .foregroundStyle(p.secondary)
          if field.kind == .picker, let opts = field.options, !opts.isEmpty {
            let selectionBinding = Binding<String>(
              get: { configValues[field.id] ?? field.defaultValue ?? opts[0] },
              set: { configValues[field.id] = $0 }
            )
            SettingsPopUp(
              field.label,
              selection: selectionBinding,
              choices: opts.map { SettingsChoice(value: $0, label: $0) },
              showsTitle: false
            )
          } else {
            let textBinding = Binding<String>(
              get: { configValues[field.id] ?? field.defaultValue ?? "" },
              set: { configValues[field.id] = $0 }
            )
            TextField(field.placeholder ?? "", text: textBinding)
              .textFieldStyle(.serein)
          }
        }
      }

      HStack {
        if busy {
          ThinkingLoader(settled: false, size: 13, color: p.accent)
          Text("Probing \(descriptor.name)…")
            .font(UIStyle.meta)
            .foregroundStyle(p.secondary)
        }
        Spacer()
        Button {
          Task { await connectDynamicDescriptor(descriptor) }
        } label: {
          Text(busy ? "Verifying…" : "Connect & verify")
            .font(UIStyle.bodyStrong)
        }
        .buttonStyle(PillButton(kind: .solid, small: true))
        .disabled(busy || (descriptor.draftSpec != nil && !hasKey && apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
      }
    }
    .padding(10)
    .background(p.track.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
  }

  private func connectDynamicDescriptor(_ descriptor: ProviderConnectDescriptor) async {
    errorMessage = nil
    connectedName = nil
    busy = true
    defer { busy = false }
    do {
      if var spec = descriptor.draftSpec {
        spec.configFields = descriptor.configFields.isEmpty ? spec.configFields : descriptor.configFields
        if !configValues.isEmpty {
          spec.defaultFields = configValues
        }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = try await deviceHost.saveCustomSpec(
          spec,
          apiKey: trimmedKey.isEmpty ? nil : trimmedKey,
          probeBeforeSave: true
        )
        let capsule = deviceHost.setActiveDevice(device.id, for: threadID)
        if let capsule {
          try? await deviceHost.applyContextCapsule(capsule)
        }
        connectedName = device.name
        let resume = center.continuationPrompt
        try? await Task.sleep(nanoseconds: 700_000_000)
        if !Task.isCancelled {
          center.close()
          continueChatIfNeeded(device: device, continuationPrompt: resume)
        }
      } else if let sshHint = descriptor.sshHint, !sshHint.isEmpty {
        sshInput = sshHint
        center.descriptor = nil
        center.tab = .ownVM
      } else {
        throw SereinError.invalid("Descriptor for \(descriptor.name) needs a draftSpec or sshHint.")
      }
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  // MARK: - Tab 1: Cloud VMs

  @ViewBuilder
  private var cloudTab: some View {
    let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
    LazyVGrid(columns: columns, spacing: 8) {
      ForEach(deviceHost.allSpecs) { spec in
        let isSelected = selectedSpecID == spec.id
        let hasKey = RestSandboxTransport.shared.hasKey(for: spec)
        let isRegistered = deviceHost.devices.contains { $0.providerID == spec.id }
        SereinChoiceCard(selected: isSelected) {
          withAnimation(reduceMotion ? nil : AffectMotion.fade) {
            errorMessage = nil
            connectedName = nil
            if selectedSpecID == spec.id {
              selectedSpecID = nil
            } else {
              selectedSpecID = spec.id
              apiKey = ""
              customName = ""
            }
          }
        } content: {
          HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
              Text(spec.name)
                .font(UIStyle.bodyStrong)
                .foregroundStyle(p.ink)
                .lineLimit(1)
              Text(spec.allowedHosts.first ?? "HTTPS")
                .font(UIStyle.micro)
                .foregroundStyle(p.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            if isRegistered {
              Circle().fill(p.success).frame(width: 6, height: 6)
            } else if hasKey {
              Text("Key")
                .font(UIStyle.micro)
                .foregroundStyle(p.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .overlay(Capsule().strokeBorder(p.line))
            }
          }
        }
      }
    }

    if let spec = selectedSpec {
      let hasKey = RestSandboxTransport.shared.hasKey(for: spec)
      VStack(alignment: .leading, spacing: 8) {
        SecureField(
          hasKey ? "Key saved in Keychain (optional new key)" : "Paste \(spec.name) API key",
          text: $apiKey
        )
        .textFieldStyle(.serein)
        .accessibilityLabel("\(spec.name) API key")

        HStack(spacing: 8) {
          TextField("Custom name (optional)", text: $customName)
            .textFieldStyle(.serein)
            .accessibilityLabel("Custom device name")
          Button {
            Task { await connectCloud(spec) }
          } label: {
            HStack(spacing: 6) {
              if busy {
                ThinkingLoader(settled: false, size: 12, color: .white)
              }
              Text(busy ? "Testing…" : "Connect & test")
            }
          }
          .buttonStyle(PrimaryButtonStyle())
          .disabled(!canConnect || busy)
        }

        Text("Keychain only · never enters chat")
          .font(UIStyle.micro)
          .foregroundStyle(p.faint)
      }
      .padding(10)
      .background(p.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(p.line))
    }

    Text("Using another cloud VM? Tell Serein its name or docs in chat.")
      .font(UIStyle.micro)
      .foregroundStyle(p.faint)
  }

  // MARK: - Tab 2: Your own VM

  @ViewBuilder
  private var ownVMTab: some View {
    VStack(alignment: .leading, spacing: 10) {
      TextField("user@host or pasted ssh command", text: $sshInput)
        .textFieldStyle(.serein)
        .accessibilityLabel("SSH destination or command")

      if !deviceHost.sshAliases.isEmpty {
        chipRow(title: "~/.ssh/config", items: deviceHost.sshAliases) { alias in
          sshInput = alias
          errorMessage = nil
        } label: { alias in
          Text(alias)
            .font(UIStyle.monoMeta)
            .foregroundStyle(p.ink)
        }
      }

      if !deviceHost.tailscalePeers.isEmpty {
        chipRow(title: "Tailscale", items: deviceHost.tailscalePeers) { peer in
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

      HStack(spacing: 8) {
        SereinChoiceCard(selected: sshMode == .direct) {
          sshMode = .direct
        } content: {
          VStack(alignment: .leading, spacing: 2) {
            Text("Control directly")
              .font(UIStyle.bodyStrong)
              .foregroundStyle(p.ink)
            Text("Machine OS and shell over SSH.")
              .font(UIStyle.micro)
              .foregroundStyle(p.secondary)
          }
        }
        SereinChoiceCard(selected: sshMode == .isolatedContainer) {
          sshMode = .isolatedContainer
        } content: {
          VStack(alignment: .leading, spacing: 2) {
            Text("Isolated container")
              .font(UIStyle.bodyStrong)
              .foregroundStyle(p.ink)
            Text("Linux container via Docker.")
              .font(UIStyle.micro)
              .foregroundStyle(p.secondary)
          }
        }
      }

      HStack {
        Text("Uses your SSH setup. Host key verified on first connect.")
          .font(UIStyle.micro)
          .foregroundStyle(p.faint)
        Spacer()
        Button {
          Task { await connectSSH() }
        } label: {
          HStack(spacing: 6) {
            if busy {
              ThinkingLoader(settled: false, size: 12, color: .white)
            }
            Text(busy ? "Probing…" : "Connect")
          }
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(!canConnect || busy)
      }
    }
  }

  private func chipRow<Item: Hashable, Label: View>(
    title: String,
    items: [Item],
    onTap: @escaping (Item) -> Void,
    @ViewBuilder label: @escaping (Item) -> Label
  ) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title)
        .font(UIStyle.micro)
        .foregroundStyle(p.faint)
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          ForEach(items, id: \.self) { item in
            Button {
              onTap(item)
            } label: {
              label(item)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(p.track, in: Capsule())
                .overlay(Capsule().strokeBorder(p.line, lineWidth: UIStyle.hairline))
            }
            .buttonStyle(.pressable)
          }
        }
      }
    }
  }

  // MARK: - Actions

  private func connectCloud(_ spec: SandboxSpec) async {
    errorMessage = nil
    connectedName = nil
    busy = true
    defer { busy = false }

    do {
      let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
      var updatedSpec = spec
      let trimmedName = customName.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmedName.isEmpty {
        updatedSpec.name = trimmedName
      }
      let device = try await deviceHost.saveCustomSpec(
        updatedSpec,
        apiKey: trimmedKey.isEmpty ? nil : trimmedKey,
        probeBeforeSave: true
      )
      let capsule = deviceHost.setActiveDevice(device.id, for: threadID)
      if let capsule {
        try? await deviceHost.applyContextCapsule(capsule)
      }
      connectedName = device.name
      let resume = center.continuationPrompt
      try? await Task.sleep(nanoseconds: 700_000_000)
      if !Task.isCancelled {
        center.close()
        continueChatIfNeeded(device: device, continuationPrompt: resume)
      }
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  private func connectSSH() async {
    errorMessage = nil
    connectedName = nil
    guard let parsed = parsedSSH else {
      errorMessage = "Enter a valid user@host, SSH alias, or ssh command."
      return
    }
    guard let library = RelayController.shared?.relay.browser.library else {
      errorMessage = "Serein Library is not attached."
      return
    }
    busy = true
    defer { busy = false }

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
      let probe = try await deviceHost.probeDevice(device.id)
      guard probe.ok else {
        let rollback = DeviceRegistry.load(from: library.root)
        rollback.remove(id: device.id)
        try? rollback.save(to: library.root)
        deviceHost.attach(library: library, computerHost: ComputerHost.shared)
        throw SereinError.invalid(probe.detail)
      }
      let capsule = deviceHost.setActiveDevice(device.id, for: threadID)
      if let capsule {
        try? await deviceHost.applyContextCapsule(capsule)
      }
      connectedName = device.name
      let resume = center.continuationPrompt
      try? await Task.sleep(nanoseconds: 700_000_000)
      if !Task.isCancelled {
        center.close()
        continueChatIfNeeded(device: device, continuationPrompt: resume)
      }
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  // MARK: - Helpers

  /// Continues the chat turn automatically once a card opened from chat finishes connecting,
  /// matching `SecretCard` and `ConnectChatCard` so the user never has to type "continue".
  private func continueChatIfNeeded(device: Device, continuationPrompt: String?) {
    guard let continuationPrompt, let relay = RelayOrchestrator.shared else { return }
    let trimmed = continuationPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    let followUp = trimmed.isEmpty
      ? "Connected \(device.name) (\(device.id)). Continue."
      : "Connected \(device.name) (\(device.id)). Continue: \(trimmed)"
    relay.ask(followUp)
  }

  static func parseSSHInput(_ raw: String) -> (destination: String, port: Int?, hostAlias: String?)? {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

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
