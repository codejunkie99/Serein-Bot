#if DEBUG
import ApplicationServices
import Darwin
import Foundation
import SereinCore

extension AssistantCoreChecks {
  static func desktopEngine(_ check: Check) throws {
    // 1. DesktopNode secure-field scrubbing
    let secretNode = DesktopNode(
      ref: "m1",
      role: "SecureTextField",
      label: "Password",
      value: "super-secret-value",
      frame: DesktopRect(x: 10, y: 20, width: 200, height: 30),
      secure: "password"
    )
    try check(secretNode.value == nil && secretNode.dictionary["value"] == nil && secretNode.secure == "password",
              "DesktopNode omits values on secure fields")

    // 2. DesktopDiff + DesktopGuard matching & post-condition verification
    let beforeSnap = DesktopSnapshot(
      target: .hostMac,
      app: "Notes",
      window: "Untitled",
      pid: 42,
      nodes: [
        DesktopNode(ref: "m1", role: "TextField", label: "Title", value: "", frame: DesktopRect(x: 10, y: 10, width: 100, height: 24),
                    anchorKey: DesktopNode.makeAnchorKey(role: "TextField", label: "Title", index: 0)),
        DesktopNode(ref: "m2", role: "Button", label: "Save", frame: DesktopRect(x: 10, y: 50, width: 80, height: 28),
                    anchorKey: DesktopNode.makeAnchorKey(role: "Button", label: "Save", index: 0)),
      ]
    )
    let afterSnap = DesktopSnapshot(
      target: .hostMac,
      app: "Notes",
      window: "Untitled",
      pid: 42,
      nodes: [
        DesktopNode(ref: "m1", role: "TextField", label: "Title", value: "Meeting Notes", frame: DesktopRect(x: 10, y: 10, width: 100, height: 24),
                    anchorKey: DesktopNode.makeAnchorKey(role: "TextField", label: "Title", index: 0)),
        DesktopNode(ref: "m2", role: "Button", label: "Save", frame: DesktopRect(x: 10, y: 50, width: 80, height: 28),
                    anchorKey: DesktopNode.makeAnchorKey(role: "Button", label: "Save", index: 0)),
        DesktopNode(ref: "m3", role: "StaticText", label: "Saved", frame: DesktopRect(x: 100, y: 50, width: 60, height: 20),
                    anchorKey: DesktopNode.makeAnchorKey(role: "StaticText", label: "Saved", index: 0)),
      ]
    )
    let diff = DesktopDiff.compute(from: beforeSnap, to: afterSnap)
    try check(diff.added.count == 1 && diff.changed.count == 1 && diff.removed.isEmpty,
              "DesktopDiff detects added and updated nodes accurately")
    let postGuard = DesktopGuard(expectValueContains: "Meeting Notes", expectNodeAppeared: "Saved")
    try check(postGuard.verifyPostCondition(before: beforeSnap, after: afterSnap, diff: diff),
              "DesktopGuard verifies post-condition value and appeared node")

    // 3. L0 ProtocolElevation routing & unsafe scheme refusal
    let calPlan = ProtocolElevation.route(.init(intent: "Check my calendar events", activeConnectors: ["calendar"]))
    try check(calPlan?.route == .nativeConnector(tool: "calendar_list", reason: "Native calendar connector"),
              "L0 elevates calendar intent to native connector")
    let cdpPlan = ProtocolElevation.route(.init(intent: "Click inbox", app: "Slack", localCDPPort: 9222))
    try check(cdpPlan?.route == .cdpDom(endpoint: "http://127.0.0.1:9222", app: "Slack"),
              "L0 elevates Electron app with local CDP port to DOM")
    let urlPlan = ProtocolElevation.route(.init(intent: "Open note", url: "obsidian://open?vault=Work"))
    try check(urlPlan?.route == .urlScheme(url: "obsidian://open?vault=Work", scheme: "obsidian"),
              "L0 elevates allowlisted URL schemes")
    let unsafeJS = ProtocolElevation.route(.init(intent: "Run", url: "javascript:alert(1)"))
    let unsafeFile = ProtocolElevation.route(.init(intent: "Read", url: "file:///etc/passwd"))
    try check(unsafeJS == nil && unsafeFile == nil, "L0 refuses javascript: and file: URLs")

    // 4. DesktopJIT compile + WorkLedger persistence + ShowMeOnce recipe compilation
    let ledgerURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("serein-jit-check-\(UUID().uuidString)/work.sqlite")
    defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }
    let ledger = try WorkLedger(url: ledgerURL)

    let trace = [
      DesktopJITCompiler.TraceSample(
        before: beforeSnap,
        action: DesktopAction(kind: .type, ref: "m1", text: "Q4 Roadmap"),
        after: afterSnap
      ),
      DesktopJITCompiler.TraceSample(
        before: beforeSnap,
        action: DesktopAction(kind: .click, ref: "m2"),
        after: afterSnap
      ),
    ]
    let compiled = DesktopJITCompiler.compile(
      name: "notes_save",
      target: .hostMac,
      app: "Notes",
      trace: trace,
      parameters: ["Q4 Roadmap": "title"]
    )
    try check(compiled.name == "app.notes_save" && compiled.argNames == ["title"] && compiled.steps.count == 2,
              "DesktopJIT compiles parameterized trace into app.<workflow>")
    try ledger.saveWorkflow(try compiled.toStoredWorkflow())
    let loaded = try ledger.loadWorkflow(named: "app.notes_save")
    try check(loaded != nil && (try CompiledWorkflow.fromStored(loaded!)).steps.count == 2,
              "WorkLedger persists and reloads compiled JIT workflows")

    // ShowMeOnce recipe compilation keeps .yours steps as personOnly
    let recipe = Recipe(
      name: "Login Flow",
      start: "https://example.com/login",
      steps: [
        RecipeStep(kind: .type, role: "textbox", label: "Email", near: "", value: .blank("email")),
        RecipeStep(kind: .yours, role: "textbox", label: "Password", near: "", value: nil, field: "password"),
        RecipeStep(kind: .click, role: "button", label: "Sign In", near: ""),
      ]
    )
    let compiledRecipe = DesktopJITCompiler.compile(recipe: recipe)
    try check(compiledRecipe.steps.count == 3
              && !compiledRecipe.steps[0].isPersonOnly
              && compiledRecipe.steps[1].isPersonOnly
              && compiledRecipe.argNames == ["email"],
              "ShowMeOnce recipes compile into JIT workflows while preserving personOnly security steps")

    // 5. APFS clonefile (< 50 ms) on a temporary 16 MB sparse file
    let cowDir = FileManager.default.temporaryDirectory.appendingPathComponent("serein-cow-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cowDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: cowDir) }
    let srcDisk = cowDir.appendingPathComponent("disk.img")
    let dstDisk = cowDir.appendingPathComponent("disk.clone.img")
    FileManager.default.createFile(atPath: srcDisk.path, contents: nil)
    let fh = try FileHandle(forWritingTo: srcDisk)
    try fh.truncate(atOffset: 16 * 1024 * 1024)
    try fh.close()
    let cloneMs = try APFSCoW.cloneFile(from: srcDisk, to: dstDisk)
    try check(cloneMs < 50.0 && FileManager.default.fileExists(atPath: dstDisk.path),
              "APFS clonefile completes in under 50 ms (\(String(format: "%.2f", cloneMs)) ms)")

    // 6. Apple 2-macOS-VM cap + ComputerTools names
    try check(MacComputerPolicy.maxConcurrentMacVMs == 2, "MacComputerPolicy records Apple's 2-macOS-VM cap")
    try check(ComputerTools.names.contains("computer_observe") && ComputerTools.names.contains("computer_repl"),
              "ComputerTools includes unified computer_observe and computer_repl")
    try check(MacAccessWait.tools.contains("mac_repl"), "MacAccessWait covers mac_repl")

    // 7. All-provider MCP tool normalization & ThinkingTrail self-healing UX
    for bare in ["sessions_overview", "reminder_list_apple", "mac_repl", "computer_observe", "computer_repl"] {
      let ev = HarnessEvents.activity(name: bare, detail: "", folder: nil)
      let cl = RunNow.claudeTool(bare, input: [:], folder: nil)
      try check(ev.browser && cl?.browser == true && !ev.done.hasPrefix("Used "),
                "All-provider normalization routes \(bare) as a friendly browser-board step")
    }
    try MainActor.assumeIsolated {
      let spec = RunSpec(
        threadID: "t-trail", provider: .codex, executable: "/bin/true",
        model: "gpt-6.2-sol", effort: "medium", mode: .anywhere, projectID: nil, projectName: nil,
        title: "test", scope: "synthetic", autoRouting: false, grants: RunGrants(),
        limits: RunLimits(hard: 60, idle: 60)
      )
      let run = AgentRun(spec: spec, taskID: "r-trail", transcript: [])
      run.record.outcome = .done
      let startedAt = run.record.startedAt
      var rawDup = AgentStep(time: startedAt.addingTimeInterval(1), tool: "tool", label: "Used sessions_overview")
      rawDup.failed = "unavailable"
      run.steps = [rawDup]
      var boardStep1 = AgentStep(time: startedAt.addingTimeInterval(1.2), tool: "sessions_overview", label: "Looked over your AI chats")
      boardStep1.failed = "unavailable"
      let boardStep2 = AgentStep(time: startedAt.addingTimeInterval(2), tool: "reminder_list", label: "Checked its reminders")
      var boardInfo = AgentTabBoard.RunInfo()
      boardInfo.steps = [boardStep1, boardStep2]
      let trailSteps = RunTrail.steps(run, board: boardInfo)
      try check(trailSteps.count == 1 && trailSteps[0].label == "Checked its reminders" && !trailSteps[0].failed,
                "RunTrail deduplicates raw/board steps and hides transient failures when run succeeds")

      // 8. MacBackground.shared.resetStopped / end lifecycle
      MacBackground.shared.stop("bg-check-1")
      MacBackground.shared.resetStopped("bg-check-1")
      MacBackground.shared.end("bg-check-1")
      try check(MacBackground.shared.tasks(thread: "t-trail").isEmpty,
                "MacBackground clears grants cleanly on task end")
    }

    // 9. Core.swift / TaskPrompt.core / ToolSchema mac_repl steering invariants
    let libDir = FileManager.default.temporaryDirectory.appendingPathComponent("serein-lib-check-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: libDir) }
    _ = try Library(root: libDir)
    let anywhereAgents = try String(contentsOf: libDir.appendingPathComponent("Anywhere/AGENTS.md"), encoding: .utf8)
    try check(
      anywhereAgents.contains("mac_repl")
        && anywhereAgents.contains("computer_repl")
        && !anywhereAgents.contains("No computer automation is enabled by default."),
      "Library Anywhere/AGENTS.md steers to Serein MCP computer tools"
    )
    let corePrompt = TaskPrompt.core(served: [])
    try check(
      corePrompt.contains("mac_repl")
        && corePrompt.contains("computer_repl")
        && corePrompt.contains("fillAndSubmit")
        && corePrompt.contains("openUrl"),
      "TaskPrompt.core includes Code Mode batching guidance"
    )
    let macReplDesc = ToolSchema.macReplTool["description"] as? String ?? ""
    try check(
      (ToolSchema.macReplTool["name"] as? String) == "mac_repl"
        && macReplDesc.contains("ApprovalDoor")
        && macReplDesc.contains("MacSecureCard")
        && macReplDesc.contains("MacBackground")
        && ToolSchema.macToolSet(background: true).contains { ($0["name"] as? String) == "mac_repl" },
      "ToolSchema.macReplTool preserves security boundary docs and is included in macToolSet"
    )

    // 10. Wave 2: DesktopAX.compactTree + MacControl.reconcileRefs ref stability
    let compactOut = DesktopAX.compactTree(nodes: afterSnap.nodes, previous: beforeSnap.nodes)
    try check(
      compactOut.contains("[m2] Button \"Save\"")
        && compactOut.contains("--- diff ---")
        && compactOut.contains("+ [m3] StaticText \"Saved\"")
        && compactOut.contains("~ [m1] TextField \"Title\""),
      "DesktopAX.compactTree emits compact ARIA lines and + / ~ diff markers"
    )
    try MainActor.assumeIsolated {
      var stableTable: [String: AXUIElement] = [:]
      var stableAnchorRefs: [String: String] = [:]
      var stableNextID = 1
      let rect = DesktopRect(x: 10, y: 10, width: 100, height: 28)
      var stablePass1 = [
        DesktopNode(ref: "m1", role: "Button", label: "Save", frame: rect, anchorKey: "button|save|0"),
      ]
      MacControl.reconcileRefs(
        nodes: &stablePass1, table: &stableTable, windowTitle: "Doc",
        anchorRefs: &stableAnchorRefs, nextRefID: &stableNextID
      )
      var stablePass2 = [
        DesktopNode(ref: "m1", role: "StaticText", label: "Banner", frame: rect, anchorKey: "statictext|banner|0"),
        DesktopNode(ref: "m2", role: "Button", label: "Save", frame: rect, anchorKey: "button|save|0"),
      ]
      MacControl.reconcileRefs(
        nodes: &stablePass2, table: &stableTable, windowTitle: "Doc",
        anchorRefs: &stableAnchorRefs, nextRefID: &stableNextID
      )
      try check(
        stablePass1[0].ref == "m1" && stablePass2[1].ref == "m1" && stablePass2[0].ref == "m2",
        "MacControl.reconcileRefs keeps anchorKey -> ref stable across sibling insertion"
      )

      // 11. Wave 3: RelayOrchestrator.land earlier-re placement
      var u1 = AgentMessage(role: "you", text: "First question")
      u1.id = "u1"
      var a1 = AgentMessage(role: "assistant", text: "Partial reply")
      a1.id = "a1"
      var u2 = AgentMessage(role: "you", text: "Second question")
      u2.id = "u2"
      var a2 = AgentMessage(role: "assistant", text: "Second reply")
      a2.id = "a2"
      var bgReply = AgentMessage(role: "assistant", text: "Background finished")
      bgReply.re = "u1"
      var msgs = [u1, a1, u2, a2]
      var facts = AssistantDesk.Facts()
      facts.above = [bgReply]
      RelayOrchestrator.land(facts, plan: nil, in: &msgs)
      try check(
        msgs.count == 5 && msgs[2].text == "Background finished" && msgs[3].id == "u2" && msgs[4].id == "a2",
        "RelayOrchestrator.land inserts earlier-re above messages before later turns"
      )

      // 12. Wave 4: LocalCDP loopback-only boundary enforcement
      try check(
        LocalCDP.isAllowedEndpoint("ws://127.0.0.1:9222/devtools/page/1")
          && LocalCDP.isAllowedEndpoint("http://localhost:9222/json/list")
          && !LocalCDP.isAllowedEndpoint("ws://192.168.1.5:9222/devtools/page/1")
          && !LocalCDP.isAllowedEndpoint("wss://evil.com:9222/ws")
          && !LocalCDP.isAllowedEndpoint("http://169.254.169.254/latest/meta-data"),
        "LocalCDP.isAllowedEndpoint restricts CDP to loopback ports 1024..65535"
      )
    }
  }
}
#endif
