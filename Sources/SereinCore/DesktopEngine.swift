import CryptoKit
import Foundation

/// Target environment for unified DesktopEngine operations.
public enum DesktopTarget: String, Codable, Sendable, CaseIterable {
  case hostMac
  case macGuest
  case linuxVM
}

/// Origin of a normalized UI element in a DesktopSnapshot.
public enum DesktopNodeSource: String, Codable, Sendable {
  case ax
  case ocr
  case dom
}

/// Integer bounding rectangle in top-left window or screen coordinates.
public struct DesktopRect: Codable, Equatable, Sendable {
  public var x: Int
  public var y: Int
  public var width: Int
  public var height: Int

  public init(x: Int, y: Int, width: Int, height: Int) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
  }

  public var centerX: Double { Double(x) + Double(width) / 2.0 }
  public var centerY: Double { Double(y) + Double(height) / 2.0 }
  public var area: Int { max(0, width) * max(0, height) }

  /// Intersection-over-Union in [0, 1] for deduplicating overlapping AX and OCR boxes.
  public func iou(with other: DesktopRect) -> Double {
    let ix1 = max(x, other.x)
    let iy1 = max(y, other.y)
    let ix2 = min(x + width, other.x + other.width)
    let iy2 = min(y + height, other.y + other.height)
    let iw = max(0, ix2 - ix1)
    let ih = max(0, iy2 - iy1)
    let inter = iw * ih
    if inter <= 0 { return 0 }
    let union = area + other.area - inter
    return union > 0 ? Double(inter) / Double(union) : 0
  }
}

/// Unified, privacy-scrubbed UI element representation shared across host Mac, macOS VM, and Linux VM.
/// When `secure != nil`, `value` is always omitted.
public struct DesktopNode: Codable, Equatable, Sendable {
  public var ref: String
  public var role: String
  public var label: String
  public var value: String?
  public var frame: DesktopRect
  public var enabled: Bool
  public var secure: String?
  public var source: DesktopNodeSource
  public var anchorKey: String
  public var checked: Bool?
  public var selected: Bool?
  public var expanded: Bool?

  public init(
    ref: String,
    role: String,
    label: String,
    value: String? = nil,
    frame: DesktopRect,
    enabled: Bool = true,
    secure: String? = nil,
    source: DesktopNodeSource = .ax,
    anchorKey: String? = nil,
    checked: Bool? = nil,
    selected: Bool? = nil,
    expanded: Bool? = nil
  ) {
    self.ref = ref
    self.role = role
    self.label = label
    self.value = secure == nil ? value : nil
    self.frame = frame
    self.enabled = enabled
    self.secure = secure
    self.source = source
    self.anchorKey = anchorKey ?? Self.makeAnchorKey(role: role, label: label, index: 0)
    self.checked = checked
    self.selected = selected
    self.expanded = expanded
  }

  public static func normalize(_ text: String) -> String {
    text
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
      .lowercased()
  }

  public static func makeAnchorKey(role: String, label: String, index: Int) -> String {
    "\(normalize(role))|\(normalize(label))|\(index)"
  }

  public var dictionary: [String: Any] {
    var dict: [String: Any] = [
      "ref": ref,
      "role": role,
      "label": label,
      "frame": [frame.x, frame.y, frame.width, frame.height],
      "source": source.rawValue,
      "anchor": anchorKey,
    ]
    if let secure { dict["secure"] = secure }
    else if let value, !value.isEmpty { dict["value"] = value }
    if !enabled { dict["enabled"] = false }
    if let checked { dict["checked"] = checked }
    if let selected { dict["selected"] = selected }
    if let expanded { dict["expanded"] = expanded }
    return dict
  }
}

/// Complete observed window/desktop state with structural hash for fast diffing and JIT guards.
public struct DesktopSnapshot: Codable, Equatable, Sendable {
  public var target: DesktopTarget
  public var app: String
  public var window: String
  public var pid: Int32
  public var nodes: [DesktopNode]
  public var truncated: Bool
  public var timestamp: Date
  public var structuralHash: String

  public init(
    target: DesktopTarget,
    app: String,
    window: String,
    pid: Int32,
    nodes: [DesktopNode],
    truncated: Bool = false,
    timestamp: Date = Date()
  ) {
    self.target = target
    self.app = app
    self.window = window
    self.pid = pid
    self.nodes = nodes
    self.truncated = truncated
    self.timestamp = timestamp
    self.structuralHash = Self.computeHash(app: app, window: window, nodes: nodes)
  }

  public static func computeHash(app: String, window: String, nodes: [DesktopNode]) -> String {
    var hasher = SHA256()
    hasher.update(data: Data((app + "\n" + window + "\n").utf8))
    for node in nodes {
      let line = "\(node.anchorKey)|\(node.value ?? "")|\(node.enabled ? 1 : 0)|\(node.checked.map { $0 ? "1" : "0" } ?? "")|\(node.selected.map { $0 ? "1" : "0" } ?? "")|\(node.expanded.map { $0 ? "1" : "0" } ?? "")\n"
      hasher.update(data: Data(line.utf8))
    }
    return hasher.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
  }
}

/// Compact structural diff between two DesktopSnapshots.
public struct DesktopDiff: Codable, Equatable, Sendable {
  public struct Change: Codable, Equatable, Sendable {
    public var before: DesktopNode
    public var after: DesktopNode

    public init(before: DesktopNode, after: DesktopNode) {
      self.before = before
      self.after = after
    }
  }

  public var added: [DesktopNode]
  public var removed: [DesktopNode]
  public var changed: [Change]
  public var windowChanged: Bool

  public var isEmpty: Bool {
    !windowChanged && added.isEmpty && removed.isEmpty && changed.isEmpty
  }

  public var summary: String {
    if isEmpty { return "no change" }
    var parts: [String] = []
    if windowChanged { parts.append("window changed") }
    if !added.isEmpty { parts.append("+\(added.count) added") }
    if !removed.isEmpty { parts.append("-\(removed.count) removed") }
    if !changed.isEmpty { parts.append("~\(changed.count) updated") }
    return parts.joined(separator: ", ")
  }

  public static func compute(from before: DesktopSnapshot, to after: DesktopSnapshot) -> DesktopDiff {
    let windowChanged = before.window != after.window || before.app != after.app
    var beforeByAnchor: [String: DesktopNode] = [:]
    for node in before.nodes where beforeByAnchor[node.anchorKey] == nil {
      beforeByAnchor[node.anchorKey] = node
    }
    var afterByAnchor: [String: DesktopNode] = [:]
    for node in after.nodes where afterByAnchor[node.anchorKey] == nil {
      afterByAnchor[node.anchorKey] = node
    }

    var added: [DesktopNode] = []
    var removed: [DesktopNode] = []
    var changed: [Change] = []

    for node in after.nodes {
      if let prev = beforeByAnchor[node.anchorKey] {
        if prev.value != node.value || prev.enabled != node.enabled || prev.label != node.label
          || prev.checked != node.checked || prev.selected != node.selected || prev.expanded != node.expanded
        {
          changed.append(Change(before: prev, after: node))
        }
      } else {
        added.append(node)
      }
    }
    for node in before.nodes where afterByAnchor[node.anchorKey] == nil {
      removed.append(node)
    }
    return DesktopDiff(added: added, removed: removed, changed: changed, windowChanged: windowChanged)
  }
}

/// Structural pre/post-condition guard used by DesktopJIT and DesktopRepl.
public struct DesktopGuard: Codable, Equatable, Sendable {
  public var role: String?
  public var label: String?
  public var labelContains: String?
  public var anchorKey: String?
  public var windowContains: String?
  public var expectValueContains: String?
  public var expectNodeAppeared: String?
  public var expectNodeGone: String?
  public var expectWindowChanged: Bool?

  public init(
    role: String? = nil,
    label: String? = nil,
    labelContains: String? = nil,
    anchorKey: String? = nil,
    windowContains: String? = nil,
    expectValueContains: String? = nil,
    expectNodeAppeared: String? = nil,
    expectNodeGone: String? = nil,
    expectWindowChanged: Bool? = nil
  ) {
    self.role = role
    self.label = label
    self.labelContains = labelContains
    self.anchorKey = anchorKey
    self.windowContains = windowContains
    self.expectValueContains = expectValueContains
    self.expectNodeAppeared = expectNodeAppeared
    self.expectNodeGone = expectNodeGone
    self.expectWindowChanged = expectWindowChanged
  }

  public func matches(node: DesktopNode) -> Bool {
    if let anchorKey, !anchorKey.isEmpty, node.anchorKey == anchorKey {
      return true
    }
    if let role, !role.isEmpty {
      let nr = DesktopNode.normalize(node.role)
      let wr = DesktopNode.normalize(role)
      if nr != wr && !nr.contains(wr) { return false }
    }
    let nl = DesktopNode.normalize(node.label)
    if let label, !label.isEmpty {
      return nl == DesktopNode.normalize(label)
    }
    if let labelContains, !labelContains.isEmpty {
      return nl.contains(DesktopNode.normalize(labelContains))
    }
    return anchorKey == nil && role != nil
  }

  public func findBestMatch(in snapshot: DesktopSnapshot) -> DesktopNode? {
    if let windowContains, !windowContains.isEmpty,
       !DesktopNode.normalize(snapshot.window).contains(DesktopNode.normalize(windowContains))
    {
      return nil
    }
    if let anchorKey, !anchorKey.isEmpty,
       let exactAnchor = snapshot.nodes.first(where: { $0.anchorKey == anchorKey })
    {
      return exactAnchor
    }
    let roleNorm = role.map(DesktopNode.normalize)
    let labelNorm = label.map(DesktopNode.normalize)
    let containsNorm = labelContains.map(DesktopNode.normalize)

    let pool = snapshot.nodes.filter { node in
      guard let roleNorm, !roleNorm.isEmpty else { return true }
      let nr = DesktopNode.normalize(node.role)
      return nr == roleNorm || nr.contains(roleNorm)
    }
    if let labelNorm, !labelNorm.isEmpty {
      if let exact = pool.first(where: { DesktopNode.normalize($0.label) == labelNorm }) {
        return exact
      }
      if let loose = snapshot.nodes.first(where: { DesktopNode.normalize($0.label) == labelNorm }) {
        return loose
      }
    }
    if let containsNorm, !containsNorm.isEmpty {
      if let sub = pool.first(where: { DesktopNode.normalize($0.label).contains(containsNorm) }) {
        return sub
      }
    }
    return nil
  }

  public func verifyPostCondition(before: DesktopSnapshot, after: DesktopSnapshot, diff: DesktopDiff) -> Bool {
    if let expectWindowChanged, diff.windowChanged != expectWindowChanged {
      return false
    }
    if let expectNodeAppeared, !expectNodeAppeared.isEmpty {
      let needle = DesktopNode.normalize(expectNodeAppeared)
      let hit = after.nodes.contains { DesktopNode.normalize($0.label).contains(needle) }
      if !hit { return false }
    }
    if let expectNodeGone, !expectNodeGone.isEmpty {
      let needle = DesktopNode.normalize(expectNodeGone)
      let stillThere = after.nodes.contains { DesktopNode.normalize($0.label).contains(needle) }
      if stillThere { return false }
    }
    if let expectValueContains, !expectValueContains.isEmpty {
      let needle = DesktopNode.normalize(expectValueContains)
      let hasVal = after.nodes.contains { DesktopNode.normalize($0.value ?? "").contains(needle) }
      if !hasVal { return false }
    }
    return true
  }
}

/// Normalized action across Host Mac, Virtual Mac, and Linux VM.
public struct DesktopAction: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable {
    case click
    case type
    case key
    case scroll
    case confirm
    case select
    case menu
    case increment
    case decrement
    case run
  }

  public var kind: Kind
  public var ref: String?
  public var text: String?
  public var key: String?
  public var direction: String?
  public var x: Double?
  public var y: Double?
  public var background: Bool?

  public init(
    kind: Kind,
    ref: String? = nil,
    text: String? = nil,
    key: String? = nil,
    direction: String? = nil,
    x: Double? = nil,
    y: Double? = nil,
    background: Bool? = nil
  ) {
    self.kind = kind
    self.ref = ref
    self.text = text
    self.key = key
    self.direction = direction
    self.x = x
    self.y = y
    self.background = background
  }
}

/// Execution tier in the 4-Tier Computer-Use Cache Hierarchy.
public enum DesktopTier: String, Codable, Sendable {
  case l0Protocol = "L0_protocol"
  case l1Repl = "L1_repl"
  case l1Jit = "L1_jit"
  case l2VisionOCR = "L2_vision_ocr"
  case l2LocalMLX = "L2_local_mlx"
  case l3CloudCoW = "L3_cloud_cow"
}

/// Outcome returned by DesktopEngine.act.
public struct DesktopActOutcome: Sendable {
  public var result: [String: Any]
  public var tier: DesktopTier
  public var elapsedMs: Double

  public init(result: [String: Any], tier: DesktopTier, elapsedMs: Double) {
    self.result = result
    self.tier = tier
    self.elapsedMs = elapsedMs
  }
}

/// Unified DesktopEngine contract implemented by HostMac, MacGuest, and LinuxVM adapters.
@MainActor public protocol DesktopEngine: AnyObject {
  var target: DesktopTarget { get }
  func observe(app: String?, window: String?, includeOCR: Bool, includePicture: Bool, taskID: String) async throws -> DesktopSnapshot
  func act(_ action: DesktopAction, app: String, taskID: String) async throws -> DesktopActOutcome
}
