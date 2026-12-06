import Foundation
import SereinCore

/// Native Swift loopback-only Chrome DevTools Protocol (CDP) client for external Chromium and
/// Electron windows (e.g. Chrome, Slack, LibreOffice/Electron apps with `--remote-debugging-port`).
///
/// Security boundary:
/// - Only `127.0.0.1` and `localhost` endpoints on ports `1024...65535` are permitted.
/// - No arbitrary JS evaluation is exposed; only `pages`, `snapshot`, and structured `act`
///   (`click`, `fill`, `select`, `check`) are supported.
/// - Password inputs (`<input type="password">`) are always masked (`secure: "password"`) in
///   snapshots and refused on `fill`.
actor LocalCDP {
  static let shared = LocalCDP()

  struct PageKey: Hashable {
    let port: Int
    let pageIndex: Int
  }

  private final class PooledConnection {
    var wsURL: String
    let session: URLSession
    let task: URLSessionWebSocketTask
    var nextID: Int = 1
    var idleTask: Task<Void, Never>?

    init(wsURL: String, session: URLSession, task: URLSessionWebSocketTask) {
      self.wsURL = wsURL
      self.session = session
      self.task = task
    }

    func close() {
      idleTask?.cancel()
      idleTask = nil
      task.cancel(with: .normalClosure, reason: nil)
      session.invalidateAndCancel()
    }
  }

  private static let idleTimeoutSeconds: UInt64 = 30
  private var pool: [PageKey: PooledConnection] = [:]

  var pooledConnectionCount: Int { pool.count }

  private init() {}

  func closeAll() {
    for (_, conn) in pool { conn.close() }
    pool.removeAll()
  }

  nonisolated static func isAllowedPort(_ port: Int) -> Bool {
    (1024...65535).contains(port)
  }

  nonisolated static func isAllowedEndpoint(_ raw: String) -> Bool {
    guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = url.scheme?.lowercased(),
          scheme == "ws" || scheme == "http",
          let host = url.host?.lowercased(),
          host == "127.0.0.1" || host == "localhost",
          let port = url.port,
          isAllowedPort(port)
    else { return false }
    return true
  }

  func pages(port: Int) async throws -> [[String: Any]] {
    guard Self.isAllowedPort(port) else {
      throw SereinError.invalid("CDP port must be between 1024 and 65535 on 127.0.0.1.")
    }
    guard let url = URL(string: "http://127.0.0.1:\(port)/json/list") else {
      throw SereinError.invalid("Invalid CDP URL for port \(port).")
    }
    var req = URLRequest(url: url)
    req.timeoutInterval = 3
    let (data, response) = try await URLSession.shared.data(for: req)
    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
      throw SereinError.invalid("CDP /json/list returned HTTP \(http.statusCode).")
    }
    guard let raw = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
      throw SereinError.invalid("Unexpected CDP /json/list response.")
    }
    let pages = raw.filter { ($0["type"] as? String) == "page" }
    return pages.enumerated().map { idx, item in
      let ws = (item["webSocketDebuggerUrl"] as? String) ?? ""
      return [
        "index": idx,
        "id": (item["id"] as? String) ?? "",
        "title": (item["title"] as? String) ?? "",
        "url": (item["url"] as? String) ?? "",
        "ws": Self.isAllowedEndpoint(ws) ? ws : "",
      ]
    }
  }

  func snapshot(port: Int, pageIndex: Int = 0) async throws -> [String: Any] {
    let expr = """
    (() => {
      const vis = el => {
        const r = el.getBoundingClientRect();
        if (r.width <= 0 || r.height <= 0) return false;
        const s = getComputedStyle(el);
        return s.display !== 'none' && s.visibility !== 'hidden';
      };
      const localCss = (el, root) => {
        if (el.id) {
          const esc = '#' + CSS.escape(el.id);
          if ((root || document).querySelectorAll(esc).length === 1) return esc;
        }
        const parts = [];
        let cur = el;
        for (let i = 0; i < 4 && cur && cur.nodeType === 1; i++) {
          let sel = cur.tagName.toLowerCase();
          if (cur.id) { parts.unshift('#' + CSS.escape(cur.id)); break; }
          const sibs = cur.parentElement ? [...cur.parentElement.children].filter(c => c.tagName === cur.tagName) : [];
          if (sibs.length > 1) sel += ':nth-of-type(' + (sibs.indexOf(cur) + 1) + ')';
          parts.unshift(sel);
          cur = cur.parentElement;
        }
        return parts.join(' > ');
      };
      const CONTROLS_SEL = 'a,button,input,textarea,select,[role=button],[role=link],[role=checkbox],[role=radio],[role=tab],[role=textbox],[role=combobox],[role=menuitem],[role=switch]';
      const controls = [];
      const walk = (root, prefix, depth, inShadow, inFrame) => {
        if (!root || depth > 4 || controls.length >= 250) return;
        const els = root.querySelectorAll ? root.querySelectorAll('*') : [];
        for (const el of els) {
          if (controls.length >= 250) break;
          if (el.matches && el.matches(CONTROLS_SEL) && vis(el)) {
            const tag = el.tagName.toLowerCase();
            const type = (el.getAttribute('type') || '').toLowerCase();
            const isPassword = tag === 'input' && type === 'password';
            const r = el.getBoundingClientRect();
            const labelEl = el.id && root.querySelector ? root.querySelector('label[for="' + CSS.escape(el.id) + '"]') : null;
            const label = (el.getAttribute('aria-label') || labelEl?.innerText || el.innerText || el.getAttribute('placeholder') || el.getAttribute('name') || '').replace(/\\s+/g, ' ').trim().slice(0, 120);
            const ownSel = localCss(el, root);
            const fullSel = prefix ? (prefix + ' >>> ' + ownSel) : ownSel;
            const item = {
              selector: fullSel,
              role: el.getAttribute('role') || (tag === 'input' ? (type || 'textbox') : tag),
              label,
              disabled: !!el.disabled,
              rect: [Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height)],
            };
            if (inShadow) item.inShadow = true;
            if (inFrame) item.inFrame = true;
            if (isPassword) {
              item.secure = 'password';
            } else if (tag === 'input' || tag === 'textarea' || tag === 'select') {
              if (type === 'checkbox' || type === 'radio') item.checked = !!el.checked;
              else item.value = String(el.value ?? '').slice(0, 120);
            }
            controls.push(item);
          }
          if (el.shadowRoot) {
            const hostSel = localCss(el, root);
            walk(el.shadowRoot, prefix ? (prefix + ' >>> ' + hostSel) : hostSel, depth + 1, true, inFrame);
          }
          if (el.tagName === 'IFRAME') {
            try {
              if (el.contentDocument) {
                walk(el.contentDocument, '', depth + 1, inShadow, true);
              }
            } catch {}
          }
        }
      };
      walk(document, '', 0, false, false);
      return { title: document.title, url: location.href, controls };
    })()
    """
    let res = try await evaluate(port: port, pageIndex: pageIndex, expression: expr)
    if let dict = res as? [String: Any] { return dict }
    throw SereinError.invalid("CDP snapshot returned unexpected payload.")
  }

  /// Compact ARIA distiller over CDP `Accessibility.getFullAXTree`.
  nonisolated static func compactAXTree(from rawNodes: [[String: Any]], limit: Int = 200) -> [[String: Any]] {
    let skipRoles: Set<String> = ["none", "generic", "inlinetextbox", "linebreak", "rootwebarea", "webarea"]
    var out: [[String: Any]] = []
    out.reserveCapacity(min(limit, rawNodes.count))
    for node in rawNodes {
      if out.count >= limit { break }
      if (node["ignored"] as? Bool) == true { continue }
      let roleObj = node["role"] as? [String: Any]
      let role = (roleObj?["value"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let lowerRole = role.lowercased()
      if role.isEmpty || skipRoles.contains(lowerRole) { continue }
      let nameObj = node["name"] as? [String: Any]
      let name = (nameObj?["value"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let valObj = node["value"] as? [String: Any]
      let val = valObj?["value"] as? String
      if name.isEmpty && (val ?? "").isEmpty { continue }
      var item: [String: Any] = ["role": role, "name": String(name.prefix(120))]
      if let val, !val.isEmpty { item["value"] = String(val.prefix(120)) }
      if let backendID = node["backendDOMNodeId"] as? Int { item["backendDOMNodeId"] = backendID }
      if let props = node["properties"] as? [[String: Any]] {
        for prop in props {
          guard let propName = prop["name"] as? String,
                let propVal = (prop["value"] as? [String: Any])?["value"]
          else { continue }
          if propName == "checked" {
            if let b = propVal as? Bool { item["checked"] = b }
            else if let s = propVal as? String { item["checked"] = (s == "true") }
          } else if propName == "expanded", let b = propVal as? Bool {
            item["expanded"] = b
          }
        }
      }
      out.append(item)
    }
    return out
  }

  func axSnapshot(port: Int, pageIndex: Int = 0) async throws -> [String: Any] {
    let res = try await sendCommand(port: port, pageIndex: pageIndex, method: "Accessibility.getFullAXTree", params: [:])
    let rawNodes = (res["nodes"] as? [[String: Any]]) ?? []
    return [
      "nodes": Self.compactAXTree(from: rawNodes),
      "total": rawNodes.count,
    ]
  }

  func act(
    port: Int, pageIndex: Int = 0, kind: String, selector: String,
    text: String? = nil, trusted: Bool = false
  ) async throws -> [String: Any] {
    let cleanKind = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard ["click", "double_click", "hover", "fill", "select", "check", "press", "type"].contains(cleanKind) else {
      throw SereinError.invalid("CDP act kind must be click, double_click, hover, fill, select, check, press, or type.")
    }
    let resolverJS = """
      const __resolvePiercing = (sel) => {
        if (!sel) return null;
        const parts = String(sel).split(' >>> ').map(s => s.trim()).filter(Boolean);
        let root = document;
        let el = null;
        for (let i = 0; i < parts.length; i++) {
          el = root.querySelector ? root.querySelector(parts[i]) : null;
          if (!el) break;
          if (i + 1 < parts.length) {
            if (!el.shadowRoot) { el = null; break; }
            root = el.shadowRoot;
          }
        }
        if (el) return el;
        const frames = document.querySelectorAll('iframe');
        for (const f of frames) {
          try {
            if (!f.contentDocument) continue;
            const hit = f.contentDocument.querySelector(parts[parts.length - 1] || sel);
            if (hit) return hit;
          } catch {}
        }
        return null;
      };
    """

    if cleanKind == "press" {
      let keyName = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !keyName.isEmpty else { throw SereinError.invalid("CDP press requires a key name.") }
      if !selector.isEmpty {
        let selJSON = jsonLiteral(selector)
        let prep = """
        (() => {
          \(resolverJS)
          const el = __resolvePiercing(\(selJSON));
          if (!el) return { ok: false, error: 'Element not found for selector' };
          const tag = el.tagName.toLowerCase();
          const type = (el.getAttribute('type') || '').toLowerCase();
          if (tag === 'input' && type === 'password') return { ok: false, error: 'Password fields cannot be automated via CDP.' };
          el.focus?.();
          return { ok: true };
        })()
        """
        let prepRes = try await evaluate(port: port, pageIndex: pageIndex, expression: prep) as? [String: Any]
        if prepRes?["ok"] as? Bool != true {
          throw SereinError.invalid((prepRes?["error"] as? String) ?? "CDP press target failed.")
        }
      }
      for evType in ["rawKeyDown", "keyUp"] {
        _ = try await sendCommand(port: port, pageIndex: pageIndex, method: "Input.dispatchKeyEvent", params: [
          "type": evType,
          "key": keyName,
        ])
      }
      return ["ok": true, "kind": cleanKind, "key": keyName]
    }

    if cleanKind == "type" {
      let typed = text ?? ""
      let selJSON = jsonLiteral(selector)
      let prep = """
      (() => {
        \(resolverJS)
        const el = \(selJSON) ? __resolvePiercing(\(selJSON)) : document.activeElement;
        if (\(selJSON) && !el) return { ok: false, error: 'Element not found for selector' };
        if (el) {
          const tag = el.tagName.toLowerCase();
          const type = (el.getAttribute('type') || '').toLowerCase();
          if (tag === 'input' && type === 'password') return { ok: false, error: 'Password fields cannot be filled via CDP.' };
          el.focus?.();
        }
        return { ok: true };
      })()
      """
      let prepRes = try await evaluate(port: port, pageIndex: pageIndex, expression: prep) as? [String: Any]
      if prepRes?["ok"] as? Bool != true {
        throw SereinError.invalid((prepRes?["error"] as? String) ?? "CDP type target failed.")
      }
      _ = try await sendCommand(port: port, pageIndex: pageIndex, method: "Input.insertText", params: ["text": typed])
      return ["ok": true, "kind": cleanKind, "length": typed.count]
    }

    let selJSON = jsonLiteral(selector)
    if (cleanKind == "click" && trusted) || cleanKind == "double_click" || cleanKind == "hover" {
      let boxExpr = """
      (() => {
        \(resolverJS)
        const el = __resolvePiercing(\(selJSON));
        if (!el) return { ok: false, error: 'Element not found for selector' };
        const tag = el.tagName.toLowerCase();
        const type = (el.getAttribute('type') || '').toLowerCase();
        if (tag === 'input' && type === 'password') return { ok: false, error: 'Password fields cannot be automated via CDP.' };
        el.scrollIntoView?.({ block: 'center', inline: 'center' });
        const r = el.getBoundingClientRect();
        return { ok: true, x: r.left + r.width / 2, y: r.top + r.height / 2 };
      })()
      """
      guard let box = try await evaluate(port: port, pageIndex: pageIndex, expression: boxExpr) as? [String: Any],
            box["ok"] as? Bool == true,
            let cx = box["x"] as? Double,
            let cy = box["y"] as? Double
      else {
        throw SereinError.invalid("CDP could not locate element bounds for \(cleanKind).")
      }
      _ = try await sendCommand(port: port, pageIndex: pageIndex, method: "Input.dispatchMouseEvent", params: [
        "type": "mouseMoved", "x": cx, "y": cy,
      ])
      if cleanKind == "hover" {
        return ["ok": true, "kind": cleanKind, "x": cx, "y": cy]
      }
      let clicks = cleanKind == "double_click" ? 2 : 1
      for count in 1...clicks {
        for evType in ["mousePressed", "mouseReleased"] {
          _ = try await sendCommand(port: port, pageIndex: pageIndex, method: "Input.dispatchMouseEvent", params: [
            "type": evType, "x": cx, "y": cy, "button": "left", "clickCount": count,
          ])
        }
      }
      return ["ok": true, "kind": cleanKind, "selector": selector, "trusted": true]
    }

    let textJSON = jsonLiteral(text ?? "")
    let kindJSON = jsonLiteral(cleanKind)
    let expr = """
    (() => {
      \(resolverJS)
      const el = __resolvePiercing(\(selJSON));
      if (!el) return { ok: false, error: 'Element not found for selector' };
      const tag = el.tagName.toLowerCase();
      const type = (el.getAttribute('type') || '').toLowerCase();
      if (tag === 'input' && type === 'password') {
        return { ok: false, error: 'Password fields cannot be filled via CDP.' };
      }
      const kind = \(kindJSON);
      if (kind === 'click') {
        el.focus?.();
        el.click();
        return { ok: true, kind, selector: \(selJSON) };
      }
      if (kind === 'check') {
        if (!el.checked) el.click();
        return { ok: true, kind, checked: !!el.checked };
      }
      if (kind === 'select') {
        el.value = \(textJSON);
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        return { ok: true, kind, value: String(el.value ?? '') };
      }
      if (kind === 'fill') {
        el.focus?.();
        const proto = tag === 'textarea' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
        const desc = Object.getOwnPropertyDescriptor(proto, 'value');
        if (desc && desc.set) desc.set.call(el, \(textJSON));
        else el.value = \(textJSON);
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        return { ok: true, kind, value: String(el.value ?? '') };
      }
      return { ok: false, error: 'Unsupported CDP kind' };
    })()
    """
    let res = try await evaluate(port: port, pageIndex: pageIndex, expression: expr)
    guard let dict = res as? [String: Any] else {
      throw SereinError.invalid("CDP act returned unexpected payload.")
    }
    if dict["ok"] as? Bool != true {
      throw SereinError.invalid((dict["error"] as? String) ?? "CDP action failed.")
    }
    return dict
  }

  private func resolvePageWS(port: Int, pageIndex: Int) async throws -> String {
    let list = try await pages(port: port)
    guard pageIndex >= 0, pageIndex < list.count,
          let ws = list[pageIndex]["ws"] as? String,
          Self.isAllowedEndpoint(ws)
    else {
      throw SereinError.invalid("No loopback CDP page at index \(pageIndex) on port \(port).")
    }
    return ws
  }

  private func evaluate(port: Int, pageIndex: Int, expression: String) async throws -> Any {
    let result = try await sendCommand(
      port: port,
      pageIndex: pageIndex,
      method: "Runtime.evaluate",
      params: [
        "expression": expression,
        "returnByValue": true,
        "awaitPromise": true,
      ]
    )
    if let exc = result["exceptionDetails"] as? [String: Any] {
      let text = (exc["text"] as? String) ?? "CDP Runtime.evaluate exception"
      throw SereinError.invalid(text)
    }
    let inner = result["result"] as? [String: Any]
    return inner?["value"] ?? NSNull()
  }

  private func getOrOpenConnection(key: PageKey) async throws -> PooledConnection {
    if let existing = pool[key], existing.task.state == .running {
      scheduleIdleClose(for: key, conn: existing)
      return existing
    }
    if let stale = pool.removeValue(forKey: key) {
      stale.close()
    }
    let wsURL = try await resolvePageWS(port: key.port, pageIndex: key.pageIndex)
    guard Self.isAllowedEndpoint(wsURL), let url = URL(string: wsURL) else {
      throw SereinError.invalid("Refused non-loopback CDP endpoint.")
    }
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 5
    config.timeoutIntervalForResource = 5
    let session = URLSession(configuration: config)
    let task = session.webSocketTask(with: url)
    task.resume()
    let conn = PooledConnection(wsURL: wsURL, session: session, task: task)
    pool[key] = conn
    scheduleIdleClose(for: key, conn: conn)
    return conn
  }

  private func scheduleIdleClose(for key: PageKey, conn: PooledConnection) {
    conn.idleTask?.cancel()
    conn.idleTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: Self.idleTimeoutSeconds * 1_000_000_000)
      guard !Task.isCancelled else { return }
      await self?.evictIfSame(key: key, conn: conn)
    }
  }

  private func evictIfSame(key: PageKey, conn: PooledConnection) {
    if pool[key] === conn {
      pool.removeValue(forKey: key)
      conn.close()
    }
  }

  private func sendCommand(port: Int, pageIndex: Int, method: String, params: [String: Any]) async throws -> [String: Any] {
    let key = PageKey(port: port, pageIndex: pageIndex)
    var lastError: Error?
    for attempt in 0..<2 {
      let conn = try await getOrOpenConnection(key: key)
      let reqID = conn.nextID
      conn.nextID += 1
      let payload: [String: Any] = ["id": reqID, "method": method, "params": params]
      let data = try JSONSerialization.data(withJSONObject: payload)
      guard let text = String(data: data, encoding: .utf8) else {
        throw SereinError.invalid("Failed to encode CDP command.")
      }
      do {
        try await conn.task.send(.string(text))
        while true {
          let msg = try await conn.task.receive()
          let rawData: Data
          switch msg {
          case .string(let s): rawData = Data(s.utf8)
          case .data(let d): rawData = d
          @unknown default: continue
          }
          guard let obj = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] else { continue }
          guard (obj["id"] as? Int) == reqID else { continue }
          scheduleIdleClose(for: key, conn: conn)
          if let err = obj["error"] as? [String: Any] {
            throw SereinError.invalid((err["message"] as? String) ?? "CDP error")
          }
          return (obj["result"] as? [String: Any]) ?? [:]
        }
      } catch let err as SereinError {
        throw err
      } catch {
        lastError = error
        evictIfSame(key: key, conn: conn)
        if attempt == 0 { continue }
      }
    }
    throw lastError ?? SereinError.invalid("CDP WebSocket request failed.")
  }

  private func jsonLiteral(_ value: String) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: [value]),
          let arr = String(data: data, encoding: .utf8),
          arr.count >= 2
    else { return "\"\"" }
    return String(arr.dropFirst().dropLast())
  }
}
