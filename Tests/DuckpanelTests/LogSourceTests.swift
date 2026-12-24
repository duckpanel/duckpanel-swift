import Foundation
import OSLog
import Testing

@testable import Duckpanel

@Test func currentProcessLog() throws {
  let subsystem = "test.duckpanel.\(UUID())"
  let logger = Logger(subsystem: subsystem, category: "capture")
  logger.error("first\nline")
  Logger(subsystem: "com.apple." + subsystem, category: "capture").error("excluded")
  logger.error("last")
  let read = try #require(DuckpanelOptions().logSource)
  func messages(endingWith suffix: String) -> [String] {
    let deadline = Date().addingTimeInterval(30)
    var lines: [String]
    repeat {
      lines = read().filter { $0.contains(subsystem) }
      if lines.contains(where: { $0.hasSuffix(suffix) }) { break }
      Thread.sleep(forTimeInterval: 0.1)
    } while Date() < deadline
    return lines
  }

  let lines = messages(endingWith: " last")
  try #require(lines.count == 2, "\(lines)")
  for (line, message) in zip(lines, ["first line", "last"]) {
    #expect(
      line.range(of: #"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z "#, options: .regularExpression)
        != nil)
    #expect(line.dropFirst(25) == "error \(subsystem)[capture] \(message)")
  }
  for index in 0...500 {
    logger.error("limit \(index, privacy: .public)")
  }
  let batch = messages(endingWith: " limit 500")
  let messages = batch.map { String($0.dropFirst(25)) }
  let expected = (1...500).map { "error \(subsystem)[capture] limit \($0)" }
  func mismatchDetails() -> String {
    var differences = [String]()
    for index in 0..<max(messages.count, expected.count) {
      let actual = messages.indices.contains(index) ? messages[index] : "<missing>"
      let wanted = expected.indices.contains(index) ? expected[index] : "<missing>"
      if actual != wanted {
        differences.append("Line \(index + 1): expected \(wanted), saw \(actual)")
        if differences.count == 3 { break }
      }
    }
    return differences.joined(separator: "\n")
  }
  #expect(messages == expected, "Saw \(messages.count) lines\n\(mismatchDetails())")

}

@Test func unavailableLogStore() {
  let lines = readLog { throw CocoaError(.fileReadUnknown) }
  #expect(lines.isEmpty)
}

@Test func duplicateLogEntries() {
  func entry(_ offset: TimeInterval) -> LogEntry {
    LogEntry(
      date: Date(timeIntervalSinceReferenceDate: offset), level: .error,
      subsystem: "test", category: "capture", composedMessage: "same")
  }
  let first = entry(0)
  #expect(readLog(entries: [first, first]).count == 1)
  #expect(readLog(entries: [first, entry(0.000001)]).count == 2)
}
