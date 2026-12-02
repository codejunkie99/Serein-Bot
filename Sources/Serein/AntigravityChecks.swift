#if DEBUG
import Foundation
import SQLite3
import SereinCore

/// Antigravity is read only: its chat index gives the Agents list its past chats and the running
/// list its working ones; it is never offered as an app to set up or run.
func checkAntigravitySessions() {
  func check(_ value: Bool, _ message: String) {
    if !value { fatalError("Antigravity sessions: " + message) }
  }
  let fm = FileManager.default
  let home = fm.temporaryDirectory.appendingPathComponent("serein-antigravity-" + UUID().uuidString).path
  defer { try? fm.removeItem(atPath: home) }
  let roots = SessionHistory.Roots(home: home)
  try! fm.createDirectory(atPath: (roots.antigravityDB as NSString).deletingLastPathComponent, withIntermediateDirectories: true)

  // The columns Antigravity 2.37 writes that Serein reads, with its own values.
  var db: OpaquePointer?
  check(sqlite3_open(roots.antigravityDB, &db) == SQLITE_OK, "fixture opens")
  let sql = """
    PRAGMA journal_mode = WAL;
    CREATE TABLE conversation_summaries (conversation_id text, title text NOT NULL DEFAULT "", preview text NOT NULL DEFAULT "",
      step_count integer NOT NULL DEFAULT 0, last_modified_time datetime NOT NULL, workspace_uris text NOT NULL,
      status text NOT NULL DEFAULT "", parent_conversation_id text NOT NULL DEFAULT "", killed numeric NOT NULL DEFAULT false,
      PRIMARY KEY (conversation_id));
    INSERT INTO conversation_summaries VALUES
      ('idle', 'Shader Lighting', '', 12, '2026-11-21 21:47:28.776582+00:00', '["file:///Users/someone/My%20Game"]', 'CASCADE_RUN_STATUS_IDLE', '', 0),
      ('busy', '', 'Fix the map object', 4, '2026-11-22 08:00:00.5+00:00', '[]', 'CASCADE_RUN_STATUS_RUNNING', '', 0),
      ('parent', 'Parent chat', '', 9, '2026-11-22 09:00:00+00:00', '["file:///tmp/p"]', 'CASCADE_RUN_STATUS_IDLE', '', 0),
      ('helper', 'Helper', '', 3, '2026-11-22 09:01:00+00:00', '["file:///tmp/p"]', 'CASCADE_RUN_STATUS_BUSY', 'parent', 0),
      ('empty', 'Nothing yet', '', 0, '2026-11-22 10:00:00+00:00', '[]', 'CASCADE_RUN_STATUS_IDLE', '', 0),
      ('stopped', 'Stopped', '', 5, '2026-11-22 11:00:00+00:00', '[]', 'CASCADE_RUN_STATUS_RUNNING', '', 1),
      ('nameless', '', '', 2, '2026-11-22 12:00:00+00:00', '', 'CASCADE_RUN_STATUS_IDLE', '', 0);
    """
  check(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "fixture fills")
  sqlite3_close(db)

  // Past chats.
  check(SessionHistory.source(roots.antigravityDB, roots: roots)?.driver == .antigravity, "the index is a source")
  check(SessionHistory.source(roots.antigravityDB + "-wal", roots: roots)?.source == roots.antigravityDB, "its log counts as the index")
  check(SessionHistory.source((roots.antigravityDB as NSString).deletingLastPathComponent + "/conversations/x.db", roots: roots) == nil,
        "a chat's own steps are not a source")
  check(roots.folders.contains((roots.antigravityDB as NSString).deletingLastPathComponent), "its folder is watched")
  var history = SessionHistory()
  history.refresh(nil, roots: roots, known: [], hidden: [])
  let past = Dictionary(uniqueKeysWithValues: history.sessions.filter { $0.provider == "antigravity" }.map { ($0.id, $0) })
  check(Set(past.keys) == ["idle", "busy", "parent", "nameless"], "top-level chats with steps, not helpers, empty or stopped ones: \(past.keys.sorted())")
  check(past["idle"]?.cwd == "/Users/someone/My Game", "the folder is the first workspace, decoded")
  check(past["idle"]?.title == "Shader Lighting" && past["busy"]?.title == "Fix the map object" && past["nameless"]?.title == "Antigravity chat",
        "Antigravity's title, else the preview, else a name")
  check(past["idle"]?.date == Date(timeIntervalSince1970: 1_795_297_648), "the date is the chat's last change")
  check(past["busy"]?.cwd == "", "a chat with no workspace has no folder")

  // Working chats, from the app's server.
  let server = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
  let process = HarnessProcess(pid: 4242, parent: 1, executable: server, arguments: [server], startedAt: Date())
  check(HarnessProcessDiscovery.driver(process) == .antigravity, "the app's server is Antigravity")
  check(HarnessProcessDiscovery.driver(HarnessProcess(pid: 1, parent: 1, executable: server, arguments: [server, "agentapi"])) == nil,
        "its agentapi helper is not")
  check(HarnessProcessDiscovery.driver(HarnessProcess(pid: 1, parent: 1, executable: "/opt/other/bin/language_server")) == nil,
        "another app's language server is not")
  let live = Dictionary(uniqueKeysWithValues: ExternalSessionReader.antigravitySessions(process, home: home).map { ($0.id, $0) })
  check(Set(live.keys) == ["antigravity:busy", "antigravity:parent"], "running chats and chats whose helper runs: \(live.keys.sorted())")
  check(live.values.allSatisfy { $0.state == .running && $0.pid == 4242 && $0.driver == .antigravity }, "working, in the server's process")
  check(live["antigravity:parent"]?.cwd == "/tmp/p" && live["antigravity:busy"]?.title == "Fix the map object", "folder and title as in the list")
  var reader = ExternalSessionReader()
  check(Set(reader.snapshot(processes: [process], home: home).map(\.id)) == Set(live.keys), "the scan lists them")

  // Read only: never offered to set up, sign in to or run.
  check(!HarnessDriver.allCases.contains(.antigravity) && HarnessDriver.watched.contains(.antigravity), "listed, not run")
  check(HarnessDriver(rawValue: "antigravity") == .antigravity, "stored chats map back to it")
  check(HarnessDriver.antigravity.readOnly && HarnessDriver.antigravity.signInCommand == nil, "no sign-in")
  check(HarnessCommands.resume(.antigravity, id: "idle", file: nil, folder: "/tmp") == nil, "no terminal command opens its chats")
  check(HarnessSettings().instances.allSatisfy { $0.driver != .antigravity }, "Settings has no Antigravity row")
}
#endif
