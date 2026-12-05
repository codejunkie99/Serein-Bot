import AppKit
import QuartzCore
import SereinCore

/// Click-through, non-activating floating panel for Serein's independent agent cursor.
/// Never becomes key or main, never steals focus, and sits at `.floating` (above layer-0 app windows).
@MainActor final class NonActivatingCursorPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  init(contentRect: NSRect) {
    super.init(
      contentRect: contentRect,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    isFloatingPanel = true
    level = .floating
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    ignoresMouseEvents = true
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
  }
}

/// Renders a Codex-style rounded indigo pointer with soft shadow, white halo,
/// click press-down micro-interaction, dual concentric ripples, and frosted pill badge.
@MainActor final class AgentCursorView: NSView {
  static let hotspotOffset = CGPoint(x: 24, y: 24)
  static let panelSize = CGSize(width: 260, height: 64)

  var pillText: String = "Serein" {
    didSet { needsDisplay = true }
  }

  var pulseProgress: CGFloat = 1.0 {
    didSet { needsDisplay = true }
  }

  var clickPressScale: CGFloat = 1.0 {
    didSet { needsDisplay = true }
  }

  override var isFlipped: Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    let tip = Self.hotspotOffset

    // 1. Dual concentric ripple rings anchored at the hotspot tip.
    if pulseProgress < 1.0 {
      for (delay, maxR, baseAlpha) in [(0.0, CGFloat(22.0), CGFloat(0.65)), (0.16, CGFloat(18.0), CGFloat(0.45))] {
        let local = max(0, min(1, (pulseProgress - delay) / (1.0 - delay)))
        guard local > 0 && local < 1 else { continue }
        let eased = SereinAgentCursor.cubicEaseOut(local)
        let radius = 4.0 + eased * maxR
        let alpha = (1.0 - eased) * baseAlpha
        let ringRect = NSRect(x: tip.x - radius, y: tip.y - radius, width: radius * 2, height: radius * 2)
        let ring = NSBezierPath(ovalIn: ringRect)
        ring.lineWidth = 1.75 * (1.0 - eased * 0.4)
        NSColor(calibratedRed: 0.388, green: 0.400, blue: 0.945, alpha: alpha).setStroke()
        ring.stroke()
      }
    }

    // 2. Rounded Codex-style pointer arrow with soft shadow, white halo, and indigo gradient.
    NSGraphicsContext.saveGraphicsState()
    if clickPressScale < 0.999 {
      let tx = tip.x
      let ty = tip.y
      let xform = NSAffineTransform()
      xform.translateX(by: tx, yBy: ty)
      xform.scale(by: clickPressScale)
      xform.translateX(by: -tx, yBy: -ty)
      xform.concat()
    }

    let arrow = NSBezierPath()
    arrow.move(to: CGPoint(x: tip.x, y: tip.y + 0.8))
    arrow.curve(
      to: CGPoint(x: tip.x + 1.4, y: tip.y + 18.2),
      controlPoint1: CGPoint(x: tip.x + 0.2, y: tip.y + 6.5),
      controlPoint2: CGPoint(x: tip.x + 0.6, y: tip.y + 15.0)
    )
    arrow.curve(
      to: CGPoint(x: tip.x + 6.4, y: tip.y + 15.0),
      controlPoint1: CGPoint(x: tip.x + 2.1, y: tip.y + 19.8),
      controlPoint2: CGPoint(x: tip.x + 4.4, y: tip.y + 17.0)
    )
    arrow.line(to: CGPoint(x: tip.x + 9.4, y: tip.y + 21.2))
    arrow.curve(
      to: CGPoint(x: tip.x + 12.8, y: tip.y + 19.6),
      controlPoint1: CGPoint(x: tip.x + 10.2, y: tip.y + 22.4),
      controlPoint2: CGPoint(x: tip.x + 13.4, y: tip.y + 21.0)
    )
    arrow.line(to: CGPoint(x: tip.x + 9.8, y: tip.y + 13.4))
    arrow.curve(
      to: CGPoint(x: tip.x + 15.6, y: tip.y + 12.2),
      controlPoint1: CGPoint(x: tip.x + 12.8, y: tip.y + 13.2),
      controlPoint2: CGPoint(x: tip.x + 16.8, y: tip.y + 13.0)
    )
    arrow.curve(
      to: CGPoint(x: tip.x + 1.0, y: tip.y + 0.3),
      controlPoint1: CGPoint(x: tip.x + 13.8, y: tip.y + 9.8),
      controlPoint2: CGPoint(x: tip.x + 5.2, y: tip.y + 3.0)
    )
    arrow.curve(
      to: CGPoint(x: tip.x, y: tip.y + 0.8),
      controlPoint1: CGPoint(x: tip.x + 0.3, y: tip.y - 0.1),
      controlPoint2: CGPoint(x: tip.x, y: tip.y + 0.2)
    )
    arrow.close()

    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
    shadow.shadowBlurRadius = 5.0
    shadow.shadowOffset = NSSize(width: 0, height: -2.0)

    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    NSColor.white.withAlphaComponent(0.98).setStroke()
    arrow.lineWidth = 3.2
    arrow.lineJoinStyle = .round
    arrow.lineCapStyle = .round
    arrow.stroke()
    NSGraphicsContext.restoreGraphicsState()

    if let gradient = NSGradient(
      starting: NSColor(calibratedRed: 0.388, green: 0.400, blue: 0.945, alpha: 1.0),
      ending: NSColor(calibratedRed: 0.310, green: 0.275, blue: 0.898, alpha: 1.0)
    ) {
      gradient.draw(in: arrow, angle: 125)
    } else {
      NSColor(calibratedRed: 0.388, green: 0.400, blue: 0.945, alpha: 1.0).setFill()
      arrow.fill()
    }
    NSGraphicsContext.restoreGraphicsState()

    // 3. Codex-style frosted indigo-obsidian pill badge beside the arrow.
    let label = pillText
    let font = NSFont.systemFont(ofSize: 11, weight: .medium)
    let attrs: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: NSColor(calibratedRed: 0.96, green: 0.97, blue: 1.0, alpha: 0.98),
    ]
    let textSize = (label as NSString).size(withAttributes: attrs)
    let dotSpace: CGFloat = 12
    let pillW = min(214, ceil(textSize.width) + 18 + dotSpace)
    let pillH: CGFloat = 22
    let pillRect = NSRect(x: tip.x + 16, y: tip.y + 18, width: pillW, height: pillH)
    let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 11, yRadius: 11)

    NSGraphicsContext.saveGraphicsState()
    let pillShadow = NSShadow()
    pillShadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    pillShadow.shadowBlurRadius = 6.0
    pillShadow.shadowOffset = NSSize(width: 0, height: -2.0)
    pillShadow.set()
    NSColor(calibratedRed: 0.118, green: 0.106, blue: 0.294, alpha: 0.92).setFill()
    pillPath.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSColor(calibratedRed: 0.506, green: 0.549, blue: 0.973, alpha: 0.45).setStroke()
    pillPath.lineWidth = 1.0
    pillPath.stroke()

    let dotRect = NSRect(x: pillRect.minX + 8, y: pillRect.midY - 2.5, width: 5, height: 5)
    NSColor(calibratedRed: 0.506, green: 0.549, blue: 0.973, alpha: 1.0).setFill()
    NSBezierPath(ovalIn: dotRect).fill()

    let textRect = NSRect(
      x: pillRect.minX + 8 + dotSpace,
      y: pillRect.minY + (pillH - textSize.height) / 2.0 - 0.5,
      width: pillW - 16 - dotSpace,
      height: textSize.height
    )
    (label as NSString).draw(in: textRect, withAttributes: attrs)
  }
}

/// Independent, non-disturbing visual cursor for Serein's computer-use engine.
/// Glides smoothly at 120Hz along curved Bezier paths and never moves the user's hardware pointer.
@MainActor final class SereinAgentCursor {
  static let shared = SereinAgentCursor()

  private var panel: NonActivatingCursorPanel?
  private var cursorView: AgentCursorView?
  private var displayTimer: Timer?
  private var hideTask: Task<Void, Never>?

  private var currentOrigin: CGPoint = .zero
  private var startOrigin: CGPoint = .zero
  private var targetOrigin: CGPoint = .zero
  private var moveStartTime: CFTimeInterval = 0
  private var moveDuration: CFTimeInterval = 0
  private var isMoving = false

  private var pulseStartTime: CFTimeInterval = 0
  private var isPulsing = false
  private var pendingPulseOnArrive = false

  private var alphaStart: CGFloat = 0
  private var alphaTarget: CGFloat = 1
  private var alphaStartTime: CFTimeInterval = 0
  private var alphaDuration: CFTimeInterval = 0
  private var isFadingAlpha = false
  private var hideOnFadeComplete = false

  private(set) var renderedFrames: Int = 0

  private init() {}

  /// Converts top-left AX global coordinates into AppKit bottom-left global coordinates.
  nonisolated static func appKitPoint(fromAXPoint axPoint: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
    CGPoint(x: axPoint.x, y: primaryScreenHeight - axPoint.y)
  }

  /// Cubic ease-out matching `AffectMotion.main` deceleration.
  nonisolated static func cubicEaseOut(_ t: CGFloat) -> CGFloat {
    let c = max(0, min(1, t))
    let inv = 1.0 - c
    return 1.0 - inv * inv * inv
  }

  /// Distance-scaled glide duration (180ms short hops -> 440ms cross-screen glides).
  nonisolated static func glideDuration(distance: CGFloat) -> Double {
    min(0.44, max(0.18, 0.16 + Double(distance) / 2800.0))
  }

  /// Quadratic Bezier curve with a subtle perpendicular arc for organic human-like glides.
  nonisolated static func curvedPoint(from: CGPoint, to: CGPoint, progress: CGFloat) -> CGPoint {
    let t = max(0, min(1, progress))
    let dx = to.x - from.x
    let dy = to.y - from.y
    let dist = hypot(dx, dy)
    if dist < 24.0 || t <= 0 || t >= 1 {
      return CGPoint(x: from.x + dx * t, y: from.y + dy * t)
    }
    let bow = min(22.0, dist * 0.055)
    let nx = -dy / dist
    let ny = dx / dist
    let ctrl = CGPoint(x: (from.x + to.x) * 0.5 + nx * bow, y: (from.y + to.y) * 0.5 + ny * bow)
    let omt = 1.0 - t
    return CGPoint(
      x: omt * omt * from.x + 2 * omt * t * ctrl.x + t * t * to.x,
      y: omt * omt * from.y + 2 * omt * t * ctrl.y + t * t * to.y
    )
  }

  /// Displays and glides Serein's own cursor to `axPoint` with a Codex-style arrival ripple and action pill.
  func showAction(atAXPoint axPoint: CGPoint, kind: String, label: String, bypassCLIBlock: Bool = false) {
    guard let app = NSApp, app.activationPolicy() != .prohibited else { return }
    if !bypassCLIBlock {
      let args = ProcessInfo.processInfo.arguments
      if args.contains("--bench-computer-use") || args.contains("--verify-formal") || args.contains("--verify-assistant-core") {
        return
      }
    }

    let primaryH = NSScreen.screens.first?.frame.height ?? 1440
    let targetAppKit = Self.appKitPoint(fromAXPoint: axPoint, primaryScreenHeight: primaryH)
    let size = AgentCursorView.panelSize
    let hotspot = AgentCursorView.hotspotOffset
    let destOrigin = CGPoint(
      x: targetAppKit.x - hotspot.x,
      y: targetAppKit.y - (size.height - hotspot.y)
    )

    let panel: NonActivatingCursorPanel
    let view: AgentCursorView
    if let existingPanel = self.panel, let existingView = self.cursorView {
      panel = existingPanel
      view = existingView
    } else {
      let createdPanel = NonActivatingCursorPanel(contentRect: NSRect(origin: destOrigin, size: size))
      let createdView = AgentCursorView(frame: NSRect(origin: .zero, size: size))
      createdPanel.contentView = createdView
      createdPanel.alphaValue = 0
      self.panel = createdPanel
      self.cursorView = createdView
      self.currentOrigin = destOrigin
      panel = createdPanel
      view = createdView
    }

    let verb: String
    switch kind {
    case "click", "confirm": verb = "Click"
    case "type": verb = "Fill"
    case "select_option", "select": verb = "Select"
    case "scroll": verb = "Scroll"
    case "key": verb = "Key"
    case "hover": verb = "Hover"
    default: verb = kind.capitalized
    }
    let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawPill = cleanLabel.isEmpty ? "Serein · \(verb)" : "Serein · \(verb) \(cleanLabel)"
    view.pillText = rawPill.count > 28 ? String(rawPill.prefix(27)) + "…" : rawPill

    let now = CACurrentMediaTime()
    let wasVisible = panel.isVisible && panel.alphaValue > 0.05
    if !wasVisible {
      currentOrigin = destOrigin
      panel.setFrameOrigin(destOrigin)
      panel.orderFrontRegardless()
      startAlphaFade(from: panel.alphaValue, to: 1.0, duration: 0.14, hideWhenDone: false, now: now)
      triggerPulse(now: now)
      isMoving = false
      pendingPulseOnArrive = false
    } else {
      panel.orderFrontRegardless()
      if alphaTarget < 0.5 {
        startAlphaFade(from: panel.alphaValue, to: 1.0, duration: 0.12, hideWhenDone: false, now: now)
      }
      startOrigin = currentOrigin
      targetOrigin = destOrigin
      let dist = hypot(destOrigin.x - currentOrigin.x, destOrigin.y - currentOrigin.y)
      let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
      moveStartTime = now
      moveDuration = reduceMotion ? 0.08 : Self.glideDuration(distance: dist)
      isMoving = dist >= 1.5
      if isMoving {
        pendingPulseOnArrive = true
      } else {
        currentOrigin = destOrigin
        panel.setFrameOrigin(destOrigin)
        triggerPulse(now: now)
      }
    }

    ensureDisplayTimer()

    hideTask?.cancel()
    hideTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 2_400_000_000)
      guard !Task.isCancelled else { return }
      self?.hide()
    }
  }

  func hide() {
    hideTask?.cancel()
    hideTask = nil
    guard let panel, panel.isVisible else { return }
    startAlphaFade(from: panel.alphaValue, to: 0.0, duration: 0.26, hideWhenDone: true, now: CACurrentMediaTime())
    ensureDisplayTimer()
  }

  private func triggerPulse(now: CFTimeInterval) {
    pulseStartTime = now
    isPulsing = true
    pendingPulseOnArrive = false
    cursorView?.pulseProgress = 0.0
    cursorView?.clickPressScale = 0.88
  }

  private func startAlphaFade(from: CGFloat, to: CGFloat, duration: CFTimeInterval, hideWhenDone: Bool, now: CFTimeInterval) {
    alphaStart = from
    alphaTarget = to
    alphaStartTime = now
    alphaDuration = duration
    isFadingAlpha = true
    hideOnFadeComplete = hideWhenDone
  }

  private func ensureDisplayTimer() {
    guard displayTimer == nil else { return }
    let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.stepFrame()
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    displayTimer = timer
  }

  private func stepFrame() {
    guard let panel, let view = cursorView else {
      displayTimer?.invalidate()
      displayTimer = nil
      return
    }
    let now = CACurrentMediaTime()
    renderedFrames += 1

    if isMoving {
      let rawT = CGFloat(min(1.0, max(0.0, (now - moveStartTime) / max(0.01, moveDuration))))
      let eased = Self.cubicEaseOut(rawT)
      let nextPos = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        ? CGPoint(
            x: startOrigin.x + (targetOrigin.x - startOrigin.x) * eased,
            y: startOrigin.y + (targetOrigin.y - startOrigin.y) * eased
          )
        : Self.curvedPoint(from: startOrigin, to: targetOrigin, progress: eased)
      currentOrigin = nextPos
      panel.setFrameOrigin(nextPos)
      if pendingPulseOnArrive && rawT >= 0.92 {
        triggerPulse(now: now)
      }
      if rawT >= 1.0 {
        currentOrigin = targetOrigin
        panel.setFrameOrigin(targetOrigin)
        isMoving = false
      }
    }

    if isPulsing {
      let elapsed = now - pulseStartTime
      let p = min(1.0, CGFloat(elapsed / 0.42))
      view.pulseProgress = p
      if elapsed < 0.07 {
        view.clickPressScale = 1.0 - 0.14 * CGFloat(elapsed / 0.07)
      } else if elapsed < 0.17 {
        view.clickPressScale = 0.86 + 0.14 * CGFloat((elapsed - 0.07) / 0.10)
      } else {
        view.clickPressScale = 1.0
      }
      if p >= 1.0 {
        isPulsing = false
        view.clickPressScale = 1.0
      }
    }

    if isFadingAlpha {
      let rawA = CGFloat(min(1.0, max(0.0, (now - alphaStartTime) / max(0.01, alphaDuration))))
      let easedA = Self.cubicEaseOut(rawA)
      panel.alphaValue = alphaStart + (alphaTarget - alphaStart) * easedA
      if rawA >= 1.0 {
        panel.alphaValue = alphaTarget
        isFadingAlpha = false
        if hideOnFadeComplete {
          panel.orderOut(nil)
        }
      }
    }

    if !isMoving && !isPulsing && !isFadingAlpha {
      displayTimer?.invalidate()
      displayTimer = nil
    }
  }
}
