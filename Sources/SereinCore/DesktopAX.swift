#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Persistent per-PID `AXObserver` event bus for zero-overhead UI mutation tracking.
/// Subscribes once per PID (eliminating per-action `AXObserverCreate` Mach IPCs) and
/// automatically evicts entries on app termination or 60s of inactivity.
@MainActor public final class AXWatchBus {
  public static let shared = AXWatchBus()

  private struct Waiter {
    let id: UUID
    let sinceSeq: UInt64
    let continuation: CheckedContinuation<(changed: Bool, seq: UInt64, event: String?), Never>
    var timer: DispatchSourceTimer?
  }

  private final class Entry: @unchecked Sendable {
    let pid: pid_t
    let observer: AXObserver
    let source: CFRunLoopSource
    let appElement: AXUIElement
    let notifications: [String]
    var mutationSeq: UInt64 = 0
    var lastEvent: String?
    var waiters: [Waiter] = []
    var idleTimer: DispatchSourceTimer?
    var retainedRef: UnsafeMutableRawPointer?

    init(
      pid: pid_t,
      observer: AXObserver,
      source: CFRunLoopSource,
      appElement: AXUIElement,
      notifications: [String]
    ) {
      self.pid = pid
      self.observer = observer
      self.source = source
      self.appElement = appElement
      self.notifications = notifications
    }
  }

  private static let watchedNotifications: [String] = [
    kAXWindowCreatedNotification as String,
    "AXSheetCreated",
    kAXTitleChangedNotification as String,
    kAXValueChangedNotification as String,
    kAXFocusedUIElementChangedNotification as String,
    kAXUIElementDestroyedNotification as String,
    kAXLayoutChangedNotification as String,
    kAXSelectedChildrenChangedNotification as String,
    "AXHelpTagCreated",
  ]

  private static let idleTimeoutSeconds: Int = 60

  private var entries: [pid_t: Entry] = [:]
  private var terminateObserver: NSObjectProtocol?

  private init() {
    terminateObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
      let pid = app.processIdentifier
      Task { @MainActor [weak self] in
        self?.evict(pid: pid)
      }
    }
  }

  public func ensureSubscribed(pid: pid_t) {
    guard pid > 0 else { return }
    if let existing = entries[pid] {
      resetIdleTimer(for: existing)
      return
    }
    var obs: AXObserver?
    let refconBox = Box(bus: self, pid: pid)
    let ptr = Unmanaged.passRetained(refconBox).toOpaque()
    let err = AXObserverCreate(pid, { _, _, notif, refcon in
      guard let refcon else { return }
      let box = Unmanaged<Box>.fromOpaque(refcon).takeUnretainedValue()
      let eventName = notif as String
      if Thread.isMainThread {
        MainActor.assumeIsolated {
          box.bus?.handleNotification(pid: box.pid, event: eventName)
        }
      } else {
        Task { @MainActor in
          box.bus?.handleNotification(pid: box.pid, event: eventName)
        }
      }
    }, &obs)
    guard err == .success, let observer = obs else {
      Unmanaged<Box>.fromOpaque(ptr).release()
      return
    }
    let appElem = AXUIElementCreateApplication(pid)
    for notif in Self.watchedNotifications {
      AXObserverAddNotification(observer, appElem, notif as CFString, ptr)
    }
    let source = AXObserverGetRunLoopSource(observer)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    let entry = Entry(
      pid: pid,
      observer: observer,
      source: source,
      appElement: appElem,
      notifications: Self.watchedNotifications
    )
    entry.retainedRef = ptr
    entries[pid] = entry
    resetIdleTimer(for: entry)
  }

  public func seq(for pid: pid_t) -> UInt64 {
    guard let entry = entries[pid] else { return 0 }
    resetIdleTimer(for: entry)
    return entry.mutationSeq
  }

  public func lastEvent(for pid: pid_t) -> String? {
    entries[pid]?.lastEvent
  }

  /// Records a synthetic mutation (used by deterministic tests or internal state resets).
  public func recordMutation(pid: pid_t, event: String = "Synthetic") {
    ensureSubscribed(pid: pid)
    handleNotification(pid: pid, event: event)
  }

  public func waitForChange(
    pid: pid_t,
    sinceSeq: UInt64? = nil,
    timeoutMs: Int = 120
  ) async -> (changed: Bool, seq: UInt64, event: String?) {
    ensureSubscribed(pid: pid)
    let clampedMs = max(10, min(timeoutMs, 10_000))
    guard let entry = entries[pid] else {
      try? await Task.sleep(nanoseconds: UInt64(min(clampedMs, 40)) * 1_000_000)
      return (false, 0, nil)
    }
    resetIdleTimer(for: entry)
    let targetSeq = sinceSeq ?? entry.mutationSeq
    if entry.mutationSeq > targetSeq {
      return (true, entry.mutationSeq, entry.lastEvent)
    }
    let waiterID = UUID()
    return await withCheckedContinuation { continuation in
      let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
      timer.schedule(deadline: .now() + .milliseconds(clampedMs))
      timer.setEventHandler { [weak self] in
        MainActor.assumeIsolated {
          self?.timeoutWaiter(pid: pid, waiterID: waiterID)
        }
      }
      entry.waiters.append(Waiter(id: waiterID, sinceSeq: targetSeq, continuation: continuation, timer: timer))
      timer.resume()
    }
  }

  public func evict(pid: pid_t) {
    guard let entry = entries.removeValue(forKey: pid) else { return }
    entry.idleTimer?.cancel()
    entry.idleTimer = nil
    let waiters = entry.waiters
    entry.waiters.removeAll()
    for w in waiters {
      w.timer?.cancel()
      w.continuation.resume(returning: (false, entry.mutationSeq, entry.lastEvent))
    }
    for notif in entry.notifications {
      AXObserverRemoveNotification(entry.observer, entry.appElement, notif as CFString)
    }
    CFRunLoopRemoveSource(CFRunLoopGetMain(), entry.source, .commonModes)
    CFRunLoopSourceInvalidate(entry.source)
    if let ref = entry.retainedRef {
      entry.retainedRef = nil
      Unmanaged<Box>.fromOpaque(ref).release()
    }
  }

  public var subscribedPIDCount: Int { entries.count }

  private func handleNotification(pid: pid_t, event: String) {
    guard let entry = entries[pid] else { return }
    entry.mutationSeq &+= 1
    entry.lastEvent = event
    resetIdleTimer(for: entry)
    let currentSeq = entry.mutationSeq
    var remaining: [Waiter] = []
    for w in entry.waiters {
      if currentSeq > w.sinceSeq {
        w.timer?.cancel()
        w.continuation.resume(returning: (true, currentSeq, event))
      } else {
        remaining.append(w)
      }
    }
    entry.waiters = remaining
  }

  private func timeoutWaiter(pid: pid_t, waiterID: UUID) {
    guard let entry = entries[pid],
          let idx = entry.waiters.firstIndex(where: { $0.id == waiterID })
    else { return }
    let w = entry.waiters.remove(at: idx)
    w.timer?.cancel()
    let changed = entry.mutationSeq > w.sinceSeq
    w.continuation.resume(returning: (changed, entry.mutationSeq, entry.lastEvent))
  }

  private func resetIdleTimer(for entry: Entry) {
    entry.idleTimer?.cancel()
    let pid = entry.pid
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
    timer.schedule(deadline: .now() + .seconds(Self.idleTimeoutSeconds))
    timer.setEventHandler { [weak self] in
      MainActor.assumeIsolated {
        self?.evict(pid: pid)
      }
    }
    entry.idleTimer = timer
    timer.resume()
  }

  private final class Box: @unchecked Sendable {
    weak var bus: AXWatchBus?
    let pid: pid_t
    init(bus: AXWatchBus, pid: pid_t) {
      self.bus = bus
      self.pid = pid
    }
  }
}

/// Shared macOS Accessibility tree walker, attribute helpers, and AXObserver event-driven settle
/// used by both host-Mac control (`MacControl`) and the macOS guest bridge (`MacGuest`).
public enum DesktopAX {
  public static let maxElements = 450
  public static let maxDepth = 26

  public static let interactive: Set<String> = [
    "AXButton", "AXTextField", "AXTextArea", "AXSecureTextField", "AXCheckBox", "AXRadioButton",
    "AXPopUpButton", "AXMenuButton", "AXComboBox", "AXLink", "AXMenuItem", "AXSlider",
    "AXIncrementor", "AXTab", "AXDisclosureTriangle", "AXStaticText", "AXSearchField", "AXCell",
    "AXRow", "AXTable", "AXOutline",
  ]

  public static let inputRolesForLabelPairing: Set<String> = [
    "TextField", "TextArea", "SecureTextField", "ComboBox", "SearchField",
    "PopUpButton", "CheckBox", "RadioButton", "Slider",
  ]

  /// Enables web/DOM accessibility trees in Chromium, Electron, and WebKit apps.
  public static func enableWebAccessibility(pid: pid_t) {
    let root = AXUIElementCreateApplication(pid)
    AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
  }

  public static func value(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
    var out: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &out) == .success else { return nil }
    return out
  }

  /// Fetches multiple Accessibility attributes in a single Mach IPC call.
  /// Missing or unsupported attributes are omitted from the returned dictionary.
  public static func values(_ element: AXUIElement, _ attributes: [String]) -> [String: AnyObject] {
    guard !attributes.isEmpty else { return [:] }
    var rawValues: CFArray?
    let err = AXUIElementCopyMultipleAttributeValues(
      element,
      attributes as CFArray,
      AXCopyMultipleAttributeOptions(rawValue: 0),
      &rawValues
    )
    if err == .notImplemented {
      var fallback: [String: AnyObject] = [:]
      for attr in attributes {
        if let v = value(element, attr) { fallback[attr] = v }
      }
      return fallback
    }
    guard err == .success, let array = rawValues as? [AnyObject] else { return [:] }
    var out: [String: AnyObject] = [:]
    out.reserveCapacity(attributes.count)
    let axValueTypeID = AXValueGetTypeID()
    for (idx, attr) in attributes.enumerated() where idx < array.count {
      let item = array[idx]
      if CFGetTypeID(item) == axValueTypeID {
        let axVal = unsafeBitCast(item, to: AXValue.self)
        if AXValueGetType(axVal) == .axError { continue }
      }
      out[attr] = item
    }
    return out
  }

  public static func string(_ element: AXUIElement, _ attribute: String) -> String? {
    value(element, attribute) as? String
  }

  public static func role(_ element: AXUIElement) -> String? {
    string(element, kAXRoleAttribute)
  }

  public static func isSecure(_ element: AXUIElement) -> Bool {
    let attrs = values(element, [kAXRoleAttribute, kAXSubroleAttribute])
    return isSecure(from: attrs, role: (attrs[kAXRoleAttribute] as? String) ?? "")
  }

  public static func label(_ element: AXUIElement) -> String {
    let attrs = values(element, labelAttributes)
    return label(from: attrs, role: (attrs[kAXRoleAttribute] as? String) ?? "")
  }

  public static func frame(_ element: AXUIElement) -> CGRect? {
    frame(from: values(element, [kAXPositionAttribute, kAXSizeAttribute]))
  }

  private static let labelAttributes: [String] = [
    kAXTitleAttribute,
    kAXDescriptionAttribute,
    kAXPlaceholderValueAttribute,
    kAXHelpAttribute,
    kAXRoleAttribute,
    kAXValueAttribute,
  ]

  private static let inspectAttributes: [String] = [
    kAXRoleAttribute,
    kAXSubroleAttribute,
    kAXTitleAttribute,
    kAXDescriptionAttribute,
    kAXPlaceholderValueAttribute,
    kAXHelpAttribute,
    kAXValueAttribute,
  ]

  /// Reads role, label, non-secure value, and secure status in a single Mach IPC call.
  public static func inspect(_ element: AXUIElement) -> (role: String?, label: String, value: String?, isSecure: Bool) {
    let attrs = values(element, inspectAttributes)
    let rawRole = attrs[kAXRoleAttribute] as? String
    let roleStr = rawRole ?? ""
    let secure = isSecure(from: attrs, role: roleStr)
    let text = label(from: attrs, role: roleStr)
    let val: String?
    if secure {
      val = nil
    } else if let str = attrs[kAXValueAttribute] as? String {
      val = str
    } else if let num = attrs[kAXValueAttribute] as? NSNumber {
      val = num.stringValue
    } else {
      val = nil
    }
    return (rawRole, text, val, secure)
  }

  private static let walkLeafAttributes: [String] = [
    kAXRoleAttribute,
    kAXPositionAttribute,
    kAXSizeAttribute,
    kAXTitleAttribute,
    kAXDescriptionAttribute,
    kAXPlaceholderValueAttribute,
    kAXHelpAttribute,
    kAXValueAttribute,
    kAXSubroleAttribute,
    kAXEnabledAttribute,
    kAXTitleUIElementAttribute,
    kAXSelectedAttribute,
    kAXExpandedAttribute,
  ]

  private static let walkAllAttributes: [String] = walkLeafAttributes + [kAXChildrenAttribute]
  private static let walkRootAttributes: [String] = walkAllAttributes + ["AXSheets"]

  /// Roles for which `AXExpanded = false` carries real collapsed-state meaning.
  /// WebKit/Chromium report `AXExpanded = false` on almost every link, button, and static text.
  public static let expandableRoles: Set<String> = [
    "AXDisclosureTriangle", "AXDisclosureButton", "AXOutlineRow",
    "AXComboBox", "AXPopUpButton", "AXMenuButton", "AXTreeItem",
  ]

  public static func filteredExpanded(rawRole: String, rawValue: Bool?) -> Bool? {
    guard let rawValue else { return nil }
    return (rawValue || expandableRoles.contains(rawRole)) ? rawValue : nil
  }

  static func isSecure(from attrs: [String: AnyObject], role: String) -> Bool {
    role == "AXSecureTextField" || (attrs[kAXSubroleAttribute] as? String) == "AXSecureTextField"
  }

  static func label(from attrs: [String: AnyObject], role: String) -> String {
    let candidates: [String?] = [
      attrs[kAXTitleAttribute] as? String,
      attrs[kAXDescriptionAttribute] as? String,
      attrs[kAXPlaceholderValueAttribute] as? String,
      attrs[kAXHelpAttribute] as? String,
      role == "AXStaticText" ? (attrs[kAXValueAttribute] as? String) : nil,
    ]
    return String((candidates.compactMap { $0 }.first { !$0.isEmpty } ?? "").prefix(120))
  }

  static func frame(from attrs: [String: AnyObject]) -> CGRect? {
    guard let posRaw = attrs[kAXPositionAttribute],
          let sizeRaw = attrs[kAXSizeAttribute],
          CFGetTypeID(posRaw) == AXValueGetTypeID(),
          CFGetTypeID(sizeRaw) == AXValueGetTypeID()
    else { return nil }
    let posVal = unsafeBitCast(posRaw, to: AXValue.self)
    let sizeVal = unsafeBitCast(sizeRaw, to: AXValue.self)
    var point = CGPoint.zero
    var box = CGSize.zero
    guard AXValueGetValue(posVal, .cgPoint, &point),
          AXValueGetValue(sizeVal, .cgSize, &box)
    else { return nil }
    return CGRect(origin: point, size: box)
  }

  public static func frontWindow(_ root: AXUIElement) -> AXUIElement? {
    if let focused = value(root, kAXFocusedWindowAttribute) { return (focused as! AXUIElement) }
    if let main = value(root, kAXMainWindowAttribute) { return (main as! AXUIElement) }
    return (value(root, kAXWindowsAttribute) as? [AXUIElement])?.first
  }

  public static func actions(_ element: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
    return (names as? [String]) ?? []
  }

  public static func settable(_ element: AXUIElement, _ attribute: String) -> Bool {
    var flag: DarwinBoolean = false
    return AXUIElementIsAttributeSettable(element, attribute as CFString, &flag) == .success && flag.boolValue
  }

  public struct WalkOutput {
    public var nodes: [DesktopNode]
    public var table: [String: AXUIElement]
    public var truncated: Bool
  }

  /// Walks `window` into normalized `DesktopNode`s + live `AXUIElement` ref table
  /// using a single batched Mach IPC call per visited node, with `AXTitleUIElement` + spatial
  /// same-row label pairing and optional `appRoot` walking for open `AXMenu` / `AXHelpTag` windows.
  public static func walk(
    _ window: AXUIElement,
    refPrefix: String = "m",
    maxElements: Int = maxElements,
    maxDepth: Int = maxDepth,
    appRoot: AXUIElement? = nil,
    secureClassifier: ((AXUIElement, String, String) -> String?)? = nil
  ) -> WalkOutput {
    var nodes: [DesktopNode] = []
    var table: [String: AXUIElement] = [:]
    var truncated = false
    var anchorCounts: [String: Int] = [:]

    func step(_ element: AXUIElement, depth: Int) {
      guard nodes.count < maxElements else {
        truncated = true
        return
      }
      guard depth <= maxDepth else { return }
      let attrsToFetch: [String]
      if depth == 0 {
        attrsToFetch = walkRootAttributes
      } else if depth < maxDepth {
        attrsToFetch = walkAllAttributes
      } else {
        attrsToFetch = walkLeafAttributes
      }
      let details = values(element, attrsToFetch)
      let rawRole = (details[kAXRoleAttribute] as? String) ?? ""
      if interactive.contains(rawRole) {
        if let rect = frame(from: details), rect.width > 0, rect.height > 0 {
          var text = label(from: details, role: rawRole)
          if text.isEmpty, let titleElem = details[kAXTitleUIElementAttribute] {
            let resolved = label(titleElem as! AXUIElement)
            if !resolved.isEmpty { text = resolved }
          }
          if rawRole != "AXStaticText" || !text.isEmpty {
            let ref = "\(refPrefix)\(nodes.count + 1)"
            let shortRole = rawRole.hasPrefix("AX") ? String(rawRole.dropFirst(2)) : rawRole
            let elementSecure = isSecure(from: details, role: rawRole)
            let effectiveRole = elementSecure ? "AXSecureTextField" : rawRole
            let secureTag: String? = secureClassifier?(element, effectiveRole, text)
              ?? (elementSecure ? "password" : nil)
            let baseKey = "\(DesktopNode.normalize(shortRole))|\(DesktopNode.normalize(text))"
            let idx = anchorCounts[baseKey, default: 0]
            anchorCounts[baseKey] = idx + 1
            let anchorKey = DesktopNode.makeAnchorKey(role: shortRole, label: text, index: idx)

            var val: String?
            if secureTag == nil && !elementSecure {
              if rawRole == "AXStaticText" {
                if let rawVal = details[kAXValueAttribute] as? String, !rawVal.isEmpty, rawVal != text {
                  val = String(rawVal.prefix(120))
                }
              } else if let rawVal = details[kAXValueAttribute] as? String, !rawVal.isEmpty {
                val = String(rawVal.prefix(120))
              } else if let numVal = details[kAXValueAttribute] as? NSNumber {
                val = numVal.stringValue
              }
            }
            let enabled = (details[kAXEnabledAttribute] as? Bool) ?? true
            let checked: Bool? = (rawRole == "AXCheckBox" || rawRole == "AXRadioButton")
              ? ((details[kAXValueAttribute] as? NSNumber)?.boolValue)
              : nil
            let selected = details[kAXSelectedAttribute] as? Bool
            let expanded = Self.filteredExpanded(rawRole: rawRole, rawValue: details[kAXExpandedAttribute] as? Bool)
            let node = DesktopNode(
              ref: ref,
              role: shortRole,
              label: text,
              value: val,
              frame: DesktopRect(
                x: Int(rect.minX), y: Int(rect.minY),
                width: Int(rect.width), height: Int(rect.height)),
              enabled: enabled,
              secure: secureTag,
              source: .ax,
              anchorKey: anchorKey,
              checked: checked,
              selected: selected,
              expanded: expanded
            )
            table[ref] = element
            nodes.append(node)
          }
        }
      }
      guard depth < maxDepth else { return }
      let children = (details[kAXChildrenAttribute] as? [AXUIElement]) ?? []
      for child in children {
        step(child, depth: depth + 1)
        if truncated { return }
      }
      if depth == 0, let sheets = details["AXSheets"] as? [AXUIElement] {
        for sheet in sheets where !children.contains(where: { CFEqual($0, sheet) }) {
          step(sheet, depth: depth + 1)
          if truncated { return }
        }
      }
    }

    step(window, depth: 0)
    if !truncated, let appRoot {
      let rootChildren = (value(appRoot, kAXChildrenAttribute) as? [AXUIElement]) ?? []
      let rootWindows = (value(appRoot, kAXWindowsAttribute) as? [AXUIElement]) ?? []
      for elem in rootChildren + rootWindows {
        if CFEqual(elem, window) { continue }
        let r = role(elem) ?? ""
        let sr = string(elem, kAXSubroleAttribute) ?? ""
        if r == "AXMenu" || r == "AXHelpTag" || sr == "AXHelpTag" {
          step(elem, depth: 1)
          if truncated { break }
        }
      }
    }
    pairSpatialLabels(nodes: &nodes)
    return WalkOutput(nodes: nodes, table: table, truncated: truncated)
  }

  /// Pairs unlabeled input nodes with the nearest `StaticText` label immediately to their left on the same row.
  public static func pairSpatialLabels(nodes: inout [DesktopNode]) {
    let textNodes = nodes.filter { $0.role == "StaticText" && !$0.label.isEmpty }
    guard !textNodes.isEmpty else { return }
    var usedAnchorCounts: [String: Int] = [:]
    for node in nodes where !node.label.isEmpty {
      let base = "\(DesktopNode.normalize(node.role))|\(DesktopNode.normalize(node.label))"
      usedAnchorCounts[base, default: 0] += 1
    }
    for idx in nodes.indices {
      let node = nodes[idx]
      guard node.label.isEmpty, inputRolesForLabelPairing.contains(node.role) else { continue }
      let nodeMidY = node.frame.centerY
      let tolY = max(12.0, Double(node.frame.height) * 0.6)
      var bestText: DesktopNode?
      var bestDist = Double.greatestFiniteMagnitude
      for txt in textNodes {
        let txtMaxX = Double(txt.frame.x + txt.frame.width)
        let dy = abs(txt.frame.centerY - nodeMidY)
        let dx = Double(node.frame.x) - txtMaxX
        if dy <= tolY, txtMaxX <= Double(node.frame.x) + 8.0, dx <= 220.0 {
          let dist = max(0.0, dx) + dy * 2.0
          if dist < bestDist {
            bestDist = dist
            bestText = txt
          }
        }
      }
      if let bestText {
        let pairedLabel = bestText.label.hasSuffix(":")
          ? String(bestText.label.dropLast()).trimmingCharacters(in: .whitespaces)
          : bestText.label
        nodes[idx].label = pairedLabel
        let base = "\(DesktopNode.normalize(node.role))|\(DesktopNode.normalize(pairedLabel))"
        let count = usedAnchorCounts[base, default: 0]
        usedAnchorCounts[base] = count + 1
        nodes[idx].anchorKey = DesktopNode.makeAnchorKey(role: node.role, label: pairedLabel, index: count)
      }
    }
  }

  /// Compact `+ / ~ / -` structural diff lines between two node arrays.
  public static func compactDiff(previous: [DesktopNode], current: [DesktopNode]) -> [String] {
    let prevByAnchor = Dictionary(previous.map { ($0.anchorKey, $0) }, uniquingKeysWith: { first, _ in first })
    let currByAnchor = Dictionary(current.map { ($0.anchorKey, $0) }, uniquingKeysWith: { first, _ in first })
    var diffLines: [String] = []
    for node in current {
      if let old = prevByAnchor[node.anchorKey] {
        if old.label != node.label || old.value != node.value || old.enabled != node.enabled
          || old.secure != node.secure || old.checked != node.checked
          || old.selected != node.selected || old.expanded != node.expanded
        {
          diffLines.append("~ \(compactLine(node))")
        }
      } else {
        diffLines.append("+ \(compactLine(node))")
      }
    }
    for old in previous where currByAnchor[old.anchorKey] == nil {
      diffLines.append("- \(compactLine(old))")
    }
    return diffLines
  }

  /// 1-line-per-control compact ARIA representation, with optional `+ / - / ~` structural diff
  /// against a prior snapshot's nodes.
  public static func compactTree(nodes: [DesktopNode], previous: [DesktopNode]? = nil) -> String {
    var lines: [String] = []
    lines.reserveCapacity(nodes.count + 8)
    for node in nodes {
      lines.append(compactLine(node))
    }
    if let previous {
      let diffLines = compactDiff(previous: previous, current: nodes)
      if !diffLines.isEmpty {
        lines.append("--- diff ---")
        lines.append(contentsOf: diffLines)
      }
    }
    return lines.joined(separator: "\n")
  }

  public static func compactLine(_ node: DesktopNode) -> String {
    var line = "[\(node.ref)] \(node.role) \"\(node.label)\""
    if let sec = node.secure {
      line += " [\(sec)]"
    } else if let val = node.value, !val.isEmpty, val != node.label {
      line += " =\(val)"
    }
    if let checked = node.checked {
      line += checked ? " (checked)" : " (unchecked)"
    }
    if node.selected == true {
      line += " (selected)"
    }
    if let expanded = node.expanded {
      line += expanded ? " (expanded)" : " (collapsed)"
    }
    if !node.enabled {
      line += " (disabled)"
    }
    return line
  }

  /// Event-driven UI settle backed by the persistent `AXWatchBus`.
  @MainActor public static func waitForSettle(pid: pid_t, timeoutMs: Int = 120, sinceSeq: UInt64? = nil) async -> Bool {
    let since = sinceSeq ?? AXWatchBus.shared.seq(for: pid)
    return await AXWatchBus.shared.waitForChange(pid: pid, sinceSeq: since, timeoutMs: timeoutMs).changed
  }
}
#endif
