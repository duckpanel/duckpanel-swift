import Foundation

public enum AttachOn: Sendable { case unhandled, all }
public enum AttachmentKind: String, Sendable { case screenshot, log }
public struct AttachmentInfo: Sendable {
  public let kind: AttachmentKind
  public let screenName: String?
  public let errorType: String
  public let handled: Bool
  public let fatal: Bool
  public var lines: [String]
}

package protocol ScreenshotSource: Sendable {
  func blocked(deadline: DispatchTime) -> Bool
  func capture(mask: Bool, deadline: DispatchTime) -> Picture?
}
package struct Picture {
  let contentType: String
  let encode: (Int) -> Data?
  package init(contentType: String, encode: @escaping (Int) -> Data?) {
    self.contentType = contentType
    self.encode = encode
  }
}

struct Attachment {
  var id = UUID()
  let kind: AttachmentKind
  let contentType: String
  let data: Data
  let capturedAt: Int64
  var token: String?
  var attempts = 0
  var due = DispatchTime.now()
  var descriptor: Report {
    ["id": id.uuidString.lowercased(), "kind": kind.rawValue, "bytes": data.count]
  }
}

private final class ScreenshotWindow: @unchecked Sendable {
  static let shared = ScreenshotWindow()
  private let lock = NSLock()
  private var busy = false
  private var last = -Double.infinity

  func begin(_ now: Double) -> Bool {
    lock.withLock {
      guard !busy, now - last >= 2000 else { return false }
      busy = true
      return true
    }
  }
  func finish(_ time: Double?) {
    lock.withLock {
      if let time { last = time }
      busy = false
    }
  }
}

struct Attachments: Sendable {
  let screenshot: (any ScreenshotSource)?
  let log: (@Sendable () -> [String])?
  let mode: AttachOn
  let excluded: [String]
  let mask: Bool
  let veto: (@Sendable (inout AttachmentInfo) throws -> Bool)?
  let now: @Sendable () -> Double
  let clock: @Sendable () -> Int64

  init?(_ o: DuckpanelOptions) {
    screenshot = o.attachScreenshot ? o.screenshotSource : nil
    log = o.attachLogs ? o.logSource : nil
    guard screenshot != nil || log != nil else { return nil }
    mode = o.attachOn
    excluded = o.noScreenshotOn
    mask = o.mask
    veto = o.beforeAttachment
    now = o.monotonicClock
    clock = o.clock
  }

  static func hasRoom(count: Int, bytes: Int) -> Bool { count < 10 && bytes < 5_242_880 }

  func eligible(_ report: Report) -> Bool {
    report["$mechanism"] as? String == "exception"
      && (mode == .all || report["$handled"] as? Bool == false || report["$fatal"] as? Bool == true)
  }

  func excludes(_ screen: String?) -> Bool {
    guard let screen else { return !excluded.isEmpty }
    return excluded.contains { pattern in
      let expression = pattern.components(separatedBy: "*").map(
        NSRegularExpression.escapedPattern(for:)
      ).joined(separator: ".*")
      return screen.range(of: "(?s)\\A" + expression + "\\z", options: .regularExpression) != nil
    }
  }

  func picture(_ input: AttachmentInfo) -> Picture? {
    guard let source = screenshot else { return nil }
    var info = input
    let window = ScreenshotWindow.shared
    guard window.begin(now()) else { return nil }
    var taken: Double?
    defer { window.finish(taken) }
    let deadline = DispatchTime.now() + 1
    guard !excludes(info.screenName), !source.blocked(deadline: deadline), keep(&info),
      let picture = source.capture(mask: mask, deadline: deadline)
    else { return nil }
    taken = now()
    return picture
  }

  private func keep(_ info: inout AttachmentInfo) -> Bool {
    guard let veto else { return true }
    return (try? veto(&info)) == true
  }

  // A rendered picture is handed off once to the encoding worker, never shared.
  enum Shot: @unchecked Sendable {
    case pending
    case rendered(Picture?)
  }

  func collect(
    _ report: Report, count: Int, bytes: Int, shot: Shot = .pending,
    cancelled: () -> Bool = { false }
  )
    -> [Attachment]
  {
    func info(_ kind: AttachmentKind, _ lines: [String] = []) -> AttachmentInfo {
      AttachmentInfo(
        kind: kind, screenName: report["$screen_name"] as? String,
        errorType: report["$error_type"] as? String ?? "",
        handled: report["$handled"] as? Bool == true, fatal: report["$fatal"] as? Bool == true,
        lines: lines)
    }
    var items = [Attachment]()
    var total = bytes
    let image: Picture?
    switch shot {
    case .pending:
      image = picture(info(.screenshot))
    case .rendered(let result): image = result
    }
    if let picture = image, !cancelled(), let first = picture.encode(0) {
      if let data = first.count > 307200 ? picture.encode(1) : first,
        !data.isEmpty, data.count <= 307200, total + data.count <= 5_242_880
      {
        items.append(
          Attachment(
            kind: .screenshot, contentType: picture.contentType, data: data, capturedAt: clock()))
        total += data.count
      }
    }
    guard !cancelled() else { return [] }
    if let log, Self.hasRoom(count: count + items.count, bytes: total) {
      var entry = info(.log, log())
      if !cancelled(), !entry.lines.isEmpty, keep(&entry), let data = Self.logData(entry.lines),
        total + data.count <= 5_242_880
      {
        items.append(
          Attachment(kind: .log, contentType: "text/plain", data: data, capturedAt: clock()))
      }
    }
    return items
  }

  static func accepted(_ items: [Attachment], count: Int, bytes: Int) -> [Attachment] {
    var total = bytes
    var accepted = [Attachment]()
    for item in items where count + accepted.count < 10 && total + item.data.count <= 5_242_880 {
      accepted.append(item)
      total += item.data.count
    }
    return accepted
  }

  static func logData(_ lines: [String]) -> Data? {
    var kept = [String]()
    var remaining = 262144
    for line in lines.suffix(500).reversed() {
      let text = cut(line, 2048)
      guard text.utf8.count <= remaining else { break }
      kept.append(text)
      remaining -= text.utf8.count + 1
    }
    guard !kept.isEmpty else { return nil }
    return gzip(Data(kept.reversed().joined(separator: "\n").utf8))
  }
}
