import Foundation

/// One compiled, guarded step inside a Tracing JIT workflow (`app.<workflow>(args)`).
public struct CompiledStep: Codable, Equatable, Sendable {
  public var id: String
  public var preGuard: DesktopGuard
  public var action: DesktopAction
  public var argBindings: [String: String]
  public var postGuard: DesktopGuard
  public var isPersonOnly: Bool

  public init(
    id: String = UUID().uuidString,
    preGuard: DesktopGuard,
    action: DesktopAction,
    argBindings: [String: String] = [:],
    postGuard: DesktopGuard = DesktopGuard(),
    isPersonOnly: Bool = false
  ) {
    self.id = id
    self.preGuard = preGuard
    self.action = action
    self.argBindings = argBindings
    self.postGuard = postGuard
    self.isPersonOnly = isPersonOnly
  }
}

/// Persisted Tracing JIT workflow compiled from an agent trajectory or a `ShowMeOnce` recipe.
public struct CompiledWorkflow: Codable, Equatable, Sendable {
  public var id: String
  public var name: String
  public var target: DesktopTarget
  public var app: String
  public var argNames: [String]
  public var steps: [CompiledStep]
  public var source: String

  public init(
    id: String = UUID().uuidString,
    name: String,
    target: DesktopTarget,
    app: String,
    argNames: [String],
    steps: [CompiledStep],
    source: String = "trace"
  ) {
    self.id = id
    self.name = name
    self.target = target
    self.app = app
    self.argNames = argNames
    self.steps = steps
    self.source = source
  }

  public func toStoredWorkflow() throws -> WorkLedger.StoredWorkflow {
    let argsData = try JSONEncoder().encode(argNames)
    let stepsData = try JSONEncoder().encode(steps)
    return WorkLedger.StoredWorkflow(
      id: id,
      name: name,
      target: target.rawValue,
      app: app,
      argsJSON: String(decoding: argsData, as: UTF8.self),
      stepsJSON: String(decoding: stepsData, as: UTF8.self),
      source: source,
      hits: 0,
      deopts: 0,
      heals: 0
    )
  }

  public static func fromStored(_ row: WorkLedger.StoredWorkflow) throws -> CompiledWorkflow {
    let args = (try? JSONDecoder().decode([String].self, from: Data(row.argsJSON.utf8))) ?? []
    let steps = try JSONDecoder().decode([CompiledStep].self, from: Data(row.stepsJSON.utf8))
    return CompiledWorkflow(
      id: row.id,
      name: row.name,
      target: DesktopTarget(rawValue: row.target) ?? .hostMac,
      app: row.app,
      argNames: args,
      steps: steps,
      source: row.source
    )
  }
}

/// Compiles verified multi-step trajectories and `ShowMeOnce` recipes into guarded L1 workflows.
public enum DesktopJITCompiler {
  public struct TraceSample: Sendable {
    public var before: DesktopSnapshot
    public var action: DesktopAction
    public var after: DesktopSnapshot

    public init(before: DesktopSnapshot, action: DesktopAction, after: DesktopSnapshot) {
      self.before = before
      self.action = action
      self.after = after
    }
  }

  /// Compiles a trajectory of `(before, action, after)` samples into a guarded `CompiledWorkflow`.
  /// Any action touching a secure field is marked `isPersonOnly = true` and its literal text stripped.
  public static func compile(
    name: String,
    target: DesktopTarget,
    app: String,
    trace: [TraceSample],
    parameters: [String: String] = [:]
  ) -> CompiledWorkflow {
    var compiled: [CompiledStep] = []
    var argNames = Set(parameters.values)

    for sample in trace {
      let targetNode = sample.action.ref.flatMap { ref in
        sample.before.nodes.first { $0.ref == ref }
      }
      let isSecure = targetNode?.secure != nil
        || targetNode.flatMap { SecureCard.macKind(role: $0.role, label: $0.label) } != nil
      let preGuard = DesktopGuard(
        role: targetNode?.role,
        label: targetNode?.label,
        anchorKey: targetNode?.anchorKey
      )

      let diff = DesktopDiff.compute(from: sample.before, to: sample.after)
      let postGuard = DesktopGuard(
        expectValueContains: (!isSecure && sample.action.kind == .type) ? sample.action.text : nil,
        expectNodeAppeared: diff.added.first?.label.isEmpty == false ? diff.added.first?.label : nil,
        expectWindowChanged: diff.windowChanged ? true : nil
      )

      var action = sample.action
      var bindings: [String: String] = [:]
      if isSecure {
        action.text = nil
      } else if let text = action.text, let paramName = parameters[text] {
        bindings["text"] = paramName
        action.text = "{{\(paramName)}}"
        argNames.insert(paramName)
      }

      compiled.append(CompiledStep(
        preGuard: preGuard,
        action: action,
        argBindings: bindings,
        postGuard: postGuard,
        isPersonOnly: isSecure
      ))
    }

    let normalizedName = name.hasPrefix("app.") ? name : "app.\(name)"
    return CompiledWorkflow(
      name: normalizedName,
      target: target,
      app: app,
      argNames: Array(argNames).sorted(),
      steps: compiled,
      source: "trace"
    )
  }

  /// Compiles a `ShowMeOnce` `Recipe` into a guarded `CompiledWorkflow` for L1 replay.
  public static func compile(recipe: Recipe) -> CompiledWorkflow {
    var compiled: [CompiledStep] = []
    var argNames: [String] = []
    let appHost = URL(string: recipe.start)?.host ?? recipe.start

    for step in recipe.steps {
      let preGuard = DesktopGuard(role: step.role, label: step.label)
      let kind: DesktopAction.Kind
      var personOnly = false
      switch step.kind {
      case .click: kind = .click
      case .type, .select: kind = .type
      case .key: kind = .key
      case .yours:
        kind = .type
        personOnly = true
      }
      var action = DesktopAction(
        kind: kind,
        ref: nil,
        text: nil,
        key: nil
      )
      var bindings: [String: String] = [:]

      switch step.value {
      case .literal(let s):
        if kind == .key { action.key = s } else if !personOnly { action.text = s }
      case .blank(let param):
        bindings["text"] = param
        if !personOnly { action.text = "{{\(param)}}" }
        if !argNames.contains(param) { argNames.append(param) }
      case nil:
        break
      }

      compiled.append(CompiledStep(
        preGuard: preGuard,
        action: action,
        argBindings: bindings,
        postGuard: DesktopGuard(),
        isPersonOnly: personOnly
      ))
    }

    let slug = recipe.name
      .lowercased()
      .components(separatedBy: CharacterSet.alphanumerics.inverted)
      .filter { !$0.isEmpty }
      .joined(separator: "_")
    return CompiledWorkflow(
      name: "app.\(slug.isEmpty ? recipe.id : slug)",
      target: .hostMac,
      app: appHost,
      argNames: argNames,
      steps: compiled,
      source: "show_me_once"
    )
  }
}

/// Runs a `CompiledWorkflow` at L1 speed (0 LLM tokens, 0 screenshots on warm hits), with
/// automatic single-step deopt + self-healing + recompile back into `work.sqlite`.
public enum DesktopJITExecutor {
  public struct HealedStep: Sendable {
    public var action: DesktopAction
    public var preGuard: DesktopGuard
    public var tier: DesktopTier

    public init(action: DesktopAction, preGuard: DesktopGuard, tier: DesktopTier) {
      self.action = action
      self.preGuard = preGuard
      self.tier = tier
    }
  }

  public struct RunResult: Sendable {
    public var succeeded: Bool
    public var pausedForPerson: Bool
    public var stepsExecuted: Int
    public var deoptCount: Int
    public var healedCount: Int
    public var llmTurns: Int
    public var elapsedMs: Double
    public var tiersUsed: [DesktopTier]
    public var error: String?
  }

  public static func run(
    workflow initialWorkflow: CompiledWorkflow,
    args: [String: String] = [:],
    observe: () async throws -> DesktopSnapshot,
    act: (DesktopAction) async throws -> Void,
    heal: (CompiledStep, DesktopSnapshot, String) async throws -> HealedStep,
    ledger: WorkLedger? = nil
  ) async -> RunResult {
    let start = DispatchTime.now().uptimeNanoseconds
    var workflow = initialWorkflow
    var stepsExecuted = 0
    var deoptCount = 0
    var healedCount = 0
    var llmTurns = 0
    var tiersUsed: [DesktopTier] = [.l1Jit]

    do {
      for index in workflow.steps.indices {
        var step = workflow.steps[index]
        if step.isPersonOnly {
          let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
          return RunResult(
            succeeded: false, pausedForPerson: true, stepsExecuted: stepsExecuted,
            deoptCount: deoptCount, healedCount: healedCount, llmTurns: llmTurns,
            elapsedMs: elapsed, tiersUsed: tiersUsed, error: "Step requires user input on secure card"
          )
        }

        let before = try await observe()
        var resolvedAction = substituteArgs(step.action, bindings: step.argBindings, args: args)

        if let matched = step.preGuard.findBestMatch(in: before) {
          resolvedAction.ref = matched.ref
        } else {
          // Pre-condition guard failed: single-step deopt & self-heal.
          deoptCount += 1
          let healed = try await heal(step, before, "Pre-guard failed for \(step.preGuard.label ?? step.preGuard.role ?? "step")")
          if !tiersUsed.contains(healed.tier) { tiersUsed.append(healed.tier) }
          if healed.tier == .l3CloudCoW { llmTurns += 1 }
          resolvedAction = substituteArgs(healed.action, bindings: step.argBindings, args: args)
          step.preGuard = healed.preGuard
          workflow.steps[index] = step
          healedCount += 1
        }

        try await act(resolvedAction)
        stepsExecuted += 1

        if step.postGuard != DesktopGuard() {
          let after = try await observe()
          let diff = DesktopDiff.compute(from: before, to: after)
          if !step.postGuard.verifyPostCondition(before: before, after: after, diff: diff) {
            deoptCount += 1
            let healed = try await heal(step, after, "Post-guard failed after step \(index + 1)")
            if !tiersUsed.contains(healed.tier) { tiersUsed.append(healed.tier) }
            if healed.tier == .l3CloudCoW { llmTurns += 1 }
            let retryAction = substituteArgs(healed.action, bindings: step.argBindings, args: args)
            try await act(retryAction)
            step.preGuard = healed.preGuard
            workflow.steps[index] = step
            healedCount += 1
          }
        }
      }

      if let ledger {
        let updatedStepsData = healedCount > 0 ? (try? JSONEncoder().encode(workflow.steps)) : nil
        let updatedStepsJSON = updatedStepsData.map { String(decoding: $0, as: UTF8.self) }
        try? ledger.recordWorkflowStats(
          name: workflow.name,
          hitsDelta: 1,
          deoptsDelta: deoptCount,
          healsDelta: healedCount,
          updatedStepsJSON: updatedStepsJSON
        )
      }

      let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
      return RunResult(
        succeeded: true, pausedForPerson: false, stepsExecuted: stepsExecuted,
        deoptCount: deoptCount, healedCount: healedCount, llmTurns: llmTurns,
        elapsedMs: elapsed, tiersUsed: tiersUsed, error: nil
      )
    } catch {
      if let ledger {
        try? ledger.recordWorkflowStats(name: workflow.name, deoptsDelta: deoptCount)
      }
      let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
      return RunResult(
        succeeded: false, pausedForPerson: false, stepsExecuted: stepsExecuted,
        deoptCount: deoptCount, healedCount: healedCount, llmTurns: llmTurns,
        elapsedMs: elapsed, tiersUsed: tiersUsed, error: error.localizedDescription
      )
    }
  }

  private static func substituteArgs(
    _ action: DesktopAction,
    bindings: [String: String],
    args: [String: String]
  ) -> DesktopAction {
    var out = action
    if let textParam = bindings["text"], let val = args[textParam] {
      out.text = val
    } else if let raw = out.text {
      var replaced = raw
      for (k, v) in args {
        replaced = replaced.replacingOccurrences(of: "{{\(k)}}", with: v)
      }
      out.text = replaced
    }
    return out
  }
}
