import Foundation

/// What Serein's assistant may do with one of the person's AI app chats when it sends it a
/// message (`session_send`), decided before anything runs. Pure, so a check can walk every case.
///
/// A chat whose app serves it to other clients (`live`: OpenCode 2's shared service) gets the
/// message in the session itself, even while it works: the app delivers it before its next model
/// call (`steer`) or after its current work (`queue`), and every window on it shows it.
/// Otherwise a chat working in its own app now is never sent to: two agents would work in one
/// folder at once. A chat waiting on the person is never sent to either: a message cannot answer
/// the app's own question. A chat its app still holds open goes on in a copy where the CLI can
/// make one, so the original stays as that app left it.
public enum SessionSend {
  public enum Plan: Equatable, Sendable {
    /// Send on the chat itself.
    case send
    /// Send on a copy of the chat; the original is unchanged.
    case copy
    /// Send into the live session through its app's own server, delivered as `Delivery` says.
    case steer(Delivery)
    /// Send nothing; the words say why, for the assistant to tell the person.
    case refuse(String)
  }

  /// When a live session gets the message: before its next model call, even mid-work (`steer`,
  /// "now"), or once its current work ends (`queue`, "after"). The wire words are OpenCode's.
  public enum Delivery: String, Sendable { case steer, queue }

  /// `state`: the chat's live state (nil: no app holds it now). `held`: a process of its app
  /// outside Serein has it, or works in its folder. `live`: its app's own server has the session
  /// and takes messages for it (`liveDrivers`). `after`: deliver after the current work.
  public static func plan(
    _ driver: HarnessDriver, app: String, state: ExternalSession.State?, held: Bool, live: Bool = false, after: Bool = false
  ) -> Plan {
    guard sends(driver) else { return .refuse("Serein cannot send messages to \(app) chats yet. Ask the person to continue it in \(app).") }
    if state == .needsUser {
      return .refuse("\(app) is waiting for the person to answer a question in its own window, and a message from Serein cannot answer it. Tell the person what it asks, using session_read.")
    }
    if live, liveDrivers.contains(driver) { return .steer(after ? .queue : .steer) }
    switch state {
    case .running?:
      return .refuse("\(app) is working on this chat right now. Wait until it finishes (session_read shows its state), then send.")
    case .needsUser?:
      return .refuse("\(app) is waiting for the person to answer a question in its own window, and a message from Serein cannot answer it. Tell the person what it asks, using session_read.")
    case .open?, nil:
      guard held || state == .open else { return .send }
      return copies(driver) ? .copy : .send
    }
  }

  /// Harnesses whose own server takes a message for a session that runs in another window.
  public static let liveDrivers: Set<HarnessDriver> = [.opencode]

  /// Every harness whose chats Serein can continue from outside its window.
  public static func sends(_ d: HarnessDriver) -> Bool {
    switch d {
    case .claude, .codex, .cursor, .opencode, .pi, .ohMyPi, .grok: return true
    case .gemini, .antigravity: return false
    }
  }
  /// A copy can be made: Claude Code by `--fork-session`, Codex by the app server's `thread/fork`
  /// (before the message), the others as `HarnessCommands.copies` says.
  public static func copies(_ d: HarnessDriver) -> Bool { d == .claude || d == .codex || HarnessCommands.copies(d) }

  /// The longest `wait` one `session_send` call takes, in seconds.
  public static let maxWait = 300
  /// The longest message the assistant may send in one go.
  public static let textLimit = 20_000

  /// One message on an existing chat with no window, as `HarnessCommands.reply` builds it, plus
  /// Claude Code and Codex, which `reply` leaves to Serein's own engine. Claude Code answers in
  /// JSON (its `session_id` names the copy a fork made) and reads the words on stdin; Codex reads
  /// them on stdin (`-`). Each runs with the person's own settings for that app, so it may do
  /// only what they already let it do there. `fork`: nil sends on the chat itself; otherwise the
  /// message goes on in a copy, and Grok's copy takes this id (`forkID`). Codex and Pi make their
  /// copy before the message, so they are called with the copy and no fork. Nil for an id that is
  /// unsafe to pass, or a fork this CLI cannot make here.
  public static func command(
    _ d: HarnessDriver, id: String, file: String?, prompt: String, fork: String? = nil
  ) -> (arguments: [String], stdin: String?)? {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.:"))
    guard !id.isEmpty, id.count <= 200, !id.hasPrefix("-"), id.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
    switch d {
    case .claude:
      return (["-p", "--resume", id] + (fork == nil ? [] : ["--fork-session"]) + ["--output-format", "json"], prompt)
    case .codex:
      guard fork == nil else { return nil }
      return (["exec", "resume", id, "-"], prompt)
    case .grok:
      guard fork.map({ !$0.isEmpty }) ?? true else { return nil }
      return HarnessCommands.reply(d, id: id, file: file, prompt: prompt, fork: fork)
    case .opencode:
      return HarnessCommands.reply(d, id: id, file: file, prompt: prompt, fork: fork.map { _ in "" })
    case .cursor, .pi, .ohMyPi:
      // Pi's copy is a file made before the message; Cursor makes none.
      guard fork == nil else { return nil }
      return HarnessCommands.reply(d, id: id, file: file, prompt: prompt)
    case .gemini, .antigravity:
      return nil
    }
  }

  /// The id a fork is given where the CLI takes one (Grok), else "".
  public static func forkID(_ d: HarnessDriver) -> String { d == .grok ? UUID().uuidString.lowercased() : "" }

  // MARK: OpenCode 2's shared service (`opencode api`, its own client for the running service)

  /// The service is up when `opencode service status` prints its address ("stopped" otherwise).
  public static func openCodeServiceUp(_ output: String) -> Bool {
    output.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("http://127.0.0.1:") }
  }
  /// OpenCode's session ids, which go into a request's path.
  public static func openCodeID(_ id: String) -> Bool {
    id.hasPrefix("ses_") && id.count <= 100 && id.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_")).contains)
  }
  public static func openCodeGet(_ id: String) -> [String]? {
    openCodeID(id) ? ["api", "session.get", "--param", "sessionID=" + id] : nil
  }
  public static let openCodeActive = ["api", "session.active"]
  /// The sessions working now, from `session.active`: `{"data":{"ses_…":{"type":"running"}}}`.
  public static func openCodeRunning(_ output: String) -> Set<String> {
    guard let start = output.firstIndex(of: "{"),
      let object = try? JSONSerialization.jsonObject(with: Data(output[start...].utf8)) as? [String: Any],
      let data = object["data"] as? [String: Any]
    else { return [] }
    return Set(data.keys)
  }
  /// One message into the session; the service answers once it is in the inbox.
  public static func openCodePrompt(_ id: String, text: String, delivery: Delivery) -> [String]? {
    guard openCodeID(id),
      let body = try? JSONSerialization.data(withJSONObject: ["text": text, "delivery": delivery.rawValue], options: [.sortedKeys]),
      let json = String(data: body, encoding: .utf8)
    else { return nil }
    return ["api", "session.prompt", "--param", "sessionID=" + id, "--data", json]
  }
  /// Ends when the session's agent stops running in the service.
  public static func openCodeWait(_ id: String) -> [String]? {
    openCodeID(id) ? ["api", "experimental.session.wait", "--param", "sessionID=" + id] : nil
  }
  public static func openCodeMessages(_ id: String) -> [String]? {
    openCodeID(id) ? ["api", "session.message.list", "--param", "sessionID=" + id] : nil
  }
  /// The newest assistant message's words from `session.message.list` (newest first; reasoning
  /// and tool parts left out). Nil when it has none.
  public static func openCodeLastReply(_ output: String) -> String? {
    guard let start = output.firstIndex(of: "{"),
      let object = try? JSONSerialization.jsonObject(with: Data(output[start...].utf8)) as? [String: Any],
      let messages = object["data"] as? [[String: Any]]
    else { return nil }
    for message in messages where message["type"] as? String == "assistant" {
      let parts = (message["content"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "text" }
      let text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
      if !text.isEmpty { return text }
    }
    return nil
  }
  /// The prompt was taken: the service echoes the inbox item.
  public static func openCodeQueued(_ output: String) -> Bool {
    guard let start = output.firstIndex(of: "{"),
      let object = try? JSONSerialization.jsonObject(with: Data(output[start...].utf8)) as? [String: Any],
      let data = object["data"] as? [String: Any]
    else { return false }
    return data["id"] is String && data["type"] as? String == "user"
  }

  /// Claude Code's `--output-format json` result: the reply and the session it went on in.
  public static func claudeResult(_ output: String) -> (reply: String, session: String?)? {
    // Its JSON is the last line; anything before it is a warning.
    guard let line = output.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
      let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
    else { return nil }
    return ((object["result"] as? String) ?? "", object["session_id"] as? String)
  }
}
