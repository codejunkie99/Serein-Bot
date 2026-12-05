import Foundation

/// L0 Protocol Elevation: routes tasks to deterministic protocol channels (native Mail/Notes/
/// Calendar/Reminders/Contacts connectors, allowlisted URL schemes, Chromium/Electron CDP DOM,
/// built-in browser `repl`, or shell/CLI) before touching desktop pixels.
public enum ProtocolElevation {
  public struct Request: Sendable {
    public var intent: String
    public var app: String?
    public var url: String?
    public var activeConnectors: Set<String>
    public var localCDPPort: Int?
    public var allowShell: Bool

    public init(
      intent: String,
      app: String? = nil,
      url: String? = nil,
      activeConnectors: Set<String> = [],
      localCDPPort: Int? = nil,
      allowShell: Bool = false
    ) {
      self.intent = intent
      self.app = app
      self.url = url
      self.activeConnectors = activeConnectors
      self.localCDPPort = localCDPPort
      self.allowShell = allowShell
    }
  }

  public enum Route: Equatable, Sendable {
    case nativeConnector(tool: String, reason: String)
    case urlScheme(url: String, scheme: String)
    case cdpDom(endpoint: String, app: String)
    case browserRepl(url: String)
    case shell(hint: String)
  }

  public struct Plan: Equatable, Sendable {
    public var route: Route
    public var tier: DesktopTier
    public var estimatedMs: Int

    public init(route: Route, tier: DesktopTier = .l0Protocol, estimatedMs: Int = 10) {
      self.route = route
      self.tier = tier
      self.estimatedMs = estimatedMs
    }
  }

  /// Strictly allowlisted URL schemes for L0 elevation. Blocks `javascript:`, `file:`, `data:`, etc.
  public static let allowedURLSchemes: Set<String> = [
    "https", "http", "mailto", "tel", "facetime", "shortcuts",
    "x-apple.systempreferences", "obsidian", "vscode", "slack", "linear", "notion",
  ]

  public static let cdpApps: Set<String> = [
    "google chrome", "chrome", "chromium", "arc", "brave browser", "brave",
    "microsoft edge", "slack", "notion", "discord", "visual studio code", "code", "cursor",
  ]

  private static let connectorRules: [(keywords: [String], connector: String, tool: String)] = [
    (["calendar", "event", "meeting", "schedule"], "calendar", "calendar_list"),
    (["reminder", "todo", "to-do"], "reminders", "reminder_list_apple"),
    (["contact", "phone number", "email address"], "contacts", "contacts_find"),
    (["note", "notes"], "notes", "notes_search"),
    (["mail", "email", "inbox"], "mail", "mail_search"),
    (["message", "imessage", "sms", "text message"], "messages", "messages_recent"),
  ]

  /// Returns an L0 Plan if the request can bypass GUI pixels safely, or `nil` to fall through to L1.
  public static func route(_ req: Request) -> Plan? {
    let lowerIntent = req.intent.lowercased()
    let lowerApp = (req.app ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    // 1. Native macOS connectors (Calendar, Reminders, Contacts, Notes, Mail, Messages)
    for rule in connectorRules {
      if req.activeConnectors.contains(rule.connector),
         rule.keywords.contains(where: { lowerIntent.contains($0) }) || lowerApp == rule.connector
      {
        return Plan(route: .nativeConnector(tool: rule.tool, reason: "Native \(rule.connector) connector"), estimatedMs: 8)
      }
    }

    // 2. Allowlisted URL schemes (reject dangerous schemes and shell metacharacters)
    if let rawURL = req.url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty,
       let parsed = URL(string: rawURL),
       let scheme = parsed.scheme?.lowercased(),
       allowedURLSchemes.contains(scheme),
       !rawURL.contains("`"), !rawURL.contains("$("), !rawURL.contains("\n")
    {
      if scheme == "https" || scheme == "http" {
        return Plan(route: .browserRepl(url: rawURL), estimatedMs: 12)
      }
      return Plan(route: .urlScheme(url: rawURL, scheme: scheme), estimatedMs: 10)
    }

    // 3. Chromium / Electron local loopback CDP DOM
    if let port = req.localCDPPort, (1024...65535).contains(port), cdpApps.contains(lowerApp) {
      return Plan(route: .cdpDom(endpoint: "http://127.0.0.1:\(port)", app: req.app ?? lowerApp), estimatedMs: 10)
    }

    // 4. Direct shell / CLI when explicitly permitted
    if req.allowShell,
       ["git ", "ls ", "find ", "grep ", "rg ", "curl ", "python3 ", "swift ", "defaults "].contains(where: { lowerIntent.contains($0) })
    {
      return Plan(route: .shell(hint: "Direct shell command"), estimatedMs: 15)
    }

    return nil
  }
}
