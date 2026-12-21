import Foundation
import Testing

@testable import Duckpanel

private func line(_ n: Int) -> String {
  #"{"seq":\#(n),"event":{"event":"e\#(n)","time":1000,"distinct_id":"id","props":{}}}"# + "\n"
}

private func restore(_ server: Server, journal: String? = nil, snapshot: String? = nil) async throws
  -> [String]
{
  let file = Outbox.file(directory: server.directory, key: "a+b")
  try FileManager.default.createDirectory(at: server.directory, withIntermediateDirectories: true)
  try snapshot.map { try Data($0.utf8).write(to: file) }
  let log = file.appendingPathExtension("journal")
  try journal.map { try Data($0.utf8).write(to: log) }
  var options = server.options
  options.maxQueuedEvents = 100
  options.flushAt = 500
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  await client.flush()
  #expect((try? Data(contentsOf: log).count) ?? 0 == 0)
  return try server.requests.flatMap { try #require(unpack($0)["events"] as? [[String: Any]]) }
    .compactMap { $0["event"] as? String }
}

#if os(macOS)
  @Test func journalHardKill() async throws {
    let key = "DUCKPANEL_KILL_DIRECTORY"
    if let path = ProcessInfo.processInfo.environment[key] {
      var options = DuckpanelOptions(endpoint: URL(string: "http://127.0.0.1:0")!)
      options.storageDirectory = URL(fileURLWithPath: path)
      let client = Duckpanel.initialize(projectKey: "a+b", options: options)
      client.track("before")
      try #require(kill(getpid(), SIGKILL) == 0)
      pause()
      return
    }
    let server = try Server()
    defer { server.stop() }
    let child = Process()
    child.executableURL = Bundle.main.executableURL
    child.arguments = ["--testing-library", "swift-testing", "--filter", "journalHardKill"]
    if let index = CommandLine.arguments.firstIndex(of: "--test-bundle-path") {
      child.arguments?.insert(contentsOf: CommandLine.arguments[index...index + 1], at: 0)
    }
    child.environment = ProcessInfo.processInfo.environment.merging([key: server.directory.path]) {
      _, new in new
    }
    try child.run()
    child.waitUntilExit()
    try #require(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL)
    let file = Outbox.file(directory: server.directory, key: "a+b")
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(try Outbox.load(file).rows.isEmpty)
    #expect(try Data(contentsOf: file.appendingPathExtension("journal")).last == 10)
    #expect(try await restore(server) == ["before"])
  }
#endif

@Test func journalTornTail() async throws {
  let s = try Server()
  defer { s.stop() }
  #expect(try await restore(s, journal: line(1) + line(2).dropLast()) == ["e1"])
  #expect(s.messages.isEmpty)
}

@Test func journalAppendAfterFailedSnapshot() async throws {
  let s = try Server()
  defer { s.stop() }
  let file = Outbox.file(directory: s.directory, key: "a+b")
  var box = try Outbox.load(file)
  let journal = file.appendingPathExtension("journal")
  try Data((line(1) + #"{"seq":"#).utf8).write(to: journal)
  try box.replay(file) { _ in Issue.record("Unexpected replay warning") }

  // Block only the snapshot path, leaving the journal writable.
  try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
  #expect(throws: (any Error).self) { try box.save(file) }
  let event = try #require(
    WireEvent(
      name: "new", time: 1001, distinctID: "id", props: [:], ttlDays: nil,
      errorCapture: false, warn: { _ in }))
  try box.appendJournal(event, to: file)
  try FileManager.default.removeItem(at: file)

  #expect(try await restore(s) == ["e1", "new"])
  #expect(s.messages.isEmpty)
}

private let legacy =
  #"{"rows":[{"event":"old","time":1000,"distinct_id":"id","props":{}}],"batches":[],"dropped":0}"#

@Test func journalLegacy() async throws {
  let s = try Server()
  defer { s.stop() }
  #expect(try await restore(s, snapshot: legacy) == ["old"])
}

@Test func journalWatermark() async throws {
  let s = try Server()
  defer { s.stop() }
  let state = #"{"journal_seq":2,"# + legacy.dropFirst()
  #expect(
    try await restore(s, journal: line(1) + line(2) + line(3), snapshot: state) == ["old", "e3"])
}

@Test func journalMalformed() async throws {
  let s = try Server()
  defer { s.stop() }
  #expect(try await restore(s, journal: "{}\n{}\n" + line(1)) == ["e1"])
  #expect(s.messages == ["duckpanel: unreadable journal entry"])
}

@Test func journalCap() async throws {
  let s = try Server()
  defer { s.stop() }
  let names = try await restore(s, journal: (1...101).map(line).joined())
  #expect(names.count == 100)
  #expect(names.first == "e2")
}
