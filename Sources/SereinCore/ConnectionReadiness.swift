import Foundation

/// Three-state startup connection readiness so the UI never flashes "Connect an AI app"
/// or holds messages as `.noAI` while the initial CLI probe is still running.
public enum ConnectionReadiness: String, Codable, Equatable, Sendable {
  case checking
  case connected
  case disconnected

  public static func resolve(hasReadyProvider: Bool, startupProbing: Bool, previewReady: Bool = false) -> ConnectionReadiness {
    if previewReady || hasReadyProvider { return .connected }
    if startupProbing { return .checking }
    return .disconnected
  }
}

public enum SendReadiness: String, Codable, Equatable, Sendable {
  case sendNow
  case waitForStartupProbe
  case holdNoAI

  public static func resolve(readiness: ConnectionReadiness) -> SendReadiness {
    switch readiness {
    case .connected: return .sendNow
    case .checking: return .waitForStartupProbe
    case .disconnected: return .holdNoAI
    }
  }
}
