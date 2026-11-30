import Foundation
import SereinCore

/// One peer discovered from `tailscale status --json`.
public struct TailscalePeer: Codable, Equatable, Hashable, Sendable, Identifiable {
  public var id: String
  public var hostName: String
  public var dnsName: String
  public var tailscaleIPs: [String]
  public var os: String?
  public var online: Bool

  public init(
    id: String,
    hostName: String,
    dnsName: String,
    tailscaleIPs: [String],
    os: String? = nil,
    online: Bool
  ) {
    self.id = id
    self.hostName = hostName
    self.dnsName = dnsName
    self.tailscaleIPs = tailscaleIPs
    self.os = os
    self.online = online
  }

  /// Best SSH destination for this peer: MagicDNS name (without trailing dot), first IP, or hostname.
  public var preferredHost: String {
    let trimmedDNS = dnsName.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    if !trimmedDNS.isEmpty { return trimmedDNS }
    if let firstIP = tailscaleIPs.first, !firstIP.isEmpty { return firstIP }
    return hostName
  }
}

/// Discovers Tailscale peers via `tailscale status --json` without requiring a running daemon in tests.
public enum TailscaleDiscovery {
  private static let candidatePaths = [
    "/usr/local/bin/tailscale",
    "/opt/homebrew/bin/tailscale",
    "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
  ]

  public static func parse(jsonData: Data) -> [TailscalePeer] {
    guard let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
      let peers = root["Peer"] as? [String: [String: Any]]
    else { return [] }

    var out: [TailscalePeer] = []
    for (key, info) in peers {
      let id = (info["ID"] as? String) ?? key
      let hostName = (info["HostName"] as? String) ?? ""
      let dnsName = (info["DNSName"] as? String) ?? ""
      let ips = info["TailscaleIPs"] as? [String] ?? []
      let os = info["OS"] as? String
      let online = info["Online"] as? Bool ?? false
      guard !hostName.isEmpty || !dnsName.isEmpty || !ips.isEmpty else { continue }
      out.append(TailscalePeer(
        id: id,
        hostName: hostName,
        dnsName: dnsName,
        tailscaleIPs: ips,
        os: os,
        online: online
      ))
    }
    return out.sorted { lhs, rhs in
      if lhs.online != rhs.online { return lhs.online && !rhs.online }
      return lhs.hostName.localizedCaseInsensitiveCompare(rhs.hostName) == .orderedAscending
    }
  }

  public static func discover(timeout: TimeInterval = 3) async -> [TailscalePeer] {
    guard let binary = candidatePaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
      return []
    }
    return await Task.detached(priority: .utility) {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: binary)
      process.arguments = ["status", "--json"]
      let stdout = Pipe()
      process.standardOutput = stdout
      process.standardError = FileHandle.nullDevice
      do {
        try process.run()
      } catch {
        return []
      }
      let deadline = Date().addingTimeInterval(timeout)
      while process.isRunning && Date() < deadline {
        usleep(50_000)
      }
      if process.isRunning {
        process.terminate()
        return []
      }
      guard process.terminationStatus == 0 else { return [] }
      let data = stdout.fileHandleForReading.readDataToEndOfFile()
      return parse(jsonData: data)
    }.value
  }
}

/// Output of one command executed on a device.
public struct ShellExecResult: Equatable, Sendable {
  public var exitCode: Int
  public var stdout: String
  public var stderr: String

  public init(exitCode: Int, stdout: String, stderr: String = "") {
    self.exitCode = exitCode
    self.stdout = stdout
    self.stderr = stderr
  }
}

/// Result of the mandatory `device_probe` check (`echo serein_ok && uname -sm` + temp file round-trip).
public struct DeviceProbeResult: Codable, Equatable, Sendable {
  public var ok: Bool
  public var osSummary: String
  public var roundTripVerified: Bool
  public var attempts: Int
  public var detail: String

  public init(
    ok: Bool,
    osSummary: String,
    roundTripVerified: Bool,
    attempts: Int,
    detail: String
  ) {
    self.ok = ok
    self.osSummary = osSummary
    self.roundTripVerified = roundTripVerified
    self.attempts = attempts
    self.detail = detail
  }

  /// Standard probe shell command executed on every new or reconnected device.
  /// Contains no backslashes so it passes `SSHInvocation.remote` quoting rules cleanly.
  public static let command =
    "echo serein_ok && uname -sm && _t=$(mktemp) && echo serein_probe_ok > \"$_t\" && cat \"$_t\" && rm -f \"$_t\""

  /// Parses stdout from `DeviceProbeResult.command`.
  public static func evaluate(stdout: String, exitCode: Int, attempts: Int) -> DeviceProbeResult {
    let lines = stdout
      .split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    let hasMarker = lines.contains("serein_ok")
    let hasRoundTrip = lines.contains("serein_probe_ok")
    let osLine = lines.first(where: { $0 != "serein_ok" && $0 != "serein_probe_ok" }) ?? "unknown"
    let ok = exitCode == 0 && hasMarker && hasRoundTrip
    let detail = ok ? "Verified (\(osLine))" : "Probe failed (exit \(exitCode), marker=\(hasMarker), roundTrip=\(hasRoundTrip))"
    return DeviceProbeResult(
      ok: ok,
      osSummary: osLine,
      roundTripVerified: hasRoundTrip,
      attempts: attempts,
      detail: detail
    )
  }
}

/// Executes commands and probes on unlimited named SSH hosts (Rung 2), reusing `SSHInvocation`
/// and `SSHStream` without tying hosts to `assistantID`.
final class ShellTransport {
  static let shared = ShellTransport()

  func sshAliases() -> [String] {
    SSHAliasFile.load()
  }

  func knownHostsURL(in root: URL) -> URL {
    let dir = root.appendingPathComponent(DeviceRegistry.folderName, isDirectory: true)
    try? FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
    )
    let file = dir.appendingPathComponent("known_hosts")
    if !FileManager.default.fileExists(atPath: file.path) {
      FileManager.default.createFile(atPath: file.path, contents: Data(), attributes: [.posixPermissions: 0o600])
    }
    return file
  }

  func hostAlias(for deviceID: String) -> String {
    let clean = deviceID.lowercased().replacingOccurrences(
      of: "[^a-z0-9-]+", with: "-", options: .regularExpression
    ).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    let suffix = String((clean.isEmpty ? "host" : clean).prefix(56))
    return "serein-\(suffix)"
  }

  func sshTarget(for device: Device) throws -> SSHTarget {
    switch device.target {
    case .shell(let destination, let port, let hostAlias):
      let raw: String
      if let hostAlias, !hostAlias.isEmpty {
        raw = hostAlias
      } else if let port, !destination.contains(":") {
        raw = "\(destination):\(port)"
      } else {
        raw = destination
      }
      guard let parsed = SSHTarget.parse(raw) else {
        throw SereinError.invalid("Invalid SSH target '\(raw)' for device '\(device.name)'.")
      }
      return parsed
    case .restSpec(_, _, let sshHost):
      guard let sshHost, let parsed = SSHTarget.parse(sshHost) else {
        throw SereinError.invalid("Device '\(device.name)' has no valid SSH host.")
      }
      return parsed
    default:
      throw SereinError.invalid("Device '\(device.name)' does not use SSH shell transport.")
    }
  }

  /// Deterministic Docker container name for `ssh-container` isolated SSH devices.
  static func containerName(for deviceID: String) -> String {
    let clean = deviceID.lowercased().replacingOccurrences(
      of: "[^a-z0-9-]+", with: "-", options: .regularExpression
    ).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    let suffix = clean.isEmpty ? "default" : String(clean.prefix(40))
    return "serein-\(suffix)"
  }

  /// Wraps `command` (with optional `cwd`) for direct SSH execution or isolated remote Docker
  /// container execution when `device.providerID == "ssh-container"`. Never emits backslashes so
  /// the wrapped shell string stays compatible with `SSHInvocation.remote`.
  static func wrappedCommand(for device: Device, command: String, cwd: String? = nil) -> String {
    let baseCommand: String
    if let cwd, !cwd.isEmpty {
      let quotedCwd = "'" + cwd.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
      baseCommand = "cd \(quotedCwd) && \(command)"
    } else {
      baseCommand = command
    }
    guard device.providerID == "ssh-container" else { return baseCommand }
    let name = containerName(for: device.id)
    let b64 = Data(baseCommand.utf8).base64EncodedString()
    return "command -v docker >/dev/null 2>&1 || { echo 'Isolated container mode requires Docker on the remote host.' >&2; exit 127; }; "
      + "docker inspect -f '{{.State.Running}}' \(name) 2>/dev/null | grep -q true || "
      + "(docker start \(name) >/dev/null 2>&1 || docker run -d --name \(name) --init alpine:3.20 sleep infinity >/dev/null); "
      + "docker exec \(name) sh -lc \"$(printf '%s' '\(b64)' | base64 -d)\""
  }

  func exec(
    device: Device,
    command: String,
    cwd: String? = nil,
    libraryRoot: URL,
    scanHostKey: Bool = false,
    timeout: TimeInterval = 30
  ) async throws -> ShellExecResult {
    let target = try sshTarget(for: device)
    let fullCommand = Self.wrappedCommand(for: device, command: command, cwd: cwd)
    guard let remote = SSHInvocation.remote(["sh", "-lc", fullCommand]) else {
      throw SereinError.invalid("Command contains characters unsupported by SSH shell quoting.")
    }
    let knownHosts = knownHostsURL(in: libraryRoot).path
    let alias = hostAlias(for: device.id)
    guard let args = SSHInvocation.arguments(
      target: target,
      hostAlias: alias,
      knownHosts: knownHosts,
      scan: scanHostKey,
      remote: remote
    ) else {
      throw SereinError.invalid("Could not build SSH arguments for device '\(device.name)'.")
    }

    return try await runSSH(arguments: args, timeout: timeout)
  }

  /// Pins a brand-new SSH device's host key into `devices/known_hosts` on first connection using
  /// an unauthenticated scratch scan (`scan: true`), matching `SSHLink.scan` + `SSHLink.store`.
  /// Never overwrites an already-pinned host key so subsequent key changes fail closed.
  func ensureHostKeyEnrolled(device: Device, libraryRoot: URL, timeout: TimeInterval = 15) async throws {
    let target = try sshTarget(for: device)
    let knownURL = knownHostsURL(in: libraryRoot)
    let alias = hostAlias(for: device.id)
    let existingText = SafeFileRead.regularFile(knownURL.path, limit: 4_000_000)
      .map { String(decoding: $0, as: UTF8.self) } ?? ""
    if SSHHostKeys.keys(in: existingText, host: alias).first != nil {
      return
    }
    let dir = knownURL.deletingLastPathComponent()
    let scratch = dir.appendingPathComponent("scan-\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: scratch.path, contents: Data(), attributes: [.posixPermissions: 0o600]) else {
      throw SereinError.invalid("Could not prepare host key scan file for device '\(device.name)'.")
    }
    defer { try? FileManager.default.removeItem(at: scratch) }
    guard let remote = SSHInvocation.remote(["true"]),
      let args = SSHInvocation.arguments(
        target: target,
        hostAlias: alias,
        knownHosts: scratch.path,
        scan: true,
        remote: remote
      )
    else {
      throw SereinError.invalid("Could not build SSH host key scan arguments for device '\(device.name)'.")
    }
    _ = try? await runSSH(arguments: args, timeout: timeout)
    let scannedText = SafeFileRead.regularFile(scratch.path, limit: 1_000_000)
      .map { String(decoding: $0, as: UTF8.self) } ?? ""
    guard let key = SSHHostKeys.keys(in: scannedText, host: alias).first else {
      throw SereinError.invalid("Could not verify SSH host key for \(target.destination).")
    }
    let updated = SSHHostKeys.replacing(existingText, host: alias, with: key)
    try Data(updated.utf8).write(to: knownURL, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: knownURL.path)
  }

  private func runSSH(arguments args: [String], timeout: TimeInterval) async throws -> ShellExecResult {
    return try await withCheckedThrowingContinuation { continuation in
      let lock = NSLock()
      var stdoutData = Data()
      var stderrLines: [String] = []
      var finished = false

      do {
        let stream = try SSHStream(
          arguments: args,
          onStdout: { chunk in
            lock.lock()
            stdoutData.append(chunk)
            lock.unlock()
          },
          onStderrLine: { line in
            lock.lock()
            stderrLines.append(line)
            lock.unlock()
          },
          onEnd: {}
        )
        Task {
          let code = await withTaskGroup(of: Int?.self) { group in
            group.addTask {
              await withTaskCancellationHandler {
                await stream.finished()
              } onCancel: {
                stream.close()
              }
            }
            group.addTask {
              try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
              return nil
            }
            let first = await group.next() ?? nil
            if first == nil { stream.close() }
            group.cancelAll()
            return first
          }
          lock.lock()
          guard !finished else { lock.unlock(); return }
          finished = true
          let out = String(decoding: stdoutData, as: UTF8.self)
          let err = stderrLines.joined(separator: "\n")
          lock.unlock()
          if let code {
            continuation.resume(returning: ShellExecResult(exitCode: code, stdout: out, stderr: err))
          } else {
            continuation.resume(throwing: SereinError.invalid("SSH command timed out after \(Int(timeout))s."))
          }
        }
      } catch {
        continuation.resume(throwing: error)
      }
    }
  }

  func probe(device: Device, libraryRoot: URL) async throws -> DeviceProbeResult {
    try await ensureHostKeyEnrolled(device: device, libraryRoot: libraryRoot, timeout: 15)
    let result = try await exec(device: device, command: DeviceProbeResult.command, libraryRoot: libraryRoot, timeout: 15)
    return DeviceProbeResult.evaluate(stdout: result.stdout, exitCode: result.exitCode, attempts: 1)
  }

  /// Deploys the bundled `serein-helper.py` to `~/.serein/serein-helper.py` on the remote host.
  func deployHelper(device: Device, libraryRoot: URL) async throws {
    guard let helperURL = Bundle.assets.url(forResource: "serein-helper", withExtension: "py", subdirectory: "Computer"),
      let helperData = try? Data(contentsOf: helperURL)
    else {
      throw SereinError.invalid("Bundled serein-helper.py could not be found.")
    }
    let b64 = helperData.base64EncodedString()
    let cmd = "mkdir -p \"$HOME/.serein\" && printf '%s' '\(b64)' | base64 -d > \"$HOME/.serein/serein-helper.py\" && chmod 700 \"$HOME/.serein/serein-helper.py\""
    let res = try await exec(device: device, command: cmd, libraryRoot: libraryRoot, timeout: 20)
    guard res.exitCode == 0 else {
      throw SereinError.invalid("Failed to deploy serein-helper.py (exit \(res.exitCode)): \(res.stderr)")
    }
  }
}
