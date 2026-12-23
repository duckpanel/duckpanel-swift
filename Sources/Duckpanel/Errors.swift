import Foundation

typealias Report = [String: Any]

struct ErrorLimiter {
  private struct Key: Hashable {
    let type, message, function, file: String?
    let line: Int?
    init(_ report: Report) {
      type = report["$error_type"] as? String
      message = report["$error_message"] as? String
      let top = (report["$frames"] as? [Report])?.first { $0["in_app"] as? Bool == true }
      function = top?["function"] as? String
      file = top?["file"] as? String
      line = top?["line"] as? Int
    }
  }
  private struct Window {
    var times = [Int64]()
    var suppressed = 0
    var seen: UInt64 = 0
  }
  private var windows = [Key: Window]()
  private var sequence: UInt64 = 0
  var count: Int { windows.count }

  // nil suppresses this report. Even suppressed sightings refresh recency.
  mutating func admit(_ report: Report, at time: Int64) -> Int? {
    let key = Key(report)
    if windows[key] == nil, count == 1000 {
      windows = windows.filter { time - ($0.value.times.last ?? time) < 60000 }
    }
    if windows[key] == nil, count == 1000,
      let oldest = windows.min(by: { $0.value.seen < $1.value.seen })
    {
      windows.removeValue(forKey: oldest.key)
    }
    sequence &+= 1
    var window = windows[key] ?? Window()
    window.seen = sequence
    defer { windows[key] = window }
    window.times.removeAll { time - $0 >= 60000 }
    guard window.times.count < 5 else {
      window.suppressed += 1
      return nil
    }
    window.times.append(time)
    let repeats = window.suppressed
    window.suppressed = 0
    return repeats
  }
}

private func cut(_ text: String, _ limit: Int = 1024) -> String {
  guard text.utf8.count > limit else { return text }
  var bytes = text.utf8.prefix(limit)
  while !bytes.isEmpty {
    if let result = String(bytes: bytes, encoding: .utf8) { return result }
    bytes = bytes.dropLast()
  }
  return ""
}

private func size(_ object: Report) -> Int {
  guard JSONSerialization.isValidJSONObject(object) else { return .max }
  return
    (try? JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes).count)
    ?? .max
}

struct ErrorReports {
  private(set) var trail = [Report]()
  var limiter = ErrorLimiter()

  mutating func clear() { trail.removeAll() }

  mutating func track(_ name: String, kind: String = "event", props: Report, time: Int64) {
    trail.append(Self.crumb(["t": time, "kind": kind, "message": name, "data": props]))
    if trail.count > 100 { trail.removeFirst() }
  }

  private static func sanitized(_ value: Any) -> Any {
    if let object = value as? Report {
      var result = Report()
      for (key, item) in object {
        let field = key.lowercased().replacingOccurrences(of: "_", with: "")
        switch field {
        case "headers", "body", "requestbody", "responsebody", "requestheaders", "responseheaders",
          "query", "querystring":
          continue
        case "url", "requesturl", "responseurl":
          if let url = item as? String { result[key] = String(url.prefix { $0 != "?" }) }
        default: result[key] = sanitized(item)
        }
      }
      return result
    }
    if let items = value as? [Any] { return items.map(sanitized) }
    return value
  }

  private static func crumb(_ value: Report) -> Report {
    var message = cut(value["message"] as? String ?? "", 2048)
    var result: Report = [
      "t": value["t"] as? Int64 ?? 0,
      "kind": value["kind"] as? String == "screen" ? "screen" : "event", "message": message,
    ]
    if let data = value["data"] as? Report, size(data) <= 2048 {
      result["data"] = sanitized(data)
    }
    if size(result) > 2048 { result["data"] = nil }
    while size(result) > 2048 {
      message = cut(message, message.utf8.count * 9 / 10)
      result["message"] = message
    }
    return result
  }

  static func normalize(_ report: inout Report) {
    for key in [
      "$error_type", "$release", "$debug_id", "$update_id", "$environment", "$error_message",
    ] {
      if let text = report[key] as? String {
        report[key] = cut(text, key == "$error_message" ? 8192 : 1024)
      }
    }
    report["$frames"] = ((report["$frames"] as? [Report]) ?? []).prefix(100).map { frame in
      frame.mapValues { value -> Any in
        if let text = value as? String { return cut(text) }
        return value
      }
    }
    report["$trail"] = ((report["$trail"] as? [Report]) ?? []).suffix(100).map(crumb)
    if let context = report["$context"] as? Report, !JSONSerialization.isValidJSONObject(context) {
      report["$context"] = nil
    }
  }

  static func budget(_ props: Report, registered: Report) -> Report? {
    let merged = registered.merging(props) { _, new in new }
    if size(merged) <= 65536 { return merged }
    var result = props
    // Subtract each serialized element and its comma instead of encoding the whole report per cut.
    var bytes = size(result)
    guard bytes != .max else { return nil }
    for key in ["$trail", "$frames"] where bytes > 65536 {
      var items = result[key] as? [Report] ?? []
      while bytes > 65536 && !items.isEmpty {
        let item = key == "$trail" ? items.removeFirst() : items.removeLast()
        bytes -= size(item) + (items.isEmpty ? 0 : 1)
      }
      result[key] = items
    }
    if bytes > 65536 { result["$context"] = nil }
    return size(result) <= 65536 ? result : nil
  }
}
