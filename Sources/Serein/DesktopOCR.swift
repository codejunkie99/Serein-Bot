import CoreGraphics
import Foundation
import SereinCore
import Vision

/// On-device L2 visual grounding:
/// 1. Built-in ~25 ms Metal-accelerated `VNRecognizeTextRequest` OCR on warm frames for unlabeled
///    or canvas UI controls (0 cloud vision tokens).
/// 2. Optional on-demand resumable Apple Silicon MLX visual grounder seam (`SEREIN_MLX_GROUNDER_URL`).
enum DesktopOCR {
  struct Output: Sendable {
    let nodes: [DesktopNode]
    let elapsedMs: Double
    let readingText: String
  }

  /// Groups Vision text hits into top-to-bottom, left-to-right reading-order lines.
  static func assembleReadingLines(from hits: [(text: String, rect: DesktopRect)]) -> [String] {
    guard !hits.isEmpty else { return [] }
    let sorted = hits.sorted {
      if $0.rect.centerY != $1.rect.centerY { return $0.rect.centerY < $1.rect.centerY }
      return $0.rect.x < $1.rect.x
    }
    var rows: [[(text: String, rect: DesktopRect)]] = []
    var rowCenterY: [Double] = []
    var rowMinHeight: [Int] = []
    for hit in sorted {
      let trimmed = hit.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      if let lastIdx = rows.indices.last {
        let tolerance = Double(max(8, Int((Double(min(hit.rect.height, rowMinHeight[lastIdx])) * 0.65).rounded())))
        if abs(hit.rect.centerY - rowCenterY[lastIdx]) <= tolerance {
          rows[lastIdx].append((trimmed, hit.rect))
          let count = Double(rows[lastIdx].count)
          rowCenterY[lastIdx] = (rowCenterY[lastIdx] * (count - 1.0) + hit.rect.centerY) / count
          rowMinHeight[lastIdx] = min(rowMinHeight[lastIdx], hit.rect.height)
          continue
        }
      }
      rows.append([(trimmed, hit.rect)])
      rowCenterY.append(hit.rect.centerY)
      rowMinHeight.append(hit.rect.height)
    }
    var lines: [String] = []
    lines.reserveCapacity(rows.count)
    for row in rows {
      let ordered = row.sorted { $0.rect.x < $1.rect.x }
      var line = ""
      var prevMaxX: Int?
      var prevHeight = 14
      for item in ordered {
        if let prevX = prevMaxX {
          let gap = item.rect.x - prevX
          line += gap > max(24, prevHeight * 2) ? "  " : " "
        }
        line += item.text
        prevMaxX = item.rect.x + item.rect.width
        prevHeight = max(8, item.rect.height)
      }
      let cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if !cleaned.isEmpty { lines.append(cleaned) }
    }
    return lines
  }

  /// Detects canvas-rendered documents/apps (Google Docs, Figma, PDFs, Calc, GnuCash) that expose
  /// rich top-toolbar AX controls but leave the main body viewport devoid of AX text/content.
  static func hasCanvasVoid(windowFrame: CGRect, nodes: [DesktopNode]) -> Bool {
    guard windowFrame.width >= 400, windowFrame.height >= 300 else { return false }
    let bodyTop = windowFrame.minY + 140
    let bodyHeight = windowFrame.maxY - bodyTop
    guard bodyHeight >= 160 else { return false }
    let bodyArea = Double(windowFrame.width * bodyHeight)
    guard bodyArea > 0 else { return false }

    let contentRoles: Set<String> = [
      "StaticText", "TextArea", "TextField", "Cell", "Row", "Link", "Heading",
    ]
    let containerRoles: Set<String> = [
      "TextArea", "WebArea", "ScrollArea", "Group",
    ]
    let bodyTopDouble = Double(bodyTop)
    let bodyMaxX = windowFrame.maxX
    let bodyMaxY = windowFrame.maxY

    var bodyTextChars = 0
    var bodyContentArea = 0.0
    var hasLargeEmptyBodyArea = false

    for node in nodes where node.source == .ax && node.frame.centerY >= bodyTopDouble {
      if contentRoles.contains(node.role) {
        let labelTrimmed = node.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let valueTrimmed = (node.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        bodyTextChars += labelTrimmed.count + valueTrimmed.count

        let x1 = max(windowFrame.minX, CGFloat(node.frame.x))
        let y1 = max(bodyTop, CGFloat(node.frame.y))
        let x2 = min(bodyMaxX, CGFloat(node.frame.x + node.frame.width))
        let y2 = min(bodyMaxY, CGFloat(node.frame.y + node.frame.height))
        if x2 > x1 && y2 > y1 {
          bodyContentArea += Double((x2 - x1) * (y2 - y1))
        }
      }
      if containerRoles.contains(node.role) {
        let nodeArea = Double(max(0, node.frame.width) * max(0, node.frame.height))
        let valueEmpty = (node.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if nodeArea >= 0.20 * bodyArea && valueEmpty {
          hasLargeEmptyBodyArea = true
        }
      }
    }

    return (bodyTextChars < 40 && (bodyContentArea / bodyArea) < 0.05)
      || (hasLargeEmptyBodyArea && bodyTextChars < 40)
  }

  /// Runs Apple Vision text recognition off the main thread and converts hits into deduplicated
  /// `ocr:<n>` `DesktopNode`s in top-left window coordinates plus reading-order `readingText`.
  static func recognize(
    cgImage: CGImage,
    windowFrame: CGRect,
    existingAXNodes: [DesktopNode] = [],
    accurate: Bool = false
  ) async throws -> Output {
    let start = DispatchTime.now().uptimeNanoseconds
    let frameOriginX = Int(windowFrame.minX.rounded())
    let frameOriginY = Int(windowFrame.minY.rounded())
    let frameWidth = windowFrame.width > 0 ? windowFrame.width : CGFloat(cgImage.width)
    let frameHeight = windowFrame.height > 0 ? windowFrame.height : CGFloat(cgImage.height)

    let recognized: [(text: String, rect: DesktopRect)] = try await Task.detached(priority: .userInitiated) {
      let request = VNRecognizeTextRequest()
      request.recognitionLevel = accurate ? .accurate : .fast
      request.usesLanguageCorrection = accurate
      request.minimumTextHeight = 0.008
      let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
      try handler.perform([request])
      let observations = request.results ?? []
      var hits: [(String, DesktopRect)] = []
      hits.reserveCapacity(observations.count)
      for obs in observations {
        guard let candidate = obs.topCandidates(1).first else { continue }
        let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, candidate.confidence >= 0.35 else { continue }
        // Vision boundingBox uses normalized bottom-left origin. Convert to top-left window coords.
        let box = obs.boundingBox
        let rx = frameOriginX + Int((box.origin.x * frameWidth).rounded())
        let ry = frameOriginY + Int(((1.0 - box.origin.y - box.size.height) * frameHeight).rounded())
        let rw = max(4, Int((box.size.width * frameWidth).rounded()))
        let rh = max(4, Int((box.size.height * frameHeight).rounded()))
        hits.append((text, DesktopRect(x: rx, y: ry, width: rw, height: rh)))
      }
      return hits
    }.value

    let readingText = Self.assembleReadingLines(from: recognized).joined(separator: "\n")

    var nodes: [DesktopNode] = []
    var anchorCounts: [String: Int] = [:]
    var nextID = 1
    for (text, rect) in recognized {
      let normText = DesktopNode.normalize(text)
      let duplicatesAX = existingAXNodes.contains { ax in
        if ax.frame.iou(with: rect) > 0.35 { return true }
        return DesktopNode.normalize(ax.label) == normText && ax.frame.iou(with: rect) > 0.10
      }
      if duplicatesAX { continue }

      let baseKey = "ocrtext|\(normText)"
      let idx = anchorCounts[baseKey, default: 0]
      anchorCounts[baseKey] = idx + 1
      let node = DesktopNode(
        ref: "ocr:\(nextID)",
        role: "OCRText",
        label: String(text.prefix(120)),
        value: nil,
        frame: rect,
        enabled: true,
        secure: nil,
        source: .ocr,
        anchorKey: DesktopNode.makeAnchorKey(role: "OCRText", label: text, index: idx)
      )
      nodes.append(node)
      nextID += 1
    }

    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
    return Output(nodes: nodes, elapsedMs: elapsedMs, readingText: readingText)
  }
}

/// Optional on-demand local Apple Silicon MLX visual grounder seam.
/// Returns `nil` cleanly when no local MLX server is configured/running so L2 falls back to
/// `DesktopOCR` or L3 Cloud VLM without blocking.
protocol LocalVisualGrounder: Sendable {
  func ground(description: String, png: Data, width: Int, height: Int) async -> (x: Double, y: Double)?
}

struct MLXGrounderClient: LocalVisualGrounder {
  static let shared = MLXGrounderClient()

  var endpoint: URL? {
    if let env = ProcessInfo.processInfo.environment["SEREIN_MLX_GROUNDER_URL"],
       let url = URL(string: env), url.host == "127.0.0.1" || url.host == "localhost"
    {
      return url
    }
    if let saved = UserDefaults.standard.string(forKey: "serein.mlxGrounderURL"),
       let url = URL(string: saved), url.host == "127.0.0.1" || url.host == "localhost"
    {
      return url
    }
    return nil
  }

  func ground(description: String, png: Data, width: Int, height: Int) async -> (x: Double, y: Double)? {
    guard let base = endpoint else { return nil }
    var req = URLRequest(url: base.appendingPathComponent("ground"))
    req.httpMethod = "POST"
    req.timeoutInterval = 0.25
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let payload: [String: Any] = [
      "query": description,
      "width": width,
      "height": height,
      "image_b64": png.base64EncodedString(),
    ]
    req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
    do {
      let (data, resp) = try await URLSession.shared.data(for: req)
      guard (resp as? HTTPURLResponse)?.statusCode == 200,
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let x = obj["x"] as? Double,
            let y = obj["y"] as? Double,
            x >= 0, y >= 0
      else { return nil }
      return (x, y)
    } catch {
      return nil
    }
  }
}
