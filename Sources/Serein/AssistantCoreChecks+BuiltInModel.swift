#if DEBUG
import Foundation
import SereinCore
@testable import SereinEngines

/// Serein's built-in model (BuiltInModel, BuiltInModelHost): its pins, its provider row, the
/// server's arguments and when it may stand in. Nothing is downloaded or started.
extension AssistantCoreChecks {
  static func builtInModel(_ check: Check) throws {
    try check(
      BuiltInModel.source.host == "huggingface.co" && BuiltInModel.source.lastPathComponent == BuiltInModel.fileName
        && BuiltInModel.source.path.contains("/resolve/24198a3d288997af9fd7f09c54c84535396f7e77/")
        && BuiltInModel.sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil && BuiltInModel.bytes > 4 << 30,
      "The model download is pinned to one revision, one length and one checksum")
    try check(SpeechModel.mayFollow(URL(string: "https://cas-bridge.xethub.hf.co/x")!)
      && !SpeechModel.mayFollow(URL(string: "http://huggingface.co/x")!)
      && !SpeechModel.mayFollow(URL(string: "https://example.com/x")!),
      "Only Hugging Face's own https hosts are followed")
    try check(BuiltInModel.Server.archiveSHA256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
      && BuiltInModel.Server.archive == "llama-\(BuiltInModel.Server.tag)-bin-macos-arm64.tar.gz",
      "The bundled server is one pinned llama.cpp release")

    let rows = ProviderTable.entries.filter { $0.id == BuiltInModel.connectionID }
    try check(rows.count == 1, "The built-in model has exactly one provider row")
    let row = rows[0]
    try check(row.section == .local && row.keyless && row.wire == .openai && row.localPort == BuiltInModel.port
      && row.baseURL == "http://127.0.0.1:\(BuiltInModel.port)/v1",
      "Its row is a keyless local OpenAI-compatible server on its own port")
    try check(ProviderTable.entries.filter { $0.localPort == BuiltInModel.port }.count == 1,
      "No other local row shares its port")
    try check(ProviderAddress.syntax(row.baseURL, place: .thisMac, keyless: true) == nil, "Its address passes the local address rules")
    try check(BuiltInModel.modelID == "serein-builtin/qwen3-8b-abliterated", "A run picks it by connection and alias")
    try check(BuiltInModel.displayName == "Qwen3-8B-abliterated", "It is shown by the model's own name")
    let told = { (model: String) in DirectHTTPSession.system("Rules.", connection: BuiltInModel.connectionID, model: model) }
    try check(told(BuiltInModel.standard.alias).hasPrefix(BuiltInModel.standard.identity) && told(BuiltInModel.standard.alias).hasSuffix("Rules.")
      && told(BuiltInModel.large.modelID).hasPrefix(BuiltInModel.large.identity)
      && BuiltInModel.standard.identity.contains("Qwen3-8B-abliterated") && BuiltInModel.large.identity.contains("Qwen3.8-27B-abliterated")
      && DirectHTTPSession.system("Rules.", connection: "openrouter", model: BuiltInModel.large.alias) == "Rules.",
      "Asked which model it is, each built-in model is told its own name; no other connection's instructions change")
    try check(BuiltInModel.all.map(\.alias) == ["qwen3-8b-abliterated", "qwen3.8-27b-abliterated"]
      && Set(BuiltInModel.all.map(\.modelID)).count == 2 && Set(BuiltInModel.all.map(\.fileName)).count == 2
      && BuiltInModel.all.allSatisfy { $0.source.lastPathComponent == $0.fileName && $0.source.path.contains("/resolve/")
        && $0.source.host == "huggingface.co" && $0.sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil },
      "Two built-in models, each pinned to one revision, one file and one checksum")
    try check(BuiltInModel.model(BuiltInModel.large.modelID) == BuiltInModel.large && BuiltInModel.model("serein-ollama/qwen3") == nil
      && BuiltInModel.model(BuiltInModel.modelID) == BuiltInModel.standard,
      "A run's model id names which built-in model it is, and no other")
    try check(BuiltInModel.large.refusal(arm64: true, memory: 16 << 30) != nil && BuiltInModel.large.refusal(arm64: true, memory: 32 << 30) == nil
      && BuiltInModel.standard.refusal(arm64: true, memory: 16 << 30) == nil,
      "A 16 GB Mac runs the 8B but not the 27B; 32 GB runs both")
    try check(BuiltInModel.arguments(model: "/l.gguf", serving: BuiltInModel.large).contains(BuiltInModel.large.alias)
      && BuiltInModel.waiting(share: 0.5, model: BuiltInModel.large) == "Downloading Serein's built-in model (17 GB, once): 50%…",
      "The 27B is served under its own alias, and its download says its own size")
    try check(AgentModel.keepsBuiltIn(.opencode, BuiltInModel.large.modelID, usable: true),
      "A turn on the 27B stays on it too")
    var connected = ProviderConnection(entry: row, baseURL: row.baseURL, models: [BuiltInModel.alias])
    connected.directHTTP = true
    try check(ProviderRun.connection(forModel: BuiltInModel.modelID, wire: .openai, in: [connected])?.id == BuiltInModel.connectionID,
      "A run on its model id finds its connection")
    try check(connected.openCodeID + "/" + BuiltInModel.alias == BuiltInModel.modelID, "Its model id is the one OpenCode's route spells")
    connected.enabled = false
    try check(ProviderRun.connection(forModel: BuiltInModel.modelID, wire: .openai, in: [connected]) == nil,
      "Turned off, no run finds it")

    let args = BuiltInModel.arguments(model: "/m.gguf")
    func value(_ flag: String) -> String? { args.firstIndex(of: flag).map { args[$0 + 1] } }
    try check(value("--host") == "127.0.0.1" && value("--port") == String(BuiltInModel.port),
      "The server listens on this Mac only")
    try check(value("--model") == "/m.gguf" && value("--alias") == BuiltInModel.alias && args.contains("--jinja"),
      "The server lists the model by its alias and uses its own chat template, for tool calls")
    try check(args.contains("--no-webui"), "The server's own chat page is off")

    try check(DirectHTTPSession.finishSummary(#"{"outcome":"done","summary":" TASK OK "}"#) == "TASK OK"
      && DirectHTTPSession.finishSummary(#"{"outcome":"done","summary":"  "}"#) == nil
      && DirectHTTPSession.finishSummary(#"{"outcome":"done"}"#) == nil && DirectHTTPSession.finishSummary("not json") == nil,
      "A turn that only finished shows its finish summary; an empty or missing one shows nothing")
    try check(AgentModel.keepsBuiltIn(.opencode, BuiltInModel.modelID, usable: true),
      "A turn on the built-in model stays on it: no other AI app stands in while its server is not up yet")
    try check(!AgentModel.keepsBuiltIn(.opencode, BuiltInModel.modelID, usable: false)
      && !AgentModel.keepsBuiltIn(.opencode, "serein-ollama/llama3.2", usable: true)
      && !AgentModel.keepsBuiltIn(.claude, BuiltInModel.modelID, usable: true),
      "Turned off or removed, or any other model, the stand-in rule is as before")
    try check(BuiltInModel.refusal(arm64: false, memory: 64 << 30) != nil, "Intel Macs get no built-in model")
    try check(BuiltInModel.refusal(arm64: true, memory: 8 << 30) != nil, "An 8 GB Mac gets no built-in model")
    try check(BuiltInModel.refusal(arm64: true, memory: 16 << 30) == nil, "A 16 GB Apple silicon Mac runs it")
    try check(BuiltInModel.waiting(share: 0.426) == "Downloading Serein's built-in model (5 GB, once): 42%…"
      && BuiltInModel.waiting(share: nil) == "Starting Serein's built-in model…",
      "The chat shows the download's share, then the start")
  }
}
#endif
