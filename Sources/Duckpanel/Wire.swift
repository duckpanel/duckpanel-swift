import Foundation

struct WireEvent {
  let object: [String: Any]
  init(snapshot: [String: Any]) { object = snapshot }

  init?(
    name: String, time: Int64, distinctID: String, props: [String: Any], ttlDays: Int? = nil,
    errorCapture: Bool = false, warn: (String) -> Void
  ) {
    if let reason = validationError(name: name, props: props, errorCapture: errorCapture) {
      warn("duckpanel: " + reason)
      return nil
    }
    guard !distinctID.isEmpty, ttlDays.map({ (1...3650).contains($0) }) ?? true else {
      warn("duckpanel: invalid distinct_id or ttl_days")
      return nil
    }
    var row: [String: Any] = [
      "event": name, "time": time, "distinct_id": distinctID, "props": props,
    ]
    if let ttlDays { row["ttl_days"] = ttlDays }
    object = row
  }
}

enum Wire {
  static func path(key: String) -> String {
    let encoded =
      key.addingPercentEncoding(
        withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? ""
    return "/v1/batch?key=" + encoded
  }

  static func batch(_ events: [WireEvent], id: UUID = UUID(), dropped: Int = 0) -> Data? {
    guard (1...500).contains(events.count), dropped >= 0 else { return nil }
    var sdk: [String: Any] = ["name": SDK.name, "version": SDK.version]
    if dropped > 0 { sdk["dropped"] = dropped }
    let body: [String: Any] = [
      "batch_id": id.uuidString.lowercased(), "sdk": sdk, "events": events.map(\.object),
    ]
    return try? JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes)
  }
}
