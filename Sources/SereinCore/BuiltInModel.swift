import Foundation

/// The models Serein thinks with on this Mac, apart from any AI app, run by llama.cpp's
/// `llama-server` (bundled, `scripts/llama-server.sh`) on Metal and answering only on 127.0.0.1.
/// `standard` (Qwen3 8B, abliterated) is the one Serein falls back to before the person connects
/// any AI app; `large` (Qwen3.8 27B, abliterated) is picked by name on Macs with the memory for it.
/// Each is downloaded the first time a turn needs it (BuiltInModelHost). One server runs at a
/// time: a turn on the other model restarts it with that one.
public enum BuiltInModel {
  public struct Model: Equatable, Sendable {
    /// The id the server lists (`--alias`), the model's id on its connection.
    public let alias: String
    /// The name it is shown by (the picker, the composer's model pill): the model's own. The
    /// picker's row and the pill already say it is Serein's, with Serein's mark.
    public let displayName: String
    /// What it is, for the line that tells it who it is.
    public let about: String
    public let fileName: String
    public let bytes: Int64
    public let sha256: String
    /// Pinned to a revision, so the checksum is the only file this address can give.
    public let source: URL
    /// RAM below which it does not start.
    public let minimumMemory: UInt64
    /// Its download, as the chat says it.
    public let size: String

    /// The id a run picks it by on OpenCode's (direct) route: the connection's OpenCode id
    /// (`serein-<connection>`, ProviderConnection.openCodeID), then the model.
    public var modelID: String { "serein-" + BuiltInModel.connectionID + "/" + alias }
    /// Told to the model at the top of each turn's instructions, so asked which model it is, it
    /// can say: nothing else in a turn names it, and a model cannot know its own name.
    public var identity: String {
      "You are \(displayName), Serein's built-in model: \(about), run on this Mac by llama.cpp. Asked which model you are, say so."
    }
    /// Why this Mac cannot run it, or nil. Intel Macs get no bundled server; small ones not enough RAM.
    public func refusal(arm64: Bool, memory: UInt64) -> String? {
      if !arm64 { return "Serein's built-in model needs a Mac with Apple silicon. Connect an AI app in Settings › AI apps." }
      if memory < minimumMemory {
        return "\(displayName) needs at least \(minimumMemory >> 30) GB of memory. Connect an AI app in Settings › AI apps."
      }
      return nil
    }
  }

  /// Qwen3 8B with its refusals abliterated (huihui-ai), as mradermacher's Q4_K_M GGUF. Needs
  /// ~6 GB with its context.
  public static let standard = Model(
    alias: "qwen3-8b-abliterated", displayName: "Qwen3-8B-abliterated",
    about: "Qwen3 8B with its refusals abliterated",
    fileName: "Qwen3-8B-abliterated.Q4_K_M.gguf", bytes: 5_027_783_936,
    sha256: "13b309e6d941af001345c3f531ef401e2212e855f38ec81bdacb75d0bb5abecd",
    source: URL(
      string: "https://huggingface.co/mradermacher/Qwen3-8B-abliterated-GGUF/resolve/24198a3d288997af9fd7f09c54c84535396f7e77/"
        + "Qwen3-8B-abliterated.Q4_K_M.gguf")!,
    minimumMemory: 12 << 30, size: "5 GB")
  /// Qwen3.8 27B with its refusals abliterated (huihui-ai), its own Q4_K GGUF (stock llama.cpp,
  /// architecture `qwen35`; Apache-2.0). Needs ~20 GB with its context.
  public static let large = Model(
    alias: "qwen3.8-27b-abliterated", displayName: "Qwen3.8-27B-abliterated",
    about: "Qwen3.8 27B with its refusals abliterated",
    fileName: "Huihui-Qwen3.8-27B-abliterated-Q4_K.gguf", bytes: 16_810_714_400,
    sha256: "6c2c13cef89238c3604d756b07b3ef5fafebbd61095feb8553ff449c95e4c1c6",
    source: URL(
      string: "https://huggingface.co/huihui-ai/Huihui-Qwen3.8-27B-abliterated-GGUF/resolve/c4b90228246aef7ecc6cb2be9d80575a911a0f3a/"
        + "Huihui-Qwen3.8-27B-abliterated-Q4_K.gguf")!,
    minimumMemory: 32 << 30, size: "17 GB")
  /// In the picker's order.
  public static let all = [standard, large]
  /// The built-in model a run's model id (or the server's alias) names, or nil for any other model.
  public static func model(_ id: String) -> Model? { all.first { $0.modelID == id || $0.alias == id } }

  /// The provider row (ProviderTable) and connection id, shared by both models.
  public static let connectionID = "builtin"
  public static let name = "Serein built-in"
  /// A port no other local row uses; the server binds 127.0.0.1 only.
  public static let port = 39_281
  public static var baseURL: String { "http://127.0.0.1:\(port)/v1" }
  /// The context the server keeps per request; Qwen3 8B trained on 32K.
  public static let contextTokens = 32_768

  // The standard model's, as before there were two.
  public static var fileName: String { standard.fileName }
  public static var bytes: Int64 { standard.bytes }
  public static var sha256: String { standard.sha256 }
  public static var source: URL { standard.source }
  public static var alias: String { standard.alias }
  public static var displayName: String { standard.displayName }
  public static var identity: String { standard.identity }
  public static var modelID: String { standard.modelID }
  public static var minimumMemory: UInt64 { standard.minimumMemory }

  /// The pinned llama.cpp release whose `llama-server` the app carries (scripts/llama-server.sh).
  public enum Server {
    public static let tag = "b12919"
    public static let archive = "llama-b12919-bin-macos-arm64.tar.gz"
    public static let archiveSHA256 = "73687ab3e5030cde08ce557d118018913841cedefff9f077cc953372545e4d2c"
  }

  /// Serein's own copy, beside the speech model.
  public static func file(applicationSupport: URL, model: Model = standard) -> URL {
    applicationSupport.appendingPathComponent("Serein/Models").appendingPathComponent(model.fileName)
  }

  /// The server's arguments: local address only, the model's own chat template (tool calls need
  /// it), every layer on the graphics chip. Thinking stays on: with `--reasoning off` Qwen3 8B
  /// more often answered a plain request with a tool call and `finish` (measured with
  /// --verify-builtin-model), leaving the chat no reply.
  public static func arguments(model: String, serving: Model = standard) -> [String] {
    [
      "--model", model, "--alias", serving.alias, "--host", "127.0.0.1", "--port", String(port),
      "--ctx-size", String(contextTokens), "--n-gpu-layers", "999", "--jinja", "--flash-attn", "auto",
      "--no-webui",
    ]
  }

  /// Why this Mac cannot run the standard model, or nil.
  public static func refusal(arm64: Bool, memory: UInt64) -> String? {
    standard.refusal(arm64: arm64, memory: memory)
  }

  /// What the chat says while it gets ready.
  public static func waiting(share: Double?, model: Model = standard) -> String {
    guard let share else { return "Starting Serein's built-in model…" }
    return "Downloading Serein's built-in model (\(model.size), once): \(Int((share * 100).rounded(.down)))%…"
  }
}
