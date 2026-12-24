#if os(macOS)
  import AppKit
  import Testing
  @testable import Duckpanel

  @Test @MainActor func exitRunLifecycle() async throws {
    let server = try Server()
    defer { server.stop() }
    var o = server.options
    o.notificationCenter = NotificationCenter()
    let file = Outbox.file(directory: server.directory, key: "a+b").deletingPathExtension()
      .appendingPathExtension("run")
    func read() throws -> Report {
      try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! Report
    }
    let client = Duckpanel.initialize(projectKey: "a+b", options: o)
    defer { client.close() }
    await client.saved()
    #expect(try read()["ended"] as? Bool == false)
    o.notificationCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    client.screen("Cart")
    await client.saved()
    #expect(try read()["foreground"] as? Bool == true)
    #expect(try read()["screen"] as? String == "Cart")
    o.notificationCenter.post(name: NSApplication.didResignActiveNotification, object: nil)
    #expect(try read()["foreground"] as? Bool == false)
    o.notificationCenter.post(name: NSApplication.willTerminateNotification, object: nil)
    #expect(try read()["ended"] as? Bool == true)
  }
#endif
#if os(macOS)
  private let current = ExitRecords.Run(
    version: "1", build: "2", os: "3", boot: "4", debugger: false)
  @Test(arguments: [
    "background", "ended", "debugger", "unknown", "version", "build", "os", "boot", "empty", "hang",
    "simulator", "catalyst", "macos", "watchos", "ios", "tvos", "visionos",
  ])
  func exitConditions(_ mode: String) {
    var run = current
    run.foreground = mode != "background"
    run.ended = mode == "ended"
    if mode == "debugger" { run.debugger = true }
    if mode == "unknown" { run.debugger = nil }
    if mode == "version" { run.version = "2" }
    if mode == "build" { run.build = "3" }
    if mode == "os" { run.os = "4" }
    if mode == "boot" { run.boot = "5" }
    if mode == "empty" { run.boot = "" }
    let allowed = ["ios", "tvos", "visionos"]
    let platform = mode.hasSuffix("os") ? mode : "ios"
    let result = ExitRecords.deducesOOM(
      run, current: current, platform: platform, simulator: mode == "simulator",
      onMac: mode == "catalyst", hang: mode == "hang")
    #expect(result == allowed.contains(mode))
  }

  @Test func recoverWithoutSource() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    var previous = current
    previous.foreground = true
    try JSONEncoder().encode(previous).write(to: path)
    func recover(_ platform: String) -> Report? {
      ExitRecords.recover(
        path, current: current, platform: platform, hang: path.appendingPathExtension("hang"),
        source: nil, metadata: [:])
    }
    #expect(recover("macos") == nil)
    #expect(recover("ios")?["$mechanism"] as? String == "oom")
  }

  @Test(arguments: [
    "confirmed", "oom", "anr", "exit", "crash", "bad", "emptyBody", "hang", "both", "off", "out",
  ])
  func exitRecovery(_ mode: String) async throws {
    let server = try Server()
    defer { server.stop() }
    var o = server.options
    o.captureErrors = mode != "off"
    o.optOutByDefault = mode == "out"
    o.performance.hangs = mode == "hang"
    try FileManager.default.createDirectory(at: server.directory, withIntermediateDirectories: true)
    let file = Outbox.file(directory: server.directory, key: "a+b")
    let base = file.deletingPathExtension()
    let path = base.appendingPathExtension("run")
    let hang = base.appendingPathExtension("hang")
    var run = current
    run.foreground = true
    run.screen = "Home"
    try JSONEncoder().encode(run).write(to: path)
    if ["both", "hang", "off", "out"].contains(mode) {
      try Data(#"{"$error_type":"Hang","$fatal":true}"#.utf8).write(to: hang)
    }
    if ["crash", "bad", "emptyBody", "off", "out"].contains(mode) {
      if mode == "emptyBody" {
        try Data("{}\n\0\0".utf8).write(to: FatalWriter.path(file))
      } else {
        try Data((mode == "bad" ? "broken" : "{}\nFailure\0message\0").utf8).write(
          to: FatalWriter.path(file))
      }
    }
    o.exitRecordSource = { previous, hasHang in
      if ["crash", "off", "out"].contains(mode) { Issue.record("Unexpected exit read") }
      if mode == "confirmed" { return .oom }
      if mode == "exit" { return .exit("Killed") }
      if mode == "hang" || mode == "oom" {
        guard let previous else { return nil }
        return ExitRecords.deducesOOM(
          previous, current: current, platform: "ios", simulator: false, onMac: false,
          hang: hasHang)
          ? .oomProbable : nil
      }
      return .anr
    }
    o.beforeSend = { report in
      var copy = report
      copy["checked"] = true
      return copy
    }
    let client = Duckpanel.initialize(projectKey: "a+b", options: o)
    await client.flush()
    client.close()
    #expect(!FileManager.default.fileExists(atPath: hang.path))
    let rows = try server.events().filter { $0["event"] as? String == "$error" }
    if mode == "off" || mode == "out" {
      #expect(rows.isEmpty)
      #expect(!FileManager.default.fileExists(atPath: path.path))
      return
    }
    #expect(try JSONDecoder().decode(ExitRecords.Run.self, from: Data(contentsOf: path)).ended)
    #expect(rows.count == 1)
    let props = try #require(rows.first?["props"] as? Report)
    let type =
      [
        "crash": "Failure", "hang": "Hang", "exit": "Killed", "confirmed": "OutOfMemory",
        "oom": "OutOfMemory",
      ][mode] ?? "ANR"
    #expect(props["$error_type"] as? String == type)
    #expect(props["checked"] as? Bool == true)
    #expect(props["$fatal"] as? Bool == true)
    if mode == "crash" || mode == "hang" { return }
    #expect(
      props["$mechanism"] as? String
        == (["confirmed": "oom", "oom": "oom", "exit": "exit"][mode] ?? "anr"))
    #expect(props["$probable"] as? Bool == (mode == "oom" ? true : nil))
    #expect(props["$screen_name"] as? String == "Home")
    #expect(props["$handled"] as? Bool == false)
    for key in ["$trail", "$frames"] { #expect((props[key] as? [Report])?.isEmpty == true) }
  }
#endif
