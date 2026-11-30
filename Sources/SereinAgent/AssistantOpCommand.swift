import Foundation
import SereinCore

enum AssistantOpCommand {
  static let usage = """
    serein-agent assistant <subcommand>:
      assistant set-job <assistant-id> <job>
      assistant set-instructions <assistant-id> [--append|--replace|--clear] <text>
      assistant set-proactive <assistant-id> <off|light|jarvis|always>
      assistant set-model <assistant-id> <model>
      assistant set-device <assistant-id> <device-id|none>
      assistant memory-add <assistant-id> <text>
      assistant memory-forget <assistant-id> <record-id>
      assistant op <assistant-id> '<json>'
    """

  static func main(_ args: [String]) -> Never {
    var rest = args
    guard let sub = rest.first else {
      print(usage)
      exit(0)
    }
    rest.removeFirst()

    func need(_ count: Int) -> [String] {
      guard rest.count >= count else { fail(usage) }
      return rest
    }

    let assistantID: String
    let op: AssistantOp
    switch sub {
    case "set-job":
      let a = need(2)
      assistantID = a[0]
      op = .setJob(a.dropFirst().joined(separator: " "))
    case "set-instructions":
      let a = need(1)
      assistantID = a[0]
      let tail = Array(a.dropFirst())
      if tail.first == "--clear" {
        op = .setInstructions(.clear)
      } else if tail.first == "--append" {
        op = .setInstructions(.append(tail.dropFirst().joined(separator: " ")))
      } else if tail.first == "--replace" {
        op = .setInstructions(.replace(tail.dropFirst().joined(separator: " ")))
      } else {
        guard !tail.isEmpty else { fail(usage) }
        op = .setInstructions(.replace(tail.joined(separator: " ")))
      }
    case "set-proactive":
      let a = need(2)
      assistantID = a[0]
      guard let level = ProactiveLevel(rawValue: a[1].lowercased()) else {
        fail("Proactive level must be one of: off, light, jarvis, always")
      }
      op = .setProactive(level)
    case "set-model":
      let a = need(2)
      assistantID = a[0]
      op = .setModel(a.dropFirst().joined(separator: " "))
    case "set-device":
      let a = need(2)
      assistantID = a[0]
      let dev = a[1]
      op = .setDevice(dev.lowercased() == "none" ? nil : dev)
    case "memory-add":
      let a = need(2)
      assistantID = a[0]
      op = .memory(.add(text: a.dropFirst().joined(separator: " ")))
    case "memory-forget":
      let a = need(2)
      assistantID = a[0]
      op = .memory(.forget(id: a[1]))
    case "op":
      let a = need(2)
      assistantID = a[0]
      let raw = a.dropFirst().joined(separator: " ")
      guard let decoded = try? JSONDecoder().decode(AssistantOp.self, from: Data(raw.utf8)) else {
        fail("Invalid AssistantOp JSON")
      }
      op = decoded
    default:
      fail(usage)
    }

    guard let data = try? JSONEncoder().encode(op),
          let payload = try? JSONSerialization.jsonObject(with: data)
    else {
      fail("Could not encode AssistantOp")
    }
    let result = request([
      "op": "assistant_op",
      "token": token(),
      "assistant": assistantID,
      "payload": payload,
    ])
    emit(result)
    exit(result["error"] == nil ? 0 : 1)
  }
}
