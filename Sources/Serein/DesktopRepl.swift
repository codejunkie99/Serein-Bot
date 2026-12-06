import AppKit
import CryptoKit
import Foundation
import JavaScriptCore
import SereinCore

/// L1A Desktop Code Mode (`mac_repl` and `computer_repl`): executes bounded JavaScript programs
/// inside an isolated `JSContext` with the same 2s CPU execution limit (`JSContextGroupSetExecutionTimeLimit`),
/// 18s soft / 23s hard wall-clock limits, and 60-step cap as `Repl.swift`.
/// Every UI step routes through `call(tool, args)`, preserving `ApprovalDoor`, `ApprovalGate.beforeInput`,
/// `MacSecureCard`, `SecureCard`, `BoxFloor`, `MacBackground`, `StepJournal`, and `EngineRoom.floor`.
@MainActor final class DesktopRepl {
  enum Mode: String {
    case mac
    case computer
  }

  typealias Call = (String, [String: Any]) async throws -> [String: Any]

  static let soft = Repl.soft
  static let hard = Repl.hard
  static let maxSteps = Repl.maxSteps
  static let maxLog = Repl.maxLog

  static let macTools: Set<String> = [
    "mac_observe", "mac_act", "mac_elevate", "jit_run", "jit_compile", "app_schemes", "deep_link",
    "cdp_pages", "cdp_snapshot", "cdp_ax_snapshot", "cdp_act",
  ]
  static let computerTools: Set<String> = [
    "computer_observe", "computer_tree", "computer_screenshot", "computer_click", "computer_type",
    "computer_key", "computer_scroll", "computer_set_value", "computer_run", "computer_open_url", "computer_drag",
    "jit_run", "jit_compile",
  ]

  private typealias Terminate = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
  private typealias SetLimit = @convention(c) (JSContextGroupRef?, Double, Terminate?, UnsafeMutableRawPointer?) -> Void
  private static let limitCPU: SetLimit? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit")
    .map { unsafeBitCast($0, to: SetLimit.self) }

  struct RecordedTrace: Sendable {
    let app: String
    let samples: [DesktopJITCompiler.TraceSample]
  }

  private let mode: Mode
  private let defaultBackground: Bool
  private var context: JSContext!
  private var pending: CheckedContinuation<[String: Any], Never>?
  private var call: Call?
  private var run = 0, steps = 0, inflight = 0
  private var started = Date.distantPast
  private var log: [String] = [], logSize = 0
  private var recordedTraces: [RecordedTrace] = []
  private var timerTask: Task<Void, Never>?

  init(mode: Mode, defaultBackground: Bool = false) {
    self.mode = mode
    self.defaultBackground = defaultBackground
    self.context = makeContext()
  }

  func takeTraces() -> [RecordedTrace] {
    let traces = recordedTraces
    recordedTraces.removeAll()
    return traces
  }

  func run(_ code: String, call: @escaping Call) async -> [String: Any] {
    guard pending == nil else { return ["error": "Another \(mode.rawValue)_repl call is still running in this task."] }
    self.call = call
    run += 1
    (started, steps, log, logSize) = (Date(), 0, [], 0)
    recordedTraces.removeAll()
    let (context, run) = (self.context!, self.run)
    context.evaluateScript("if (typeof __resetTraces === 'function') __resetTraces()")
    return await withCheckedContinuation { continuation in
      pending = continuation
      timerTask?.cancel()
      timerTask = Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: UInt64(Self.hard * 1_000_000_000))
        guard let self, !Task.isCancelled, self.run == run else { return }
        self.finish(nil, "Time is up after \(Int(Self.hard)) s.")
      }
      context.evaluateScript("__finish((async () => {\n" + code + "\n})())")
    }
  }

  private func makeContext() -> JSContext {
    let context = JSContext()!
    Self.limitCPU?(JSContextGetGroup(context.jsGlobalContextRef), 2, nil, nil)
    context.exceptionHandler = { [weak self] context, error in
      guard let self, context === self.context, let error else { return }
      let line = error.objectForKeyedSubscript("line").toInt32()
      self.finish(nil, error.toString() + (line > 1 ? " (line \(line - 1))" : ""))
    }
    let host: @convention(block) (String, String) -> JSValue = { [weak self] name, json in
      let context = JSContext.current()!
      guard let self, context === self.context else { return Self.rejected("This program has ended.", context) }
      return self.host(name, json, context)
    }
    let done: @convention(block) (JSValue, JSValue) -> Void = { [weak self] value, error in
      guard let self, JSContext.current() === self.context else { return }
      self.finish(value.isString ? value.toString() : nil, error.isString ? error.toString() : nil)
    }
    let print: @convention(block) (String) -> Void = { [weak self] line in
      guard let self, JSContext.current() === self.context, self.pending != nil, self.logSize < Self.maxLog else { return }
      let kept = String(line.prefix(Self.maxLog - self.logSize))
      self.logSize += kept.count
      self.log.append(kept + (self.logSize >= Self.maxLog ? "\n[log cut at \(Self.maxLog) characters]" : ""))
    }
    context.setObject(host, forKeyedSubscript: "__call" as NSString)
    context.setObject(done, forKeyedSubscript: "__done" as NSString)
    context.setObject(print, forKeyedSubscript: "__log" as NSString)
    context.evaluateScript(Self.prelude(mode: mode, defaultBackground: defaultBackground))
    return context
  }

  private static func rejected(_ message: String, _ context: JSContext) -> JSValue {
    JSValue(newPromiseRejectedWithReason: JSValue(newErrorFromMessage: message, in: context), in: context)
  }

  private func host(_ name: String, _ json: String, _ context: JSContext) -> JSValue {
    guard let call, pending != nil else { return Self.rejected("This program has ended.", context) }
    guard Date().timeIntervalSince(started) < Self.soft else {
      return Self.rejected("Time is up: no step starts after \(Int(Self.soft)) s.", context)
    }
    let operation: () async throws -> String
    if name == "sleep" {
      let ms = min(max(Double(json) ?? 0, 0), 5000)
      operation = { try await Task.sleep(nanoseconds: UInt64(ms * 1_000_000)); return "null" }
    } else if name == "app_schemes" {
      let arguments = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
      let appName = (arguments["app"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      operation = {
        let info = await AppProtocolScanner.shared.info(for: appName)
        return jsonString(["app": appName, "schemes": info.schemes, "hasSdef": info.hasSdef])
      }
    } else if name == "deep_link" {
      guard steps < Self.maxSteps else {
        return Self.rejected("Step limit: at most \(Self.maxSteps) steps per call.", context)
      }
      steps += 1
      let arguments = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
      let urlStr = (arguments["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      operation = {
        let result = try await AppProtocolScanner.shared.openDeepLink(urlStr)
        return jsonString(result)
      }
    } else if name == "cdp_pages" {
      let arguments = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
      let port = (arguments["port"] as? Int) ?? 9222
      operation = {
        let list = try await LocalCDP.shared.pages(port: port)
        return jsonString(["pages": list])
      }
    } else if name == "cdp_snapshot" {
      guard steps < Self.maxSteps else {
        return Self.rejected("Step limit: at most \(Self.maxSteps) steps per call.", context)
      }
      steps += 1
      let arguments = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
      let port = (arguments["port"] as? Int) ?? 9222
      let pageIndex = (arguments["pageIndex"] as? Int) ?? 0
      operation = {
        let snap = try await LocalCDP.shared.snapshot(port: port, pageIndex: pageIndex)
        return jsonString(snap)
      }
    } else if name == "cdp_ax_snapshot" {
      guard steps < Self.maxSteps else {
        return Self.rejected("Step limit: at most \(Self.maxSteps) steps per call.", context)
      }
      steps += 1
      let arguments = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
      let port = (arguments["port"] as? Int) ?? 9222
      let pageIndex = (arguments["pageIndex"] as? Int) ?? 0
      operation = {
        let snap = try await LocalCDP.shared.axSnapshot(port: port, pageIndex: pageIndex)
        return jsonString(snap)
      }
    } else if name == "cdp_act" {
      guard steps < Self.maxSteps else {
        return Self.rejected("Step limit: at most \(Self.maxSteps) steps per call.", context)
      }
      steps += 1
      let arguments = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
      let port = (arguments["port"] as? Int) ?? 9222
      let pageIndex = (arguments["pageIndex"] as? Int) ?? 0
      let kind = (arguments["kind"] as? String) ?? ""
      let selector = (arguments["selector"] as? String) ?? ""
      let text = arguments["text"] as? String
      let trusted = (arguments["trusted"] as? Bool) == true
      operation = {
        let res = try await LocalCDP.shared.act(port: port, pageIndex: pageIndex, kind: kind, selector: selector, text: text, trusted: trusted)
        return jsonString(res)
      }
    } else {
      let allowed = mode == .mac ? Self.macTools : Self.computerTools
      guard allowed.contains(name) else {
        return Self.rejected("\(name) is not available in \(mode.rawValue)_repl.", context)
      }
      guard steps < Self.maxSteps else {
        return Self.rejected("Step limit: at most \(Self.maxSteps) steps per call.", context)
      }
      steps += 1
      let arguments = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
      operation = { jsonString(try await call(name, arguments)) }
    }
    inflight += 1
    return JSValue(newPromiseIn: context) { resolve, reject in
      Task { @MainActor [weak self] in
        let outcome: Result<String, Error>
        do { outcome = .success(try await operation()) } catch { outcome = .failure(error) }
        guard let self, context === self.context else { return }
        self.inflight -= 1
        switch outcome {
        case .success(let text): resolve?.call(withArguments: [text])
        case .failure(let error):
          reject?.call(withArguments: [JSValue(newErrorFromMessage: error.localizedDescription, in: context) as Any])
        }
      }
    }
  }

  private func finish(_ value: String?, _ error: String?) {
    guard let pending else { return }
    self.pending = nil
    timerTask?.cancel()
    timerTask = nil
    call = nil
    if error == nil, mode == .mac, inflight == 0 {
      recordedTraces = Self.extractTraces(from: context)
    }
    var out: [String: Any] = ["steps": steps, "seconds": (Date().timeIntervalSince(started) * 10).rounded() / 10]
    if !log.isEmpty { out["log"] = log.joined(separator: "\n") }
    if let value {
      out["result"] = value.count > 6000 ? String(value.prefix(6000)) + " [cut]"
        : (try? JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed)) ?? value
    }
    if let error { out["error"] = error }
    if inflight > 0 {
      context = makeContext()
      inflight = 0
      out["note"] = "A step was still running when this call ended, so globalThis starts empty on the next call."
    }
    pending.resume(returning: out)
  }

  private static func extractTraces(from context: JSContext) -> [RecordedTrace] {
    guard let raw = context.evaluateScript("typeof __drainTraces === 'function' ? __drainTraces() : []")?.toArray() as? [[String: Any]] else {
      return []
    }
    return raw.compactMap { entry in
      guard let app = entry["app"] as? String, !app.isEmpty,
            let items = entry["trace"] as? [[String: Any]]
      else { return nil }
      let samples: [DesktopJITCompiler.TraceSample] = items.compactMap { item in
        guard let beforeDict = item["before"] as? [String: Any],
              let actionDict = item["action"] as? [String: Any],
              let kindRaw = actionDict["kind"] as? String,
              let kind = DesktopAction.Kind(rawValue: kindRaw)
        else { return nil }
        let before = snapshot(from: beforeDict, defaultApp: app)
        let after = (item["after"] as? [String: Any]).map { snapshot(from: $0, defaultApp: app) } ?? before
        let action = DesktopAction(
          kind: kind,
          ref: actionDict["ref"] as? String,
          text: actionDict["text"] as? String,
          key: actionDict["key"] as? String,
          direction: actionDict["direction"] as? String
        )
        return DesktopJITCompiler.TraceSample(before: before, action: action, after: after)
      }
      return samples.isEmpty ? nil : RecordedTrace(app: app, samples: samples)
    }
  }

  private static func snapshot(from dict: [String: Any], defaultApp: String) -> DesktopSnapshot {
    let app = dict["app"] as? String ?? defaultApp
    let window = dict["window"] as? String ?? ""
    let controls = dict["controls"] as? [[String: Any]] ?? []
    let nodes: [DesktopNode] = controls.enumerated().compactMap { idx, c in
      guard let ref = c["ref"] as? String,
            let role = c["role"] as? String
      else { return nil }
      let label = c["label"] as? String ?? ""
      let frameArr = c["frame"] as? [Any] ?? []
      let nums = frameArr.compactMap { ($0 as? NSNumber)?.intValue }
      let rect = nums.count >= 4
        ? DesktopRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
        : DesktopRect(x: 0, y: 0, width: 0, height: 0)
      let source = (c["source"] as? String).flatMap(DesktopNodeSource.init(rawValue:)) ?? .ax
      let anchor = c["anchor"] as? String ?? DesktopNode.makeAnchorKey(role: role, label: label, index: idx)
      let secure = c["secure"] as? String
      let enabled = (c["enabled"] as? Bool) ?? true
      return DesktopNode(
        ref: ref,
        role: role,
        label: label,
        value: c["value"] as? String,
        frame: rect,
        enabled: enabled,
        secure: secure,
        source: source,
        anchorKey: anchor
      )
    }
    return DesktopSnapshot(target: .hostMac, app: app, window: window, pid: 0, nodes: nodes)
  }

  nonisolated static func compileAutoWorkflow(app: String, samples: [DesktopJITCompiler.TraceSample]) -> CompiledWorkflow? {
    let nonSecure = samples.filter { sample in
      guard let ref = sample.action.ref,
            let node = sample.before.nodes.first(where: { $0.ref == ref })
      else { return true }
      return node.secure == nil && SecureCard.macKind(role: node.role, label: node.label) == nil
    }
    guard nonSecure.count >= 2 else { return nil }
    var compiled = DesktopJITCompiler.compile(name: "auto", target: .hostMac, app: app, trace: nonSecure)
    let slug = app.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "_" }
      .reduce(into: "") { $0.append($1) }
      .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    let appPart = slug.isEmpty ? "app" : slug
    let sig = compiled.steps.map {
      "\($0.action.kind.rawValue)|\($0.preGuard.role ?? "")|\($0.preGuard.label ?? "")|\($0.preGuard.anchorKey ?? "")"
    }.joined(separator: "\n")
    let hash = SHA256.hash(data: Data(sig.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    compiled.name = "auto.\(appPart).\(hash)"
    return compiled
  }

  private static func prelude(mode: Mode, defaultBackground: Bool) -> String {
    """
    const __defaultBg = \(defaultBackground ? "true" : "false");
    const __apps = [];
    let __halted = false;
    function __resetTraces() { __halted = false; for (const a of __apps) a.trace.length = 0; }
    function __drainTraces() {
      if (__halted) { __resetTraces(); return []; }
      const out = [];
      for (const a of __apps) {
        if (a.trace.length) out.push({ app: a.name, trace: a.trace.splice(0, a.trace.length) });
      }
      return out;
    }
    const __show = v => { if (typeof v === 'string') return v; try { return JSON.stringify(v); } catch { return String(v); } };
    globalThis.console = { log: (...a) => __log(a.map(__show).join(' ')) };
    const log = console.log;
    const sleep = ms => __call('sleep', String(ms)).then(() => undefined);
    const setTimeout = (fn, ms = 0, ...args) => { sleep(ms).then(() => { try { fn(...args); } catch {} }); return 0; };
    const clearTimeout = () => {};
    async function __tool(name, args = {}) {
      return JSON.parse(await __call(name, JSON.stringify(args)));
    }
    function __unwrap(res) {
      if (!res || typeof res !== 'object') return res;
      if (Array.isArray(res.controls)) return res;
      let parsed = {};
      if (Array.isArray(res.content)) {
        for (const item of res.content) {
          if (item && typeof item.text === 'string') {
            try {
              const obj = JSON.parse(item.text);
              if (obj && typeof obj === 'object') { parsed = obj; break; }
            } catch {}
          }
        }
      }
      return {
        ...parsed,
        ...res,
        controls: Array.isArray(parsed.controls) ? parsed.controls : (res.controls ?? []),
        window: parsed.window ?? res.window,
      };
    }
    const __norm = s => String(s ?? '').replace(/\\s+/g, ' ').trim().toLowerCase();
    const __isRef = s => typeof s === 'string' && (/^m\\d+$/.test(s) || /^ocr:\\d+$/.test(s) || /^e\\d+\\.\\d+$/.test(s));
    const __editRoles = ['textfield', 'textarea', 'searchfield', 'combobox', 'securetextfield'];
    const __clickRoles = ['button', 'link', 'menuitem', 'checkbox', 'radiobutton', 'tab', 'row', 'pop-up', 'popupbutton'];
    const __isStaleRefError = err => /unknown ref|observe again|belong to another app|stale/i.test(String(err && (err.message || err) || ''));
    const __isHalted = r => !!(r && (r.parked || r.waiting || r.secure_card || r.asked));
    const __synonymGroups = [
      ['sign in', 'log in', 'login', 'signin'],
      ['continue', 'next', 'proceed', 'submit', 'done'],
      ['search', 'find', 'lookup'],
      ['close', 'dismiss', 'cancel'],
      ['play', 'start', 'resume'],
      ['settings', 'preferences', 'options'],
    ];
    function __synonymsFor(name) {
      const out = [];
      for (const g of __synonymGroups) {
        if (g.includes(name)) {
          for (const w of g) { if (w !== name && !out.includes(w)) out.push(w); }
        }
      }
      return out;
    }
    function __findNode(nodes, target, preferredRoles = null) {
      if (__isRef(target)) return nodes.find(n => n.ref === target) ?? null;
      const want = (target && typeof target === 'object') ? target : { label: target };
      const name = __norm(want.label ?? want.name ?? want.text ?? '');
      const role = want.role ? __norm(want.role) : null;
      const pool = nodes.filter(n => !role || __norm(n.role).includes(role));
      const rank = hits => {
        if (role || !Array.isArray(preferredRoles) || !preferredRoles.length) return hits;
        const pref = [], rest = [];
        for (const h of hits) {
          const hr = __norm(h.role);
          (preferredRoles.some(r => hr.includes(r)) ? pref : rest).push(h);
        }
        return pref.concat(rest);
      };
      const nth = want.nth ?? 0;
      if (!name) return rank(pool)[nth] ?? null;
      // 1. Exact, prefix, substring on label
      for (const pred of [
        n => __norm(n.label) === name,
        n => __norm(n.label).startsWith(name),
        n => __norm(n.label).includes(name),
      ]) {
        const hits = rank(pool.filter(pred));
        if (hits.length) return hits[nth] ?? null;
      }
      // 2. Attribute fallback (placeholder, value)
      for (const pred of [
        n => __norm(n.placeholder) === name || __norm(n.value) === name,
        n => __norm(n.placeholder).startsWith(name) || __norm(n.value).startsWith(name),
        n => __norm(n.placeholder).includes(name) || __norm(n.value).includes(name),
      ]) {
        const hits = rank(pool.filter(pred));
        if (hits.length) return hits[nth] ?? null;
      }
      // 3. Deterministic synonym expansion (strictly after exact/prefix/substring + attribute fallback)
      const syns = __synonymsFor(name);
      if (syns.length) {
        const attrMatch = (n, s, mode) => {
          const vals = [__norm(n.label), __norm(n.placeholder), __norm(n.value)];
          if (mode === 0) return vals.some(v => v === s);
          if (mode === 1) return vals.some(v => v.startsWith(s));
          return vals.some(v => v.includes(s));
        };
        for (const mode of [0, 1, 2]) {
          const hits = rank(pool.filter(n => syns.some(s => attrMatch(n, s, mode))));
          if (hits.length) return hits[nth] ?? null;
        }
      }
      return null;
    }
    class MacApp {
      constructor(name, opts = {}) {
        this.name = name;
        this.opts = { ...opts };
        if (this.opts.background === undefined) this.opts.background = __defaultBg;
        this.last = null;
        this.prev = null;
        this.lastRef = null;
        this.dirty = false;
        this.trace = [];
        if (!__apps.includes(this)) __apps.push(this);
      }
      get controls() { return this.last?.controls ?? []; }
      async observe(o = {}) {
        this.prev = this.last;
        this.last = __unwrap(await __tool('mac_observe', { app: this.name, ...this.opts, compact_only: false, ...o }));
        this.dirty = false;
        if (this.trace.length && !this.trace[this.trace.length - 1].after) {
          this.trace[this.trace.length - 1].after = this.last;
        }
        return this.last;
      }
      async compact(o = {}) {
        const res = await this.observe({ ...o, compact: true });
        if (typeof res?.compact === 'string') return res.compact;
        return this.controls.map(c => '[' + c.ref + '] ' + c.role + (c.label ? ' "' + c.label + '"' : '')).join('\\n');
      }
      async state() {
        if (!this.last || this.dirty) await this.observe({ compact: true });
        return {
          app: this.name,
          window: this.last?.window ?? '',
          has_sheet: !!this.last?.has_sheet,
          other_windows: this.last?.other_windows ?? [],
          controls: this.controls.length,
          compact: this.last?.compact ?? this.controls.map(c => '[' + c.ref + '] ' + c.role + (c.label ? ' "' + c.label + '"' : '')).join('\\n'),
          ...(this.last?.screen_text ? { screen_text: this.last.screen_text } : {}),
        };
      }
      async readScreen(opts = {}) {
        const res = await this.observe({ ocr: true, compact_only: true, ...opts });
        if (res && typeof res.screen_text === 'string' && res.screen_text.trim().length) {
          return res.screen_text;
        }
        const axLines = this.controls
          .filter(c => /^(statictext|textarea|textfield|heading|cell)$/i.test(c.role))
          .slice()
          .sort((a, b) => ((a.frame?.[1] ?? 0) - (b.frame?.[1] ?? 0)) || ((a.frame?.[0] ?? 0) - (b.frame?.[0] ?? 0)))
          .map(c => String(c.value || c.label || '').trim())
          .filter(Boolean);
        return axLines.join('\\n');
      }
      async readPages(maxPages = 8, opts = {}) {
        const limit = Math.max(1, Math.min(20, Number(maxPages) || 8));
        const waitMs = Number(opts.waitMs ?? 250);
        const direction = opts.direction ?? 'down';
        const normLine = s => String(s || '').trim().replace(/\\s+/g, ' ').toLowerCase();
        const mergeLines = (acc, nextLines) => {
          if (!acc.length) {
            acc.push(...nextLines);
            return { addedCount: nextLines.length };
          }
          const maxK = Math.min(25, acc.length, nextLines.length);
          let overlap = 0;
          for (let k = maxK; k >= 1; k--) {
            let match = true;
            for (let i = 0; i < k; i++) {
              if (normLine(acc[acc.length - k + i]) !== normLine(nextLines[i])) {
                match = false;
                break;
              }
            }
            if (match && (k >= 2 || normLine(nextLines[0]).length >= 12)) {
              overlap = k;
              break;
            }
          }
          const tail = nextLines.slice(overlap);
          acc.push(...tail);
          return { addedCount: tail.length };
        };

        const allLines = [];
        let pagesRead = 0;
        let stalled = 0;
        for (let page = 0; page < limit; page++) {
          const text = await this.readScreen({ ...(opts.window ? { window: opts.window } : {}), ...(opts.accurate ? { accurate: true } : {}), force: page > 0 });
          pagesRead += 1;
          const lines = String(text || '')
            .split(/\\r?\\n/)
            .map(l => l.trim())
            .filter(Boolean);
          const { addedCount } = mergeLines(allLines, lines);
          if (page > 0 && addedCount === 0) {
            stalled += 1;
            if (stalled >= 2) break;
          } else {
            stalled = 0;
          }
          if (page + 1 < limit) {
            await this.scroll(direction);
            if (waitMs > 0) await sleep(waitMs);
          }
        }
        return {
          pages: pagesRead,
          totalLines: allLines.length,
          reachedEnd: stalled >= 2,
          text: allLines.join('\\n'),
        };
      }
      diff() {
        if (!this.prev || !this.last) return { summary: this.last?.diff ?? 'no prior snapshot' };
        const a = new Set((this.prev.controls ?? []).map(c => c.anchor + '|' + (c.value ?? '')));
        const b = new Set((this.last.controls ?? []).map(c => c.anchor + '|' + (c.value ?? '')));
        const added = [...b].filter(x => !a.has(x));
        const removed = [...a].filter(x => !b.has(x));
        return {
          windowChanged: this.prev.window !== this.last.window,
          added: added.length,
          removed: removed.length,
          ...(this.last.diff ? { summary: this.last.diff } : {}),
        };
      }
      find(target, preferredRoles = null) { return __findNode(this.controls, target, preferredRoles); }
      getByRole(role, name = '', nth = 0) {
        return this.find({ role, ...(name ? { label: name } : {}), nth });
      }
      async menu(path) {
        const r = __unwrap(await __tool('mac_act', {
          app: this.name,
          kind: 'menu_bar',
          path,
          background: !!this.opts.background,
        }));
        this.lastRef = null;
        this.dirty = true;
        if (__isHalted(r)) { __halted = true; return r; }
        return r;
      }
      async drag(from, to, opts = 18) {
        const isObj = opts && typeof opts === 'object';
        const steps = isObj ? (opts.steps ?? 18) : (Number(opts) || 18);
        const position = isObj ? (opts.position ?? 'center') : 'center';
        const args = { app: this.name, kind: 'drag', steps, background: !!this.opts.background };
        if (from && typeof from === 'object' && from.x !== undefined && from.y !== undefined) {
          args.x = from.x;
          args.y = from.y;
        } else {
          args.ref = await this._ref(from);
        }
        if (to && typeof to === 'object' && to.x !== undefined && to.y !== undefined) {
          args.to_x = to.x;
          args.to_y = to.y;
        } else if (position === 'above' || position === 'below') {
          if (!this.last || this.dirty) await this.observe();
          let toNode = this.find(to);
          if (!toNode) {
            await this.observe();
            toNode = this.find(to);
          }
          if (toNode && Array.isArray(toNode.frame) && toNode.frame.length === 4) {
            const [fx, fy, fw, fh] = toNode.frame;
            args.to_x = Math.round(fx + fw / 2);
            args.to_y = position === 'above' ? Math.round(fy + 2) : Math.round(fy + fh + 2);
          } else {
            args.to_ref = await this._ref(to);
          }
        } else {
          args.to_ref = await this._ref(to);
        }
        let r;
        try {
          r = __unwrap(await __tool('mac_act', args));
        } catch (err) {
          const msg = err && (err.message || String(err)) || '';
          if (this.opts.background && /foreground/i.test(msg)) {
            throw new Error("Drag requires foreground: use app('" + this.name + "', {background:false}) then a.drag(from, to, {position:'above'|'below'}).");
          }
          throw err;
        }
        this.lastRef = null;
        this.dirty = true;
        if (__isHalted(r)) { __halted = true; return r; }
        return r;
      }
      async hover(target, opts = 500) {
        const isObj = opts && typeof opts === 'object';
        const durationMs = isObj ? (opts.durationMs ?? (opts.tooltip ? 1300 : 500)) : Number(opts || 500);
        const args = {
          app: this.name,
          kind: 'hover',
          duration_ms: durationMs,
          background: !!this.opts.background,
          ...(isObj && opts.tooltip ? { read_tooltip: true } : {}),
        };
        if (target && typeof target === 'object' && target.x !== undefined && target.y !== undefined) {
          args.x = target.x;
          args.y = target.y;
        } else {
          args.ref = await this._ref(target);
        }
        const r = __unwrap(await __tool('mac_act', args));
        if (__isHalted(r)) { __halted = true; return r; }
        if (isObj && (opts.observe || opts.tooltip)) {
          const obs = await this.observe();
          return { ...r, controls: obs.controls };
        }
        return r;
      }
      async tooltip(target, durationMs = 1300) {
        const r = await this.hover(target, { observe: true, tooltip: true, durationMs });
        if (r && typeof r.tooltip === 'string' && r.tooltip.length) return r.tooltip;
        const tipNode = this.controls.find(c => /helptag|tooltip/i.test(c.role) && (c.value || c.label));
        return tipNode ? (tipNode.value || tipNode.label) : null;
      }
      async _ref(target, preferredRoles = null) {
        if (!this.last || this.dirty) await this.observe();
        const hit = this.find(target, preferredRoles);
        if (hit) return hit.ref;
        await this.observe();
        const retry = this.find(target, preferredRoles);
        if (retry) return retry.ref;
        await this.observe({ ocr: true });
        const ocrRetry = this.find(target, preferredRoles);
        if (ocrRetry) return ocrRetry.ref;
        throw new Error('No control matches ' + JSON.stringify(target) + ' in ' + this.name);
      }
      _hasStructuralDelta(r) {
        if (!r || typeof r !== 'object') return true;
        if (r.has_sheet) return true;
        if (r.window && this.last && this.last.window && r.window !== this.last.window) return true;
        if (Array.isArray(r.delta)) {
          return r.delta.some(line => typeof line === 'string' && (line.startsWith('+ ') || line.startsWith('- ')));
        }
        return false;
      }
      async _actWithRetry(target, preferredRoles, buildArgs, recordKind, extra = {}) {
        let ref = await this._ref(target, preferredRoles);
        let before = this.last;
        let r;
        try {
          r = __unwrap(await __tool('mac_act', { app: this.name, ...buildArgs(ref), background: !!this.opts.background }));
        } catch (err) {
          if (!__isStaleRefError(err)) {
            let ctx = '';
            try {
              const snap = await this.observe({ compact: true, force: true });
              if (snap && snap.compact) ctx = '\\nCurrent UI:\\n' + String(snap.compact).slice(0, 1200);
            } catch {}
            throw new Error((err && (err.message || String(err)) || 'Error') + ctx);
          }
          await this.observe();
          ref = await this._ref(target, preferredRoles);
          before = this.last;
          r = __unwrap(await __tool('mac_act', { app: this.name, ...buildArgs(ref), background: !!this.opts.background }));
        }
        this.lastRef = ref;
        const isValueMutation = recordKind === 'type' || recordKind === 'select_option';
        if (this._hasStructuralDelta(r) || (!isValueMutation && !Array.isArray(r?.delta))) {
          this.dirty = true;
        } else {
          this.dirty = false;
          const cached = this.controls.find(c => c.ref === ref);
          if (cached && r?.control && r.control.value !== undefined) {
            cached.value = r.control.value;
          } else if (cached && extra.text !== undefined) {
            cached.value = extra.text;
          }
        }
        this.trace.push({ before, action: { kind: recordKind, ref, ...extra }, after: null });
        if (__isHalted(r)) { __halted = true; return r; }
        return r;
      }
      async click(target) {
        if (target && typeof target === 'object' && target.x !== undefined && target.y !== undefined) {
          const r = __unwrap(await __tool('mac_act', {
            app: this.name, kind: 'click', x: Number(target.x), y: Number(target.y), background: !!this.opts.background,
          }));
          this.dirty = true;
          if (__isHalted(r)) { __halted = true; return r; }
          return r;
        }
        return this._actWithRetry(target, __clickRoles, ref => ({ kind: 'click', ref }), 'click');
      }
      async doubleClick(target) {
        if (target && typeof target === 'object' && target.x !== undefined && target.y !== undefined) {
          const r = __unwrap(await __tool('mac_act', {
            app: this.name, kind: 'double_click', x: Number(target.x), y: Number(target.y), background: !!this.opts.background,
          }));
          this.dirty = true;
          if (__isHalted(r)) { __halted = true; return r; }
          return r;
        }
        return this._actWithRetry(target, __clickRoles, ref => ({ kind: 'double_click', ref }), 'double_click');
      }
      async rightClick(target) {
        if (target && typeof target === 'object' && target.x !== undefined && target.y !== undefined) {
          const r = __unwrap(await __tool('mac_act', {
            app: this.name, kind: 'right_click', x: Number(target.x), y: Number(target.y), background: !!this.opts.background,
          }));
          this.dirty = true;
          if (__isHalted(r)) { __halted = true; return r; }
          return r;
        }
        return this._actWithRetry(target, __clickRoles, ref => ({ kind: 'right_click', ref }), 'right_click');
      }
      async fill(target, text) {
        const s = String(text);
        return this._actWithRetry(target, __editRoles, ref => ({ kind: 'type', ref, text: s }), 'type', { text: s });
      }
      async typeText(text, opts = {}) {
        const r = __unwrap(await __tool('mac_act', {
          app: this.name,
          kind: 'type',
          text: String(text),
          ...(opts.replace ? { replace: true } : {}),
          background: !!this.opts.background,
        }));
        this.dirty = true;
        if (__isHalted(r)) { __halted = true; return r; }
        return r;
      }
      type(targetOrText, text) {
        if (text === undefined) return this.typeText(targetOrText);
        return this.fill(targetOrText, text);
      }
      async select(target, option) {
        const opt = String(option);
        return this._actWithRetry(target, ['popupbutton', 'combobox', 'pop-up', 'list'], ref => ({ kind: 'select_option', ref, option: opt }), 'select_option', { text: opt });
      }
      async check(target, desired = true) {
        if (!this.last || this.dirty) await this.observe();
        const node = this.find(target, ['checkbox', 'radiobutton', 'switch']);
        if (!node) throw new Error('No checkbox/radio matches ' + JSON.stringify(target) + ' in ' + this.name);
        const cur = node.checked === true || node.value === '1' || __norm(node.value) === 'true';
        const want = Boolean(desired);
        if (cur === want) return { ok: true, changed: false, checked: cur, ref: node.ref };
        const r = await this.click(node.ref);
        node.checked = want;
        node.value = want ? '1' : '0';
        return { ...r, checked: want };
      }
      async fillForm(fields, opts = {}) {
        const entries = Array.isArray(fields) ? fields : Object.entries(fields || {});
        if (!this.last || this.dirty) await this.observe();
        const filled = [];
        for (const [target, val] of entries) {
          let r;
          if (typeof val === 'boolean') {
            r = await this.check(target, val);
          } else {
            const node = this.find(target, [...__editRoles, 'popupbutton', 'combobox', 'checkbox', 'radiobutton', 'switch']);
            if (node && /popupbutton|combobox/i.test(node.role)) {
              r = await this.select(node.ref, String(val));
            } else {
              r = await this.fill(target, String(val));
            }
          }
          filled.push(target);
          if (r && (r.has_sheet || __isHalted(r))) {
            return {
              halted: r.has_sheet ? 'sheet' : 'halted',
              filled,
              delta: r.delta ?? [],
              sheet_controls: r.sheet_controls ?? [],
              window: r.window ?? this.last?.window ?? '',
            };
          }
        }
        if (opts.submit) {
          const r = await this.click(opts.submit);
          if (r && (r.has_sheet || __isHalted(r))) {
            return {
              halted: r.has_sheet ? 'sheet' : 'halted',
              filled,
              submitted: true,
              delta: r.delta ?? [],
              sheet_controls: r.sheet_controls ?? [],
              window: r.window ?? this.last?.window ?? '',
            };
          }
          return { ok: true, filled, submitted: true, delta: r?.delta ?? [] };
        }
        return { ok: true, filled };
      }
      async rows() {
        if (!this.last || this.dirty) await this.observe();
        return this.controls.filter(c => /row|cell/i.test(c.role));
      }
      async selectRow(match) {
        const list = await this.rows();
        const target = typeof match === 'number'
          ? list[match]
          : __findNode(list, match, ['row', 'cell']);
        if (!target) throw new Error('No row matches ' + JSON.stringify(match));
        return __unwrap(await __tool('mac_act', { app: this.name, kind: 'select', ref: target.ref, background: !!this.opts.background }));
      }
      async windows() {
        if (!this.last || this.dirty) await this.observe();
        const list = [{ title: this.last?.window ?? '', active: true }];
        for (const w of (this.last?.other_windows ?? [])) list.push({ ...w, active: false });
        return list;
      }
      window(title) {
        return new MacApp(this.name, { ...this.opts, window: String(title) });
      }
      async waitForSheet(timeoutMs = 3000) {
        const deadline = Date.now() + timeoutMs;
        while (true) {
          await this.observe();
          if (this.last?.has_sheet || this.controls.some(c => /sheet/i.test(c.role))) return this.last;
          const rem = deadline - Date.now();
          if (rem <= 0) break;
          await this._waitTick(rem);
        }
        throw new Error('Timed out waiting for sheet in ' + this.name);
      }
      async waitForGone(target, timeoutMs = 3000) {
        const deadline = Date.now() + timeoutMs;
        while (true) {
          await this.observe();
          if (!this.find(target)) return true;
          const rem = deadline - Date.now();
          if (rem <= 0) break;
          await this._waitTick(rem);
        }
        throw new Error('Timed out waiting for control to disappear: ' + JSON.stringify(target));
      }
      async key(k, target = null, repeat = 1) {
        const count = Math.max(1, Math.min(30, Number(repeat) || 1));
        const ref = target ? await this._ref(target) : this.lastRef;
        let lastRes = null;
        for (let i = 0; i < count; i++) {
          const before = this.last;
          const r = __unwrap(await __tool('mac_act', {
            app: this.name,
            kind: 'key',
            key: String(k),
            ...(ref ? { ref } : {}),
            background: !!this.opts.background,
          }));
          if (ref) this.lastRef = ref;
          this.dirty = this._hasStructuralDelta(r);
          if (before) {
            this.trace.push({ before, action: { kind: 'key', key: String(k), ...(ref ? { ref } : {}) }, after: null });
          }
          lastRes = r;
          if (__isHalted(r)) { __halted = true; return r; }
          if (i + 1 < count) await sleep(35);
        }
        return lastRes;
      }
      press(k, target = null, repeat = 1) { return this.key(k, target, repeat); }
      async keys(seq, delayMs = 45) {
        const results = [];
        for (const item of (seq || [])) {
          if (typeof item === 'string') {
            results.push(await this.key(item));
          } else if (item && typeof item === 'object') {
            if (item.sleep !== undefined) {
              await sleep(Number(item.sleep) || 0);
              continue;
            }
            if (item.type !== undefined) {
              results.push(await this.typeText(item.type, item));
            } else if (item.key !== undefined) {
              results.push(await this.key(item.key, item.target ?? null, item.repeat ?? 1));
            }
          }
          if (__halted) break;
          if (delayMs > 0) await sleep(delayMs);
        }
        return results;
      }
      async scroll(direction = 'down', target = null) {
        const ref = target ? await this._ref(target) : undefined;
        const before = this.last;
        const r = __unwrap(await __tool('mac_act', {
          app: this.name,
          kind: 'scroll',
          direction,
          ...(ref ? { ref } : {}),
          background: !!this.opts.background,
        }));
        if (ref) this.lastRef = ref;
        this.dirty = true;
        if (before) {
          this.trace.push({ before, action: { kind: 'scroll', direction, ...(ref ? { ref } : {}) }, after: null });
        }
        if (__isHalted(r)) { __halted = true; return r; }
        return r;
      }
      async fillAndSubmit(target, text) {
        const r = await this.fill(target, text);
        if (__isHalted(r)) return r;
        return this.key('Return');
      }
      async clickIfPresent(target) {
        if (!this.last || this.dirty) await this.observe();
        const hit = this.find(target, __clickRoles);
        if (!hit) return { clicked: false, present: false };
        return this.click(target);
      }
      async _waitTick(remainingMs) {
        const slice = Math.max(50, Math.min(remainingMs, 1000));
        try {
          const r = await __tool('mac_act', {
            app: this.name,
            kind: 'wait',
            timeout_ms: slice,
            background: !!this.opts.background,
          });
          if (r && r.changed !== undefined) return;
        } catch {}
        await sleep(Math.min(80, remainingMs));
      }
      async waitFor(target, timeoutMs = 3000) {
        const deadline = Date.now() + timeoutMs;
        while (true) {
          await this.observe();
          const hit = this.find(target);
          if (hit) return hit;
          const rem = deadline - Date.now();
          if (rem <= 0) break;
          await this._waitTick(rem);
        }
        throw new Error('Timed out waiting for ' + JSON.stringify(target));
      }
      async waitForText(substr, timeoutMs = 3000) {
        const needle = __norm(substr);
        const deadline = Date.now() + timeoutMs;
        while (true) {
          await this.observe();
          const hit = this.controls.find(c =>
            __norm(c.label).includes(needle) || __norm(c.value).includes(needle)
          );
          if (hit) return hit;
          const rem = deadline - Date.now();
          if (rem <= 0) break;
          await this._waitTick(rem);
        }
        throw new Error('Timed out waiting for text ' + JSON.stringify(substr));
      }
      async openUrl(url) {
        const r = await __tool('mac_act', {
          app: this.name,
          kind: 'open_url',
          url: String(url),
          background: !!this.opts.background,
        });
        this.lastRef = null;
        this.dirty = true;
        if (__isHalted(r)) { __halted = true; return r; }
        return r;
      }
      async schemes() {
        const res = await __tool('app_schemes', { app: this.name });
        return res.schemes ?? [];
      }
      async deepLink(url) {
        const r = await __tool('deep_link', { url: String(url), app: this.name });
        this.lastRef = null;
        this.dirty = true;
        return r;
      }
      async assert(target) {
        await this.observe();
        const hit = this.find(target);
        if (!hit) throw new Error('Assertion failed: missing ' + JSON.stringify(target));
        return hit;
      }
      async actions(o = {}) {
        if (!this.last || this.dirty || Object.keys(o).length) await this.observe(o);
        return this.controls
          .filter(c => __norm(c.role) !== 'statictext')
          .map(c => ({
            ref: c.ref,
            role: c.role,
            ...(c.label ? { label: c.label } : {}),
            ...(c.value !== undefined && c.value !== '' ? { value: c.value } : {}),
            ...(c.enabled === false ? { enabled: false } : {}),
            frame: c.frame,
          }));
      }
      async read(o = {}) {
        if (!this.last || this.dirty || Object.keys(o).length) await this.observe(o);
        const rows = new Map();
        for (const c of this.controls) {
          const role = __norm(c.role);
          let text = '';
          if (role === 'statictext') {
            text = (c.label && c.value && c.value !== c.label) ? (c.label + ': ' + c.value) : (c.label || c.value || '');
          } else if (role === 'cell' || role === 'textfield' || role === 'textarea') {
            text = (c.label ? (c.label + '=' + (c.value ?? '')) : (c.value ?? ''));
          }
          text = String(text).trim();
          if (!text) continue;
          const y = Array.isArray(c.frame) ? Math.round((c.frame[1] ?? 0) / 12) * 12 : 0;
          if (!rows.has(y)) rows.set(y, []);
          rows.get(y).push(text);
        }
        return [...rows.entries()]
          .sort((a, b) => a[0] - b[0])
          .map(([y, parts]) => ({ y, text: parts.join(' | ') }));
      }
      within(region) {
        const parent = this;
        const filterNodes = () => {
          const all = parent.controls;
          if (!region || typeof region !== 'object') return all;
          if (region.x !== undefined && region.y !== undefined && region.w !== undefined && region.h !== undefined) {
            return all.filter(c => {
              const f = c.frame;
              if (!Array.isArray(f) || f.length < 4) return false;
              const cx = f[0] + f[2] / 2, cy = f[1] + f[3] / 2;
              return cx >= region.x && cx <= region.x + region.w && cy >= region.y && cy <= region.y + region.h;
            });
          }
          return all;
        };
        return {
          get controls() { return filterNodes(); },
          find: (target, preferredRoles = null) => __findNode(filterNodes(), target, preferredRoles),
          getByRole: (role, name = '', nth = 0) => __findNode(filterNodes(), { role, ...(name ? { label: name } : {}), nth }),
          click: async target => {
            const hit = __findNode(filterNodes(), target, __clickRoles);
            if (!hit) throw new Error('No scoped control matches ' + JSON.stringify(target));
            return parent.click(hit.ref);
          },
          fill: async (target, text) => {
            const hit = __findNode(filterNodes(), target, __editRoles);
            if (!hit) throw new Error('No scoped control matches ' + JSON.stringify(target));
            return parent.fill(hit.ref, text);
          },
          clickIfPresent: async target => {
            const hit = __findNode(filterNodes(), target, __clickRoles);
            if (!hit) return { clicked: false, present: false };
            return parent.click(hit.ref);
          },
        };
      }
    }
    const app = (name, opts) => new MacApp(String(name), opts);
    const cdp = (port = 9222) => ({
      pages: () => __tool('cdp_pages', { port }).then(r => r.pages ?? []),
      snapshot: (pageIndex = 0) => __tool('cdp_snapshot', { port, pageIndex }),
      axTree: (pageIndex = 0) => __tool('cdp_ax_snapshot', { port, pageIndex }),
      click: (selector, opts = 0) => {
        const isObj = opts && typeof opts === 'object';
        const pageIndex = isObj ? (opts.pageIndex ?? 0) : (Number(opts) || 0);
        const trusted = isObj ? !!opts.trusted : false;
        return __tool('cdp_act', { port, pageIndex, kind: 'click', selector: String(selector), trusted });
      },
      doubleClick: (selector, pageIndex = 0) => __tool('cdp_act', { port, pageIndex, kind: 'double_click', selector: String(selector), trusted: true }),
      hover: (selector, pageIndex = 0) => __tool('cdp_act', { port, pageIndex, kind: 'hover', selector: String(selector), trusted: true }),
      fill: (selector, text, pageIndex = 0) => __tool('cdp_act', { port, pageIndex, kind: 'fill', selector: String(selector), text: String(text) }),
      type: (text, selector = '', pageIndex = 0) => __tool('cdp_act', { port, pageIndex, kind: 'type', selector: String(selector), text: String(text) }),
      press: (key, selector = '', pageIndex = 0) => __tool('cdp_act', { port, pageIndex, kind: 'press', selector: String(selector), text: String(key) }),
      select: (selector, value, pageIndex = 0) => __tool('cdp_act', { port, pageIndex, kind: 'select', selector: String(selector), text: String(value) }),
      check: (selector, pageIndex = 0) => __tool('cdp_act', { port, pageIndex, kind: 'check', selector: String(selector) }),
    });
    const elevate = (intent, opts = {}) => __tool('mac_elevate', { intent: String(intent), ...opts });
    const deepLink = url => __tool('deep_link', { url: String(url) });
    const runWorkflow = (name, args = {}) => __tool('jit_run', { name: String(name), args });
    const compileWorkflow = (name, targetApp, steps, parameters = {}) => __tool('jit_compile', { name: String(name), app: String(targetApp), steps, parameters });
    const screen = {
      observe: async (o = {}) => __unwrap(await __tool('computer_observe', o)),
      click: a => __tool('computer_click', typeof a === 'string' ? { element: a } : a),
      fill: (el, text) => __tool('computer_type', typeof el === 'string' ? { element: el, text: String(text) } : { ...el, text: String(text) }),
      key: key => __tool('computer_key', { key: String(key) }),
      scroll: (o = {}) => __tool('computer_scroll', o),
      drag: (from, to, o = {}) => __tool('computer_drag', { from_x: from.x, from_y: from.y, to_x: to.x, to_y: to.y, ...o }),
      run: command => __tool('computer_run', { command: String(command) }),
      openUrl: url => __tool('computer_open_url', { url: String(url) }),
      runWorkflow: (name, args = {}) => __tool('jit_run', { name: String(name), args }),
    };
    function __finish(p) {
      Promise.resolve(p).then(
        v => __done(v === undefined ? null : JSON.stringify(v), null),
        e => __done(null, e && (e.message || String(e)) || 'Error')
      );
    }
    """
  }
}

private actor AppProtocolScanner {
  struct AppInfo: Sendable {
    let schemes: [String]
    let hasSdef: Bool
  }

  static let shared = AppProtocolScanner()
  private static let blockedSchemes: Set<String> = [
    "file", "javascript", "data", "vbscript", "about", "smb", "afp", "ftp", "applescript", "ssh", "telnet",
  ]

  private var byApp: [String: AppInfo]?
  private var allSchemes: Set<String> = []

  private func ensureLoaded() async -> (byApp: [String: AppInfo], schemes: Set<String>) {
    if let byApp { return (byApp, allSchemes) }
    let scanned = await Task.detached(priority: .utility) {
      Self.scanApplications()
    }.value
    self.byApp = scanned.byApp
    self.allSchemes = scanned.schemes
    return scanned
  }

  func info(for appName: String) async -> AppInfo {
    let loaded = await ensureLoaded()
    let key = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return loaded.byApp[key] ?? AppInfo(schemes: [], hasSdef: false)
  }

  func openDeepLink(_ urlString: String) async throws -> [String: Any] {
    let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= 2048,
          trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
          let url = URL(string: trimmed),
          let scheme = url.scheme?.lowercased(),
          !Self.blockedSchemes.contains(scheme)
    else {
      throw SereinError.invalid("Invalid or unsafe deep link URL.")
    }
    let loaded = await ensureLoaded()
    guard loaded.schemes.contains(scheme) || scheme == "http" || scheme == "https" else {
      throw SereinError.invalid("URL scheme '\(scheme)' is not registered in /Applications.")
    }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false
    config.addsToRecentItems = false
    _ = try await NSWorkspace.shared.open(url, configuration: config)
    return ["opened": true, "url": trimmed, "scheme": scheme, "background": true]
  }

  private static func scanApplications() -> (byApp: [String: AppInfo], schemes: Set<String>) {
    let fm = FileManager.default
    var map: [String: AppInfo] = [:]
    var schemeSet: Set<String> = []
    for root in ["/Applications", "/System/Applications"] {
      guard let items = try? fm.contentsOfDirectory(atPath: root) else { continue }
      for item in items where item.hasSuffix(".app") {
        let appPath = (root as NSString).appendingPathComponent(item)
        let plistPath = (appPath as NSString).appendingPathComponent("Contents/Info.plist")
        guard let data = fm.contents(atPath: plistPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { continue }
        var schemes: [String] = []
        if let urlTypes = plist["CFBundleURLTypes"] as? [[String: Any]] {
          for entry in urlTypes {
            if let list = entry["CFBundleURLSchemes"] as? [String] {
              for s in list {
                let lower = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !lower.isEmpty, !blockedSchemes.contains(lower) {
                  schemes.append(lower)
                  schemeSet.insert(lower)
                }
              }
            }
          }
        }
        let resourcesPath = (appPath as NSString).appendingPathComponent("Contents/Resources")
        let hasSdef = ((try? fm.contentsOfDirectory(atPath: resourcesPath)) ?? []).contains { $0.hasSuffix(".sdef") }
        let info = AppInfo(schemes: Array(Set(schemes)).sorted(), hasSdef: hasSdef)
        let bundleName = (item as NSString).deletingPathExtension.lowercased()
        map[bundleName] = info
        if let cfName = (plist["CFBundleName"] as? String)?.lowercased(), !cfName.isEmpty { map[cfName] = info }
        if let dispName = (plist["CFBundleDisplayName"] as? String)?.lowercased(), !dispName.isEmpty { map[dispName] = info }
      }
    }
    return (map, schemeSet)
  }
}
