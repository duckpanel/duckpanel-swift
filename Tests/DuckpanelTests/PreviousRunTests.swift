#if os(macOS)
  import Foundation
  import Testing
  @testable import Duckpanel

  // Recovery runs inside initialize, before the client accepts events, so the new run's
  // crumb is tracked right after it and must not reach the recovered report.
  private func recovered(
    _ server: Server, recordTime: Int64? = nil, expectedTime: Int64 = 9_000_000
  )
    async throws -> Report
  {
    var o = server.options
    o.release = "new"
    o.appVersion = "2.0"
    o.environment = "new"
    o.clock = { 9_000_000 }
    o.performance.hangs = true
    o.hangErrorMs = 2000
    o.exitRecordSource = { previous, hasHang in
      previous == nil || hasHang ? nil : (.anr, recordTime)
    }
    let client = Duckpanel.initialize(projectKey: "a+b", options: o)
    await client.flush()
    let initial = try JSONDecoder().decode(
      ExitRecords.Run.self, from: Data(contentsOf: paths(server).run))
    client.track("new-crumb")
    await client.flush()
    client.close()
    let rows = try server.events()
    let errors = rows.filter { $0["event"] as? String == "$error" }
    #expect(errors.count == 1)
    #expect(errors.first?["time"] as? Int64 == expectedTime)
    let props = try #require(errors.first?["props"] as? Report)
    let current = rows.first { $0["event"] as? String == "new-crumb" }?["props"] as? Report
    #expect(props["time"] == nil)
    #expect(props["$session_start"] == nil)
    #expect(current?["$session_start"] as? Bool == true)
    #expect(current?["$release"] as? String == "new")
    #expect(current?["$session_id"] as? String == initial.session)
    #expect(current?["$session_id"] as? String != props["$session_id"] as? String)
    let trail = try #require(props["$trail"] as? [Report])
    #expect(!trail.contains { $0["message"] as? String == "new-crumb" })
    return props
  }

  private func paths(_ server: Server) throws -> (file: URL, run: URL, hang: URL) {
    try FileManager.default.createDirectory(at: server.directory, withIntermediateDirectories: true)
    let file = Outbox.file(directory: server.directory, key: "a+b")
    let base = file.deletingPathExtension()
    return (file, base.appendingPathExtension("run"), base.appendingPathExtension("hang"))
  }

  private let oldRun = ExitRecords.Run(
    version: "1", build: "2", os: "3", boot: "4", debugger: false)

  @Test(arguments: [nil, 2000] as [Int64?])
  func exitRecordCarriesThePreviousRun(recordTime: Int64?) async throws {
    let server = try Server()
    defer { server.stop() }
    var run = oldRun
    run.time = 1000
    run.environment = "old"
    run.screen = "Home"
    run.release = "old"
    run.appVersion = "1.0"
    run.session = "previous-session"
    try JSONEncoder().encode(run).write(to: paths(server).run)
    try saveGroups(server)
    let props = try await recovered(
      server, recordTime: recordTime, expectedTime: recordTime ?? 1000)
    #expect(props["$groups"] as? [String: String] == ["team": "old"])
    #expect(props["$environment"] as? String == "old")
    #expect(props["$mechanism"] as? String == "anr")
    #expect(props["$release"] as? String == "old")
    #expect(props["$app_version"] as? String == "1.0")
    #expect(props["$session_id"] as? String == "previous-session")
    #expect(props["$screen_name"] as? String == "Home")
    #expect((props["$trail"] as? [Report])?.isEmpty == true)
  }

  @Test func exitRecordFromAnOlderRunFileLeavesOutWhatItLacks() async throws {
    let server = try Server()
    defer { server.stop() }
    // A run file written before release, app version and session were saved.
    try Data(
      #"{"version":"1","build":"2","os":"3","boot":"4","foreground":true,"ended":false}"#.utf8
    )
    .write(to: paths(server).run)
    let props = try await recovered(server)
    #expect(props["$mechanism"] as? String == "anr")
    for key in ["$environment", "$release", "$app_version", "$session_id", "$screen_name"] {
      #expect(props[key] == nil, "\(key)")
    }
    #expect((props["$trail"] as? [Report])?.isEmpty == true)
  }

  @Test func runFileKeepsTheRunsIdentity() async throws {
    let server = try Server()
    defer { server.stop() }
    var o = server.options
    let clock = TestTime()
    o.clock = { Int64(clock.read()) }
    o.environment = "live"
    o.release = "r1"
    o.appVersion = "3.1"
    let client = Duckpanel.initialize(projectKey: "a+b", options: o)
    defer { client.close() }
    client.track("one")
    await client.flush()
    let path = try paths(server).run
    func read() throws -> ExitRecords.Run {
      try JSONDecoder().decode(ExitRecords.Run.self, from: Data(contentsOf: path))
    }
    let session = try server.events().last?["props"] as? Report
    #expect(try read().release == "r1")
    #expect(try read().appVersion == "3.1")
    #expect(try read().session == session?["$session_id"] as? String)
    #expect(try read().environment == "live")
    #expect(try read().time == 1000)
    clock.set(2000)
    client.screen("Cart")
    await client.flush()
    #expect(try read().time == 2000)
    client.reset()
    client.track("two")
    await client.flush()
    let next = try server.events().last?["props"] as? Report
    #expect(next?["$session_id"] as? String != session?["$session_id"] as? String)
    #expect(try read().session == next?["$session_id"] as? String)
    client.optOut()
    client.optIn()
    client.track("three")
    await client.flush()
    let after = try server.events().last?["props"] as? Report
    #expect(try read().release == "r1")
    #expect(try read().appVersion == "3.1")
    #expect(try read().session == after?["$session_id"] as? String)
  }

  // A stamped file carries the crash's own time; an older file falls back to the run file's.
  @Test(arguments: ["exception", "signal"], [5000, nil, 3000] as [Int64?])
  func fatalRecordCarriesThePreviousRun(_ kind: String, time: Int64?) async throws {
    let server = try Server()
    defer { server.stop() }
    // The old run had no app version; its header keeps its own release and session.
    let crumb = #"{"kind":"screen","message":"Cart","time":1}"#
    let stamp = time == 5000 ? Data([0xff]) + Data("T5000\0".utf8) : Data()
    let body =
      kind == "signal"
      ? Data([0xff]) + Data("SIG\0SIGSEGV\0Segmentation fault\0\(crumb)\n".utf8)
      : Data("Failure\0message\0\(crumb)\n".utf8)
    let header = Data(#"{"$release":"old","$session_id":"previous-session"}"#.utf8) + Data([10])
    try (header + stamp + body).write(to: FatalWriter.path(paths(server).file))
    if time != nil {
      var run = oldRun
      run.time = 3000
      try JSONEncoder().encode(run).write(to: paths(server).run)
    }
    try saveGroups(server)
    let props = try await recovered(server, expectedTime: time ?? 9_000_000)
    #expect(props["$groups"] as? [String: String] == ["team": "old"])
    #expect(props["$error_type"] as? String == (kind == "signal" ? "SIGSEGV" : "Failure"))
    #expect(props["$mechanism"] as? String == kind)
    #expect(props["$release"] as? String == "old")
    #expect(props["$app_version"] == nil)
    #expect(props["$session_id"] as? String == "previous-session")
    #expect(props["$screen_name"] as? String == "Cart")
    #expect((props["$trail"] as? [Report])?.map { $0["message"] as? String } == ["Cart"])
  }

  private let address = UInt(
    bitPattern: unsafeBitCast(
      { () in } as @convention(c) () -> Void, to: UnsafeRawPointer.self))

  @Test func savedHangCarriesThePreviousRun() async throws {
    let server = try Server()
    defer { server.stop() }
    var o = server.options
    o.clock = { 1234 }
    o.environment = "old"
    o.release = "old"
    o.appVersion = "1.0"
    o.performance.hangs = true
    o.hangErrorMs = 2000
    let previous = Duckpanel.initialize(projectKey: "a+b", options: o)
    previous.group("team", id: "old")
    previous.screen("Home")
    previous.track("old-crumb")
    previous.holdHang([address])
    await previous.flush()
    let hangPath = try paths(server).hang
    let saved = try Data(contentsOf: hangPath)
    let session = try server.events().last?["props"] as? Report
    previous.close()
    // Restore the on-disk state a killed process would leave behind.
    try saved.write(to: hangPath, options: .atomic)
    try FileManager.default.removeItem(at: paths(server).run)
    let props = try await recovered(server, expectedTime: 1234)
    #expect(props["$groups"] as? [String: String] == ["team": "old"])
    #expect(props["$environment"] as? String == "old")
    #expect(props["$mechanism"] as? String == "hang")
    #expect(props["$release"] as? String == "old")
    #expect(props["$app_version"] as? String == "1.0")
    #expect(props["$session_id"] as? String == session?["$session_id"] as? String)
    #expect(props["$screen_name"] as? String == "Home")
    #expect((props["$trail"] as? [Report])?.last?["message"] as? String == "old-crumb")
  }

  @Test(arguments: [false, true])
  func savedHangWithoutAnAppVersionLeavesItOut(hasRun: Bool) async throws {
    let server = try Server()
    defer { server.stop() }
    try Data(
      #"{"$error_type":"Hang","$mechanism":"hang","$fatal":true,"$handled":false,"$session_id":"previous-session","$trail":[]}"#
        .utf8
    ).write(to: paths(server).hang)
    if hasRun {
      var run = oldRun
      run.time = 3000
      try JSONEncoder().encode(run).write(to: paths(server).run)
    }
    let props = try await recovered(server, expectedTime: hasRun ? 3000 : 9_000_000)
    #expect(props["$mechanism"] as? String == "hang")
    #expect(props["$release"] == nil)
    #expect(props["$app_version"] == nil)
    #expect(props["$session_id"] as? String == "previous-session")
  }
#endif

#if os(macOS)
  private func saveGroups(_ server: Server, type: String = "team") throws {
    let file = try paths(server).run.deletingPathExtension().appendingPathExtension("groups")
    try JSONEncoder().encode([type: "old"]).write(to: file)
  }

  @Test(arguments: [true, false])
  func groupRecoveryWithoutValidSnapshot(missing: Bool) async throws {
    let server = try Server()
    defer { server.stop() }
    let files = try paths(server)
    var box = Outbox()
    box.groups = ["team": "current"]
    try box.save(files.file)
    try JSONEncoder().encode(oldRun).write(to: files.run)
    if !missing { try saveGroups(server, type: "Invalid") }
    let props = try await recovered(server)
    #expect(props["$groups"] == nil)
  }
#endif
