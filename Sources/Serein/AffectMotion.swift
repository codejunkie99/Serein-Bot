import AppKit
import SwiftUI

/// Shared AffectUI-inspired motion curves and durations.
enum AffectMotion {
  enum Duration {
    static let hover: Double = 0.16
    static let fade: Double = 0.22
    static let move: Double = 0.30
    static let morph: Double = 0.44
  }

  static let main = Animation.timingCurve(0.22, 1, 0.36, 1)

  static func main(duration: Double) -> Animation {
    Animation.timingCurve(0.22, 1, 0.36, 1, duration: duration)
  }

  static let hover = main(duration: Duration.hover)
  static let fade = main(duration: Duration.fade)
  static let move = main(duration: Duration.move)
  static let morph = main(duration: Duration.morph)
  static let messageActions = Animation.timingCurve(0.32, 0.72, 0.24, 1)
  static let numberRoll = Animation.timingCurve(0.16, 1, 0.3, 1, duration: 0.90)
}

/// A 2-second linear single-sweep shimmer, disabled completely under Reduce Motion.
struct AffectShimmerModifier: ViewModifier {
  let active: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var sweepPhase: CGFloat = -0.6

  func body(content: Content) -> some View {
    if reduceMotion || !active {
      content
    } else {
      content
        .overlay {
          GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let bandWidth = max(width * 0.45, 48)
            LinearGradient(
              colors: [.clear, .white.opacity(0.26), .clear],
              startPoint: .leading,
              endPoint: .trailing
            )
            .frame(width: bandWidth)
            .offset(x: sweepPhase * (width + bandWidth) - bandWidth)
            .allowsHitTesting(false)
          }
          .clipped()
          .mask(content)
          .allowsHitTesting(false)
        }
        .onAppear { runSweep() }
        .onChange(of: active) { _, nowActive in
          if nowActive { runSweep() }
        }
    }
  }

  private func runSweep() {
    sweepPhase = -0.2
    withAnimation(.linear(duration: 2.0)) {
      sweepPhase = 1.2
    }
  }
}

extension View {
  /// Applies a single 2s linear shimmer sweep while `active` is true (no-op under Reduce Motion).
  func affectShimmer(active: Bool) -> some View {
    modifier(AffectShimmerModifier(active: active))
  }
}

/// 8-ray spinner (100ms ray stagger, 800ms per turn) that morphs into a drawn check when settled.
/// Renders statically under Reduce Motion.
struct ThinkingLoader: View {
  var settled: Bool = false
  var size: CGFloat = 14
  var color: Color = .primary

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var checkProgress: CGFloat = 0

  var body: some View {
    ZStack {
      if !settled {
        raysView
          .transition(.opacity.combined(with: .scale(scale: 0.8)))
      } else {
        checkShape
          .trim(from: 0, to: reduceMotion ? 1 : checkProgress)
          .stroke(color, style: StrokeStyle(lineWidth: max(1.4, size * 0.13), lineCap: .round, lineJoin: .round))
          .transition(.opacity)
      }
    }
    .frame(width: size, height: size)
    .onAppear {
      checkProgress = settled ? 1 : 0
    }
    .onChange(of: settled) { _, isSettled in
      if reduceMotion {
        checkProgress = isSettled ? 1 : 0
      } else if isSettled {
        checkProgress = 0
        withAnimation(AffectMotion.morph) {
          checkProgress = 1
        }
      } else {
        withAnimation(AffectMotion.fade) {
          checkProgress = 0
        }
      }
    }
    .accessibilityHidden(true)
  }

  @ViewBuilder
  private var raysView: some View {
    if reduceMotion {
      Canvas { context, canvasSize in
        drawRays(in: &context, size: canvasSize, time: 0, animate: false)
      }
    } else {
      TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: settled)) { timeline in
        Canvas { context, canvasSize in
          drawRays(in: &context, size: canvasSize, time: timeline.date.timeIntervalSinceReferenceDate, animate: true)
        }
      }
    }
  }

  private func drawRays(in context: inout GraphicsContext, size: CGSize, time: TimeInterval, animate: Bool) {
    let center = CGPoint(x: size.width / 2, y: size.height / 2)
    let outerRadius = min(size.width, size.height) * 0.45
    let innerRadius = outerRadius * 0.45
    let lineWidth = max(1.2, min(size.width, size.height) * 0.11)
    let cycle: TimeInterval = 0.8

    for index in 0..<8 {
      let angle = Double(index) * (.pi / 4.0) - (.pi / 2.0)
      let opacity: Double
      if animate {
        let stagger = Double(index) * 0.1
        let raw = (time - stagger).truncatingRemainder(dividingBy: cycle)
        let wrapped = (raw + cycle).truncatingRemainder(dividingBy: cycle)
        let phase = wrapped / cycle
        opacity = 0.22 + 0.78 * (1.0 - phase)
      } else {
        opacity = 0.35 + 0.55 * (Double(index) / 7.0)
      }

      let start = CGPoint(
        x: center.x + cos(angle) * innerRadius,
        y: center.y + sin(angle) * innerRadius
      )
      let end = CGPoint(
        x: center.x + cos(angle) * outerRadius,
        y: center.y + sin(angle) * outerRadius
      )
      var path = Path()
      path.move(to: start)
      path.addLine(to: end)
      context.stroke(
        path,
        with: .color(color.opacity(opacity)),
        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
      )
    }
  }

  private var checkShape: Path {
    Path { path in
      path.move(to: CGPoint(x: size * 0.20, y: size * 0.53))
      path.addLine(to: CGPoint(x: size * 0.42, y: size * 0.75))
      path.addLine(to: CGPoint(x: size * 0.82, y: size * 0.28))
    }
  }
}

/// Polite VoiceOver announcer with 10%-step throttling for fan-out progress.
@MainActor
enum AffectAnnouncement {
  private static var lastBucketByKey: [String: Int] = [:]

  static func post(_ message: String, priority: NSAccessibilityPriorityLevel = .medium) {
    guard !message.isEmpty else { return }
    NSAccessibility.post(
      element: NSApp as Any,
      notification: .announcementRequested,
      userInfo: [
        .announcement: message,
        .priority: priority.rawValue,
      ]
    )
  }

  /// Announces fan-out progress at most once per 10% bucket (and on completion).
  static func announceProgress(
    key: String,
    done: Int,
    total: Int,
    priority: NSAccessibilityPriorityLevel = .low,
    message: (Int, Int) -> String
  ) {
    guard total > 0 else { return }
    let clamped = max(0, min(done, total))
    if clamped == 0 {
      lastBucketByKey.removeValue(forKey: key)
      return
    }
    let bucket = (clamped * 10) / total
    if let last = lastBucketByKey[key] {
      if clamped < total && bucket <= last { return }
      if clamped == total && last >= 10 { return }
    }
    lastBucketByKey[key] = bucket
    post(message(clamped, total), priority: priority)
  }

  static func resetProgress(key: String) {
    lastBucketByKey.removeValue(forKey: key)
  }
}
