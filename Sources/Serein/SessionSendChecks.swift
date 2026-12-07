#if DEBUG
import Foundation
import SereinCore

/// `session_send`'s plan and commands for every harness and every live state, with synthetic ids.
@MainActor func checkSessionSend() {
  func check(_ value: Bool, _ message: String) {
    if !value { fatalError("Session send: " + message) }
  }
  let states: [ExternalSession.State?] = [nil, .open, .running, .needsUser]
  for driver in HarnessDriver.allCases {
    for state in states {
      for held in [false, true] {
        let plan = SessionSend.plan(driver, app: "App", state: state, held: held)
        let name = "\(driver.rawValue) \(state.map { "\($0)" } ?? "past") held \(held)"
        if !SessionSend.sends(driver) {
          check(plan != .send && plan != .copy, "\(name): a harness Serein cannot send to is refused")
          continue
        }
        switch state {
        case .running?, .needsUser?:
          // Two agents in one folder, or a question only the app's own window can answer.
          if case .refuse = plan {} else { check(false, "\(name): a working or waiting chat is refused") }
        case .open?, nil:
          let expected: SessionSend.Plan = (held || state == .open) && SessionSend.copies(driver) ? .copy : .send
          check(plan == expected, "\(name): \(plan), want \(expected)")
        }
      }
    }
  }
  check(!SessionSend.sends(.antigravity) && !SessionSend.sends(.gemini), "read-only harnesses send nothing")

  // A live session (its app's own server has it) is steered in place, whatever its window does,
  // except one waiting on the person; only harnesses with such a server are steered.
  for driver in HarnessDriver.allCases {
    for state in states {
      for after in [false, true] {
        let plan = SessionSend.plan(driver, app: "App", state: state, held: true, live: true, after: after)
        let name = "\(driver.rawValue) live \(state.map { "\($0)" } ?? "past")"
        if !SessionSend.sends(driver) || state == .needsUser {
          if case .refuse = plan {} else { check(false, "\(name): refused") }
        } else if SessionSend.liveDrivers.contains(driver) {
          check(plan == .steer(after ? .queue : .steer), "\(name): steered \(after ? "after" : "now"), got \(plan)")
        } else {
          check(plan == SessionSend.plan(driver, app: "App", state: state, held: true), "\(name): no live route, so as before")
        }
      }
    }
  }
  check(SessionSend.liveDrivers == [.opencode], "only OpenCode is steered live")

  // OpenCode's service: what Serein sends and reads.
  check(SessionSend.openCodeServiceUp("http://127.0.0.1:49374\n") && !SessionSend.openCodeServiceUp("stopped\n"), "service status")
  check(SessionSend.openCodeRunning(#"{"data":{"ses_abc":{"type":"running"}}}"#) == ["ses_abc"]
        && SessionSend.openCodeRunning(#"{"data":{}}"#).isEmpty && SessionSend.openCodeRunning("nope").isEmpty, "active sessions")
  let prompt = SessionSend.openCodePrompt("ses_abc", text: "stop at \"5\" --data x", delivery: .queue)
  check(prompt?.prefix(4) == ["api", "session.prompt", "--param", "sessionID=ses_abc"] && prompt?[4] == "--data", "prompt route")
  let body = prompt.flatMap { try? JSONSerialization.jsonObject(with: Data($0[5].utf8)) as? [String: String] }
  check(body == ["text": "stop at \"5\" --data x", "delivery": "queue"], "the words travel as JSON, never as flags")
  for bad in ["--help", "ses_a/../b", "ses_a b", "abc", "ses_" + String(repeating: "a", count: 200)] {
    check(SessionSend.openCodePrompt(bad, text: "x", delivery: .steer) == nil && SessionSend.openCodeWait(bad) == nil
          && SessionSend.openCodeGet(bad) == nil, "an unsafe session id is refused: \(bad)")
  }
  let messages = #"{"data":[{"type":"idle","content":[]},{"type":"assistant","content":[{"type":"reasoning","text":"thinking"},{"type":"text","text":"Done at 7."}]},{"type":"assistant","content":[{"type":"text","text":"older"}]}]}"#
  check(SessionSend.openCodeLastReply(messages) == "Done at 7.", "the newest reply's words, without reasoning")
  check(SessionSend.openCodeLastReply(#"{"data":[{"type":"assistant","content":[{"type":"tool"}]}]}"#) == nil, "no words, no reply")
  check(SessionSend.openCodeQueued(#"{"data":{"id":"msg_1","sessionID":"ses_abc","type":"user","delivery":"steer"}}"#)
        && !SessionSend.openCodeQueued(#"{"error":"busy"}"#), "a taken prompt is recognised")
  let liveCard = ApprovalCopy.sendSession(app: "OpenCode", title: "Count", project: "p", copy: false, text: "Stop at 5", live: true, now: true)
  check(liveCard.detail.contains("mid-work") && liveCard.detail.contains("Stop at 5"), "the card says it goes in while it works")

  // Commands: the message never reads as a flag, ids that could are refused, and a fork goes
  // only where that CLI makes one in the run.
  let id = "0f7c2a8e-synthetic"
  let claude = SessionSend.command(.claude, id: id, file: nil, prompt: "--help", fork: nil)
  check(claude?.arguments == ["-p", "--resume", id, "--output-format", "json"] && claude?.stdin == "--help",
        "Claude Code reads the words on stdin, never as arguments")
  check(SessionSend.command(.claude, id: id, file: nil, prompt: "x", fork: "")?.arguments.contains("--fork-session") == true,
        "Claude Code forks in the run")
  check(SessionSend.command(.codex, id: id, file: nil, prompt: "x")?.arguments == ["exec", "resume", id, "-"],
        "Codex resumes the thread and reads stdin")
  check(SessionSend.command(.codex, id: id, file: nil, prompt: "x", fork: "") == nil, "Codex's copy is made before, never in the run")
  check(SessionSend.command(.cursor, id: id, file: nil, prompt: "x", fork: "") == nil, "Cursor cannot copy")
  check(SessionSend.command(.grok, id: id, file: nil, prompt: "x", fork: "")  == nil, "Grok's copy needs its id")
  check(SessionSend.command(.grok, id: id, file: nil, prompt: "x", fork: "abc")?.arguments.contains("--fork-session") == true,
        "Grok forks with the id")
  check(SessionSend.command(.opencode, id: id, file: nil, prompt: "x", fork: "")?.arguments.contains("--fork") == true,
        "OpenCode forks in the run")
  for driver in HarnessDriver.allCases {
    check(SessionSend.command(driver, id: "--dangerously-skip-permissions", file: "/tmp/sessions/a.jsonl", prompt: "x") == nil,
          "\(driver.rawValue): an id that reads as a flag is refused")
    check(SessionSend.command(driver, id: "a b", file: "/tmp/sessions/a.jsonl", prompt: "x") == nil,
          "\(driver.rawValue): an id with a space is refused")
    if SessionSend.sends(driver) {
      let file = driver == .pi || driver == .ohMyPi ? "/synthetic/sessions/a.jsonl" : nil
      let built = SessionSend.command(driver, id: id, file: file, prompt: "-rm everything")
      check(built != nil, "\(driver.rawValue): a plain message is built")
      check(built.map { $0.stdin != nil || !$0.arguments.contains("-rm everything") } == true,
            "\(driver.rawValue): a message starting with - is never an argument of its own")
    } else {
      check(SessionSend.command(driver, id: id, file: nil, prompt: "x") == nil, "\(driver.rawValue): no command")
    }
  }

  // Claude Code's JSON: the reply, and the session a fork moved to, after any warning line.
  let output = "warning: something\n{\"type\":\"result\",\"result\":\"Done.\",\"session_id\":\"new-1\"}\n"
  let result = SessionSend.claudeResult(output)
  check(result?.reply == "Done." && result?.session == "new-1", "Claude Code's result is read")
  check(SessionSend.claudeResult("not json") == nil, "no JSON is no result")

  // The tool is offered, labelled and sits with the reads it belongs to.
  check(RelayTools.names.contains("session_send"), "session_send is a relay tool")
  let card = ApprovalCopy.sendSession(app: "Codex", title: "Fix tests", project: "serein", copy: true, text: "Keep going")
  check(card.title.contains("Fix tests") && card.detail.contains("copy") && card.detail.contains("Keep going"),
        "the card names the chat, the copy and the message")
}
#endif

#if DEBUG
/// A live check that spends a little usage:
/// `--verify-session-send-live <driver> <chat id> <folder> [now|after] [text]`
/// sends one short message on a throwaway chat through SessionSender and prints what came back.
/// Run it only on a chat made for it.
@MainActor func checkSessionSendLive(_ arguments: [String]) async throws {
  guard let index = arguments.firstIndex(of: "--verify-session-send-live"), arguments.count > index + 3,
    let driver = HarnessDriver(rawValue: arguments[index + 1])
  else { throw SereinError.invalid("usage: --verify-session-send-live <driver> <chat id> <folder>") }
  let id = arguments[index + 2]
  let folder = arguments[index + 3]
  await HarnessRegistry.shared.refresh(driver, force: true)
  let file = driver == .claude ? LinkedSessionMonitor.claudeTranscript(id) : nil
  let chat = DiscoveredSession(provider: driver.rawValue, id: id, cwd: folder, title: "Synthetic", date: Date(), file: file)
  let link = SessionLink(driver: driver.rawValue, nativeID: id, file: file)
  let chatID = driver.rawValue + ":" + id
  let after = arguments.count > index + 4 && arguments[index + 4] == "after"
  let text = arguments.count > index + 5 ? arguments[index + 5] : "Reply with exactly the word THREE."
  let prepared = try await SessionSender.shared.prepare(chatID: chatID, chat: chat, link: link, after: after)
  print("plan: \(prepared.plan)")
  _ = try await SessionSender.shared.send(prepared, text: text)
  guard let job = await SessionSender.shared.wait(chatID, seconds: 240) else { throw SereinError.invalid("no send") }
  print("state: \(job.ended == nil ? "working" : job.ok ? "done" : "failed") chat: \(job.link.nativeID) copy: \(job.copy) delivery: \(job.delivery?.rawValue ?? "none")")
  if let live = await SessionSender.liveReply(job) { print("live reply: \(live.prefix(200))") }
  if job.reply == nil {
    let codex = HarnessRegistry.shared.executable(Provider(.codex))
    let read = try? await LinkedSessionMonitor.read(job.link, codex: codex)
    print("read: \(read?.messages.last(where: { $0.role != "you" })?.text.prefix(200) ?? "(nothing read)")")
  }
  print("reply: \(job.reply ?? "(read from the chat)") problem: \(job.problem ?? "none")")
  guard job.ok else { throw SereinError.invalid(job.problem ?? "failed") }
}
#endif
