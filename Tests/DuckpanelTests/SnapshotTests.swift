import Foundation
import Testing

@testable import Duckpanel

#if DEBUG
  @Test func snapshotBurst() throws {
    let server = try Server([0])
    defer { server.stop() }
    var options = server.options
    options.flushAt = 500
    options.captureErrors = false
    let client = Duckpanel.initialize(projectKey: "a+b", options: options)
    defer { client.close() }
    let before = client.saveCounts
    for index in 1...2000 {
      client.track("burst")
      if index == 1 { #expect(client.saveCounts.writes == before.writes) }
    }
    let after = client.saveCounts
    #expect(after.appends - before.appends == 2000)
    #expect(after.writes - before.writes <= 8)
  }

  @Test func snapshotImmediate() async throws {
    let server = try Server()
    defer { server.stop() }
    let client = Duckpanel.initialize(projectKey: "a+b", options: server.options)
    var last = client.saveCounts.writes
    func check(_ action: String) {
      let current = client.saveCounts.writes
      #expect(current > last, "Missing snapshot for \(action)")
      last = current
    }
    client.identify("user")
    check("identify")
    client.register(["key": true])
    check("register")
    client.reset()
    check("reset")
    client.optOut()
    check("opt-out")
    await client.flush()
    check("opted-out flush")
    client.optIn()
    check("opt-in")
    await client.flush()
    check("empty flush")
    client.close()
    check("close")
  }
#endif

@Test func snapshotDeadline() async throws {
  let server = try Server()
  defer { server.stop() }
  let file = Outbox.file(directory: server.directory, key: "a+b")
  let journal = file.appendingPathExtension("journal")
  let client = Duckpanel.initialize(projectKey: "a+b", options: server.options)
  defer { client.close() }
  let debounce = Duration.milliseconds(100)
  let first = ContinuousClock.now
  client.track("first")
  try await Task.sleep(for: .milliseconds(60))
  client.track("last")
  let last = ContinuousClock.now
  try await Task.sleep(for: .milliseconds(60))
  let check = ContinuousClock.now
  // If either sleep overruns, the timer may legitimately save before the next track or check.
  if last - first < debounce && check - last < debounce {
    #expect(try Outbox.load(file).rows.isEmpty, "Both gaps were under the 100 ms debounce")
  } else {
    print(
      "Skipping early snapshot check because a gap reached 100 ms: \(last - first), \(check - last)"
    )
  }
  let end = DispatchTime.now() + .milliseconds(940)
  while DispatchTime.now() < end {
    if try Data(contentsOf: journal).isEmpty { break }
    try await Task.sleep(for: .milliseconds(10))
  }
  #expect(try Data(contentsOf: journal).isEmpty)
  #expect(try Outbox.load(file).rows.count == 2)
}

@Test func snapshotBeforeNextAttempt() async throws {
  let server = try Server([200, 0])
  defer { server.stop() }
  let file = Outbox.file(directory: server.directory, key: "a+b")
  var options = server.options
  options.flushAt = 1
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  defer { client.close() }
  client.track("first")
  client.track("second")
  let end = DispatchTime.now() + .seconds(2)
  while server.requests.count < 2 && DispatchTime.now() < end {
    try await Task.sleep(for: .milliseconds(10))
  }
  let requests = server.requests
  try #require(requests.count == 2)
  #expect(try Outbox.load(file).batches.map(\.body) == [requests[1]])
}
