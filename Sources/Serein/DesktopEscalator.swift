import Foundation
import SereinCore

/// Coordinates the 4-Tier Computer-Use Cache Hierarchy:
/// L0 Protocol Elevation -> L1 Tracing JIT / DesktopRepl -> L2 Vision OCR / Local MLX -> L3 Cloud CoW VM.
@MainActor final class DesktopEscalator {
  static let shared = DesktopEscalator()

  struct Telemetry: Codable, Sendable {
    var l0Hits = 0
    var l1ReplRuns = 0
    var l1JitHits = 0
    var l1JitDeopts = 0
    var l1JitHeals = 0
    var l2OcrRuns = 0
    var l2MlxHits = 0
    var l3CoWFalls = 0
  }

  private(set) var telemetry = Telemetry()

  func recordL0Hit() { telemetry.l0Hits += 1 }
  func recordL1Repl() { telemetry.l1ReplRuns += 1 }
  func recordJIT(_ result: DesktopJITExecutor.RunResult) {
    if result.succeeded && result.deoptCount == 0 { telemetry.l1JitHits += 1 }
    telemetry.l1JitDeopts += result.deoptCount
    telemetry.l1JitHeals += result.healedCount
  }
  func recordOCR() { telemetry.l2OcrRuns += 1 }
  func recordL3CoW() { telemetry.l3CoWFalls += 1 }
}
