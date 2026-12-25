import CryptoKit
import Foundation

extension WireEvent {
  var attachmentIDs: [UUID] {
    guard let props = object["props"] as? Report, let items = props["$attachments"] as? [Report]
    else { return [] }
    return items.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) }
  }
}

struct Batch {
  var attachments: [UUID] = []
  let id = UUID()
  let body: Data
  let count: Int
  var attempts = 0
  var due = DispatchTime.now()
}

struct Outbox {
  var anonymous = UUID().uuidString
  var user: String?
  var distinctID: String { user ?? anonymous }
  var choice: Bool?
  var sample: Double?
  var groups = [String: String]()
  var properties = [String: Any]()
  var rows = [WireEvent]()
  var batches = [Batch]()
  var dropped = 0
  private var sequence = 0

  mutating func trim(to limit: Int) {
    var excess = rows.count + batches.reduce(0) { $0 + $1.count } - limit
    while excess > 0, let batch = batches.first {
      batches.removeFirst()
      dropped += batch.count
      excess -= batch.count
    }
    if excess > 0 {
      rows.removeFirst(excess)
      dropped += excess
    }
  }

  mutating func build(size: Int) {
    while !rows.isEmpty {
      let events = Array(rows.prefix(size))
      guard let data = Wire.batch(events, dropped: dropped), let body = gzip(data) else { return }
      batches.append(
        Batch(attachments: events.flatMap(\.attachmentIDs), body: body, count: events.count))
      rows.removeFirst(events.count)
      dropped = 0
    }
  }

  static func file(directory: URL?, key: String) -> URL {
    let root =
      directory
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("duckpanel")
    let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    return root.appendingPathComponent(name + ".json")
  }

  private static func decode(_ row: [String: Any]) -> WireEvent? {
    guard let name = row["event"] as? String, let time = row["time"] as? Int64,
      let id = row["distinct_id"] as? String, let props = row["props"] as? [String: Any],
      let event = WireEvent(
        name: name, time: time, distinctID: id, props: props, ttlDays: row["ttl_days"] as? Int,
        errorCapture: true, warn: { _ in })
    else { return nil }
    return event
  }

  mutating func appendJournal(_ event: WireEvent, to file: URL) throws {
    guard sequence < Int.max else { throw CocoaError(.fileWriteUnknown) }
    sequence += 1
    var line = try JSONSerialization.data(
      withJSONObject: ["seq": sequence, "event": event.object] as [String: Any])
    line.append(10)
    let fd = open(file.appendingPathExtension("journal").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { close(fd) }
    let written = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    guard written == line.count else { throw CocoaError(.fileWriteUnknown) }
  }

  mutating func replay(_ file: URL, warn: (String) -> Void) throws {
    let journal = file.appendingPathExtension("journal")
    guard FileManager.default.fileExists(atPath: journal.path) else { return }
    let data = try Data(contentsOf: journal)
    var malformed = false
    let lines = data.split(separator: 10, omittingEmptySubsequences: false)
    for line in lines.dropLast() {
      guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
        let seq = entry["seq"] as? Int, seq > 0, seq < Int.max
      else {
        malformed = true
        continue
      }
      guard seq > sequence else { continue }
      guard let row = entry["event"] as? [String: Any], let event = Self.decode(row)
      else {
        malformed = true
        continue
      }
      rows.append(event)
      sequence = seq
    }
    if malformed { warn("duckpanel: unreadable journal entry") }
    // The next append needs a clean line even if the startup snapshot fails.
    if let tail = lines.last, !tail.isEmpty {
      guard truncate(journal.path, off_t(tail.startIndex)) == 0 else {
        throw CocoaError(.fileWriteUnknown)
      }
    }
  }

  func save(_ file: URL) throws {
    var state: [String: Any] = [
      "journal_seq": sequence, "anonymous": anonymous, "properties": properties,
      "rows": rows.map(\.object), "dropped": dropped,
      "batches": batches.map {
        ["body": $0.body.base64EncodedString(), "count": $0.count, "attempts": $0.attempts]
          as [String: Any]
      },
    ]
    state["groups"] = groups
    state["sample"] = sample
    state["user"] = user
    state["choice"] = choice
    try JSONSerialization.data(withJSONObject: state).write(to: file, options: .atomic)
    try Data().write(to: file.appendingPathExtension("journal"))
  }

  static func load(_ file: URL) throws -> Outbox {
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard FileManager.default.fileExists(atPath: file.path) else { return Outbox() }
    let invalid = CocoaError(.fileReadCorruptFile)
    guard
      let state = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any],
      let dropped = state["dropped"] as? Int, (0...Int.max / 2).contains(dropped),
      let rows = state["rows"] as? [[String: Any]],
      let batches = state["batches"] as? [[String: Any]]
    else { throw invalid }
    var box = Outbox()
    if let sample = state["sample"] as? Double, (0..<1).contains(sample) { box.sample = sample }
    if let groups = state["groups"] as? [String: String], validGroups(groups) {
      box.groups = groups
    }
    box.dropped = dropped
    box.sequence = state["journal_seq"] as? Int ?? 0
    if state["anonymous"] != nil {
      guard let id = state["anonymous"] as? String, UUID(uuidString: id) != nil,
        let props = state["properties"] as? [String: Any]
      else { throw invalid }
      box.anonymous = id
      box.properties = props
      box.user = state["user"] as? String
      box.choice = state["choice"] as? Bool
    }
    for row in rows {
      guard let event = decode(row) else { throw invalid }
      box.rows.append(event)
    }
    for item in batches {
      guard let encoded = item["body"] as? String, let body = Data(base64Encoded: encoded),
        body.starts(with: [31, 139]), let count = item["count"] as? Int, (1...500).contains(count),
        let attempts = item["attempts"] as? Int, (0...9).contains(attempts)
      else { throw invalid }
      box.batches.append(Batch(body: body, count: count, attempts: attempts))
    }
    return box
  }
}
