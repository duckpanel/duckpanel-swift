import Foundation
import OSLog

func readLog(store: () throws -> OSLogStore = { try OSLogStore(scope: .currentProcessIdentifier) })
  -> [String]
{
  let predicate = NSPredicate(format: "NOT (subsystem BEGINSWITH %@)", "com.apple.")
  guard let store = try? store() else { return [] }
  let start = store.position(date: Date().addingTimeInterval(-600))
  guard let entries = try? store.getEntries(at: start, matching: predicate) else {
    return []
  }
  return readLog(
    entries: entries.lazy.map { entry -> LogEntry? in
      guard let log = entry as? OSLogEntryLog else { return nil }
      return LogEntry(
        date: log.date, level: log.level, subsystem: log.subsystem,
        category: log.category, composedMessage: log.composedMessage)
    })
}

package struct LogEntry: Equatable {
  let date: Date
  let level: OSLogEntryLog.Level
  let subsystem: String
  let category: String
  let composedMessage: String
}

package func readLog(entries: some Sequence<LogEntry?>) -> [String] {
  let deadline = DispatchTime.now() + 1
  var newest = [LogEntry]()
  for entry in entries {
    guard DispatchTime.now() < deadline else { break }
    guard let log = entry else { continue }
    guard !newest.contains(log) else { continue }
    if newest.count == 500 {
      guard log.date >= newest[0].date else { continue }
      newest.removeFirst()
    }
    let previous = newest.lastIndex { $0.date <= log.date } ?? -1
    newest.insert(log, at: previous + 1)
  }

  let date = ISO8601DateFormatter()
  date.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
  return newest.map { log in
    let level: String
    switch log.level {
    case .debug: level = "debug"
    case .info: level = "info"
    case .notice: level = "notice"
    case .error: level = "error"
    case .fault: level = "fault"
    default: level = "undefined"
    }
    let source = log.subsystem.isEmpty ? "" : "\(log.subsystem)[\(log.category)] "
    let message = log.composedMessage.split(
      omittingEmptySubsequences: false, whereSeparator: \.isNewline
    ).joined(separator: " ")
    return "\(date.string(from: log.date)) \(level) \(source)\(message)"
  }
}
