import SereinCore
import SwiftUI

/// Quiet Device chip mounted next to Model in the composer bar.
/// Shows the active device for the current thread with a live status dot, and opens an
/// anchored Serein menu listing all registered devices, context carry-over, and "+ Add computer or VM…".
struct DeviceChip: View {
  var threadID: String
  var compact: Bool = false

  @ObservedObject private var deviceHost = DeviceHost.shared
  @AppStorage("serein.device.carryContext") private var carryContext = true
  @State private var showingAddDevice = false
  @State private var hovered = false
  @Environment(\.palette) private var p

  private var activeDevice: Device? {
    deviceHost.activeDevice(for: threadID)
  }

  private var activeStatus: DeviceRuntimeState {
    guard let activeDevice else { return DeviceRuntimeState(status: .disconnected) }
    return deviceHost.status(for: activeDevice.id)
  }

  private var chipTitle: String {
    activeDevice?.name ?? "Built-in VM"
  }

  var body: some View {
    SereinMenuButton("Device", help: "Compute device: \(chipTitle)", width: 268, leading: true) {
      SereinMenuItem.header("Devices")
      if deviceHost.devices.isEmpty {
        SereinMenuItem.note("No devices registered")
      } else {
        for device in deviceHost.devices {
          let state = deviceHost.status(for: device.id)
          let selected = device.id == activeDevice?.id
          SereinMenuItem(
            kind: .action,
            title: device.name,
            icon: Self.icon(for: device.transport),
            detail: Self.statusLabel(state.status),
            checked: selected
          ) {
            selectDevice(device)
          }
        }
      }
      SereinMenuItem.divider
      SereinMenuItem.action(
        "Carry workspace context on switch",
        icon: "arrow.triangle.2.circlepath",
        checked: carryContext
      ) {
        carryContext.toggle()
      }
      SereinMenuItem.divider
      SereinMenuItem.action("+ Add computer or VM…", icon: "plus") {
        showingAddDevice = true
      }
    } label: {
      HStack(spacing: 6) {
        Circle()
          .fill(Self.statusColor(activeStatus.status, palette: p))
          .frame(width: 6, height: 6)
        if !compact {
          Text(chipTitle)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 140)
        }
        InterfaceIcon(systemName: "chevron.down", size: 9)
      }
      .font(UIStyle.font(12))
      .foregroundStyle(hovered ? KeelPicker.text(p.isDark) : p.secondary)
      .padding(.horizontal, 10)
      .frame(height: KeelPicker.pillHeight)
      .fixedSize()
      .background(
        hovered ? KeelPicker.ink(p.isDark, 0.06) : .clear,
        in: RoundedRectangle(cornerRadius: 8)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.pressable)
    .onHover { hovered = $0 }
    .accessibilityLabel("Device")
    .accessibilityValue("\(chipTitle), \(Self.statusLabel(activeStatus.status))")
    .onAppear {
      if deviceHost.devices.isEmpty, let library = RelayController.shared?.relay.browser.library {
        deviceHost.attach(library: library, computerHost: ComputerHost.shared)
      }
    }
    .sheet(isPresented: $showingAddDevice) {
      AddDeviceSheet(threadID: threadID) {
        showingAddDevice = false
      }
      .environment(\.palette, p)
    }
  }

  private func selectDevice(_ device: Device) {
    let capsule = deviceHost.setActiveDevice(device.id, for: threadID, carryContext: carryContext)
    if let capsule {
      Task {
        try? await deviceHost.applyContextCapsule(capsule)
      }
    }
  }

  static func icon(for transport: DeviceTransportKind) -> String {
    switch transport {
    case .local: return "laptopcomputer"
    case .shell: return "terminal"
    case .restSpec: return "cloud"
    case .mcp: return "puzzlepiece.extension"
    case .sandboxedAdapter: return "shippingbox"
    }
  }

  static func statusLabel(_ status: DeviceStatus) -> String {
    switch status {
    case .ready: return "Ready"
    case .connecting: return "Connecting"
    case .paused: return "Paused"
    case .error: return "Error"
    case .unavailable: return "Unavailable"
    case .disconnected: return "Offline"
    }
  }

  static func statusColor(_ status: DeviceStatus, palette p: Palette) -> Color {
    switch status {
    case .ready: return p.success
    case .connecting: return p.accent
    case .paused: return p.warning
    case .error: return p.danger
    case .unavailable, .disconnected: return p.faint
    }
  }
}
