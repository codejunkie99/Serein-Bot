import Foundation

/// Typed assistant configuration and memory operations that can be admitted on a person turn
/// (with zero confirm cards and 1-click Undo via `SettingsLedger` / `MemoryStore`).
public enum AssistantOp: Codable, Equatable, Sendable {
  case setJob(String)
  case setInstructions(InstructionEdit)
  case setProactive(ProactiveLevel)
  case setModel(String)
  case setDevice(String?)
  case memory(MemoryOp)

  public var label: String {
    switch self {
    case .setJob: return "Job"
    case .setInstructions: return "Instructions"
    case .setProactive: return "Speaks first"
    case .setModel: return "Model"
    case .setDevice: return "Device"
    case .memory(let op): return op.label
    }
  }
}

/// How an assistant's extra instructions are updated.
public enum InstructionEdit: Codable, Equatable, Sendable {
  case append(String)
  case replace(String)
  case clear

  /// Applies this edit to `existing` instructions, enforcing `AssistantScope.instructionsLimit`.
  public func apply(to existing: String) -> String {
    switch self {
    case .append(let addition):
      let trimmed = addition.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return existing }
      let joined = existing.isEmpty ? trimmed : "\(existing)\n\(trimmed)"
      return String(joined.prefix(AssistantScope.instructionsLimit))
    case .replace(let next):
      return String(next.trimmingCharacters(in: .whitespacesAndNewlines).prefix(AssistantScope.instructionsLimit))
    case .clear:
      return ""
    }
  }
}

/// Proactive / "Speaks first" cadence for an assistant, mapping 1:1 to `RelayProactive.Level`.
public enum ProactiveLevel: String, CaseIterable, Codable, Equatable, Sendable {
  case off
  case light
  case jarvis
  case always

  public init(_ level: RelayProactive.Level) {
    switch level {
    case .off: self = .off
    case .light: self = .light
    case .jarvis: self = .jarvis
    case .always: self = .always
    }
  }

  public var relayLevel: RelayProactive.Level {
    switch self {
    case .off: return .off
    case .light: return .light
    case .jarvis: return .jarvis
    case .always: return .always
    }
  }

  public var title: String { relayLevel.title }
}

/// Memory operations an assistant or user can apply to `MemoryStore`.
public enum MemoryOp: Codable, Equatable, Sendable {
  case add(text: String, kind: MemoryRecord.Kind? = nil, scope: MemoryScope? = nil)
  case replace(id: String, text: String)
  case forget(id: String)

  public var label: String {
    switch self {
    case .add: return "Remembered"
    case .replace: return "Updated memory"
    case .forget: return "Forgot"
    }
  }
}
