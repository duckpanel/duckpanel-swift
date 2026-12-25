import Foundation
import Testing

@testable import Duckpanel

@Test func expiredWindowsLeaveBeforeActiveWindows() {
  var full = ErrorLimiter()
  for _ in 0..<5 { _ = full.admit(["$error_type": "old"], at: 0) }
  for _ in 0..<5 { _ = full.admit(["$error_type": "active"], at: 100) }
  for i in 2..<1000 { _ = full.admit(["$error_type": String(i)], at: 100) }
  _ = full.admit(["$error_type": "old"], at: 200)
  _ = full.admit(["$error_type": "new"], at: 60000)
  #expect(full.admit(["$error_type": "active"], at: 60000) == nil)
}

#if os(macOS)
  private enum Termination: String, CaseIterable {
    case requestedExit, interrupt, cancellation
  }

  // Exit-test children cannot capture the parent's server or state directory.
  @Test(.serialized, arguments: Termination.allCases)
  private func nonFatalTermination(_ termination: Termination) async throws {
    let server = try Server()
    defer { server.stop() }
    var options = server.options
    options.captureErrors = true
    setenv("DUCKPANEL_TEST_DIRECTORY", server.directory.path, 1)
    setenv("DUCKPANEL_TEST_ENDPOINT", options.endpoint!.absoluteString, 1)
    setenv("DUCKPANEL_TEST_TERMINATION", termination.rawValue, 1)
    defer {
      unsetenv("DUCKPANEL_TEST_DIRECTORY")
      unsetenv("DUCKPANEL_TEST_ENDPOINT")
      unsetenv("DUCKPANEL_TEST_TERMINATION")
    }

    await #expect(processExitsWith: termination == .interrupt ? .signal(SIGINT) : .success) {
      let env = ProcessInfo.processInfo.environment
      var child = DuckpanelOptions(endpoint: env["DUCKPANEL_TEST_ENDPOINT"]!)
      child.storageDirectory = URL(fileURLWithPath: env["DUCKPANEL_TEST_DIRECTORY"]!)
      child.captureErrors = true
      let client = Duckpanel.initialize(projectKey: "a+b", options: child)
      await client.saved()
      defer { withExtendedLifetime(client) {} }
      switch Termination(rawValue: env["DUCKPANEL_TEST_TERMINATION"]!)! {
      case .requestedExit:
        exit(0)
      case .interrupt:
        var interrupts = sigset_t()
        sigemptyset(&interrupts)
        sigaddset(&interrupts, SIGINT)
        // The exit-test child must not inherit an ignored or blocked SIGINT.
        // Retry if raise unexpectedly returns.
        for _ in 0..<100 {
          signal(SIGINT, SIG_DFL)
          pthread_sigmask(SIG_UNBLOCK, &interrupts, nil)
          raise(SIGINT)
        }
      case .cancellation:
        let task = Task { throw CancellationError() }
        _ = await task.result
        exit(0)
      }
    }

    let file = Outbox.file(directory: server.directory, key: "a+b")
    #expect(FatalWriter.recover(file) == nil)
    let next = Duckpanel.initialize(projectKey: "a+b", options: options)
    await next.flush()
    next.close()
    let errors = try server.events().filter { $0["event"] as? String == "$error" }
    #expect(errors.isEmpty)
  }

  @Test func fatalWithoutScreen() throws {
    let s = try Server()
    defer { s.stop() }
    try FileManager.default.createDirectory(at: s.directory, withIntermediateDirectories: true)
    let file = Outbox.file(directory: s.directory, key: "a+b")
    try Data("{}\nFailure\0message\0".utf8).write(to: FatalWriter.path(file))
    let report = try #require(FatalWriter.recover(file))
    #expect(report["$screen_name"] == nil)
  }

  nonisolated(unsafe) private var calls = 0
  private final class Crash: NSException, @unchecked Sendable {
    override var callStackSymbols: [String] {
      [
        "0 CoreFoundation 0x123 raise + 12", "1 Duckpanel 0x234 capture + 3",
        "2 Demo 0x345 checkout + 4",
      ]
    }
  }

  // Isolate the process-wide hook from concurrently running client tests.
  @Test func fatalRecovery() async {
    await #expect(processExitsWith: .success) {

      NSSetUncaughtExceptionHandler { _ in calls += 1 }
      let original = unsafeBitCast(NSGetUncaughtExceptionHandler()!, to: UInt.self)
      let server = try Server()
      defer { server.stop() }
      var options = server.options
      options.captureErrors = false
      // Fixed far from now, so only the crash's own wall-clock stamp lands in the window.
      options.clock = { 1000 }
      let exception = Crash(name: .rangeException, reason: "bad index")
      let disabled = Duckpanel.initialize(projectKey: "a+b", options: options)
      await disabled.saved()
      precondition(unsafeBitCast(NSGetUncaughtExceptionHandler()!, to: UInt.self) == original)
      NSGetUncaughtExceptionHandler()!(exception)
      precondition(calls == 1)
      disabled.close()
      options.captureErrors = true
      options.release = "original"
      options.appVersion = "1.0"
      let client = Duckpanel.initialize(projectKey: "a+b", options: options)
      client.reset()
      client.screen("Cart")
      client.screen("Checkout")
      client.identify("user")
      await client.saved()
      let before = Int64(Date().timeIntervalSince1970 * 1000)
      NSGetUncaughtExceptionHandler()!(exception)
      precondition(calls == 2)
      let file = server.directory.appendingPathComponent(
        "300273daf0bb57c239f83585d71ced54ce6b3b5fb81615abbeeb3f9cf5fae92f.fatal")
      let bytes = try Data(contentsOf: file)
      precondition(bytes.range(of: Data("bad index".utf8)) != nil)
      client.close()
      precondition(unsafeBitCast(NSGetUncaughtExceptionHandler()!, to: UInt.self) == original)
      NSGetUncaughtExceptionHandler()!(exception)
      precondition(calls == 3)
      options.release = "new"
      options.appVersion = "2.0"
      options.beforeSend = { report in
        var edited = report
        edited["$error_message"] = "edited"
        return edited
      }
      for _ in 0..<2 {
        let next = Duckpanel.initialize(projectKey: "a+b", options: options)
        await next.flush()
        next.close()
      }
      let after = Int64(Date().timeIntervalSince1970 * 1000)
      let events = try server.events().filter { $0["event"] as? String == "$error" }
      precondition(events.count == 1)
      let time = events[0]["time"] as! Int64
      precondition(before <= time && time <= after)
      let props = events[0]["props"] as! Report
      let identity = try server.events().first { $0["event"] as? String == "$identify" }
      let session = (identity?["props"] as? Report)?["$session_id"] as? String
      precondition(props["$session_id"] as? String == session)
      precondition(props["$fatal"] as? Bool == true && props["$handled"] as? Bool == false)
      precondition(
        props["$error_message"] as? String == "edited" && props["$release"] as? String == "original"
          && props["$app_version"] as? String == "1.0"
      )
      precondition((props["$trail"] as? [Report])?.last?["message"] as? String == "$identify")
      precondition(props["$screen_name"] as? String == "Checkout")
      precondition(props["$mechanism"] as? String == "exception")
      let frames = props["$frames"] as! [Report]
      precondition(frames.allSatisfy { $0["line"] == nil && $0["column"] == nil })
      precondition(frames.first?["function"] as? String == "checkout")
    }
  }
#endif

#if os(macOS)
  private struct CrashShot: ScreenshotSource {
    let hidden: Bool
    let mainOnly: Bool
    func blocked(deadline: DispatchTime) -> Bool { hidden }
    func capture(mask: Bool, deadline: DispatchTime) -> Picture? {
      precondition(mask)
      if mainOnly && !Thread.isMainThread { return nil }
      return Picture(contentType: "image/png") { _ in
        precondition(!Thread.isMainThread)
        return Data(count: 42)
      }
    }
  }

  @Test func builtBatchSurvivesCrashRecovery() async {
    await #expect(processExitsWith: .success) {
      NSSetUncaughtExceptionHandler { _ in }
      let server = try Server([503])
      defer { server.stop() }
      var options = server.options
      options.captureErrors = true
      options.attachOn = .all
      // Advance past the capture cooldown after the refused request.
      options.monotonicClock = { server.requests.isEmpty ? 0 : 2000 }
      options.attachLogs = true
      options.logSource = { ["line"] }
      options.attachScreenshot = true
      options.screenshotSource = CrashShot(hidden: false, mainOnly: false)
      let client = Duckpanel.initialize(projectKey: "a+b", options: options)
      client.captureError("handled")
      await client.flush()

      let file = Outbox.file(directory: server.directory, key: "a+b")
      let saved = try Outbox.load(file).batches.first!.body
      precondition(server.requests == [saved])
      let original = try unpack(saved)
      let id = original["batch_id"] as! String
      let error = (original["events"] as! [Report]).first { $0["event"] as? String == "$error" }!
      let props = error["props"] as! Report
      precondition(!(props["$attachments"] as! [Report]).isEmpty)

      NSGetUncaughtExceptionHandler()!(Crash(name: .rangeException, reason: "bad index"))
      client.close()
      let files = try FileManager.default.contentsOfDirectory(
        at: file.appendingPathExtension("attachments"), includingPropertiesForKeys: nil)
      let ids = Set(
        files.filter { $0.pathExtension != "json" }.map {
          $0.deletingPathExtension().lastPathComponent
        })
      precondition(ids.count == 2)

      let next = Duckpanel.initialize(projectKey: "a+b", options: options)
      await next.flush()
      next.close()
      let requests = server.requests
      precondition(requests.count == 3 && requests[1] == saved)
      let recovered = try unpack(requests[2])
      precondition((recovered["batch_id"] as! String) != id)
      let crash = (recovered["events"] as! [Report]).first { $0["event"] as? String == "$error" }!
      let fatal = crash["props"] as! Report
      precondition(
        fatal["$fatal"] as? Bool == true && fatal["$error_message"] as? String == "bad index")
      let attachments = fatal["$attachments"] as! [Report]
      precondition(Set(attachments.map { $0["id"] as! String }) == ids)
    }
  }

  @Test func crashAttachments() async {
    await #expect(processExitsWith: .success) {
      NSSetUncaughtExceptionHandler { _ in calls += 1 }
      for (index, scenario) in [
        "keep", "off", "out", "drop", "expired", "excluded", "hidden", "reset", "withdraw", "raise",
        "hang", "changed", "main", "nested",
      ].enumerated() {
        let reply = DispatchSemaphore(value: 0)
        let server = try Server { _ in
          reply.wait()
          return ""
        }
        defer { server.stop() }
        var o = server.options
        o.captureErrors = true
        o.attachLogs = true
        o.attachScreenshot = true
        o.screenshotSource = CrashShot(hidden: scenario == "hidden", mainOnly: scenario == "main")
        o.monotonicClock = { Double(index) * 2000 }
        o.clock = { 1000 }
        if scenario == "excluded" { o.noScreenshotOn = ["Car*"] }
        let file = Outbox.file(directory: server.directory, key: "a+b")
        let dir = file.appendingPathExtension("attachments")
        let fm = FileManager.default
        o.beforeAttachment = { info in
          precondition(
            info.fatal && !info.handled && info.errorType == NSExceptionName.rangeException.rawValue
              && info.screenName == "Cart")
          return true
        }
        o.logSource = {
          precondition(FatalWriter.recover(file)?["$error_message"] as? String == "bad index")
          if scenario == "nested" {
            NSGetUncaughtExceptionHandler()?(
              Crash(name: .internalInconsistencyException, reason: nil))
          }
          if scenario == "raise" {
            NSException(name: .internalInconsistencyException, reason: nil).raise()
          }
          if scenario == "hang" { DispatchSemaphore(value: 0).wait() }
          return ["line"]
        }
        let client = Duckpanel.initialize(projectKey: "a+b", options: o)
        client.screen("Cart")
        await client.saved()
        if scenario == "main" {
          await MainActor.run {
            NSGetUncaughtExceptionHandler()?(Crash(name: .rangeException, reason: "bad index"))
          }
        } else {
          let done = DispatchSemaphore(value: 0)
          Thread.detachNewThread {
            NSGetUncaughtExceptionHandler()?(Crash(name: .rangeException, reason: "bad index"))
            done.signal()
          }
          precondition(done.wait(timeout: .now() + 8) == .success)
        }
        precondition(calls == index + (scenario == "nested" ? 2 : 1))
        let empty = ["hang", "raise", "nested"].contains(scenario)
        precondition(fm.fileExists(atPath: dir.path) != empty)
        if scenario == "reset" { client.reset() }
        if scenario == "withdraw" { client.optOut() }
        client.close()
        if ["reset", "withdraw"].contains(scenario) {
          precondition(!fm.fileExists(atPath: dir.path))
        }
        if scenario == "expired" { o.clock = { 86_401_001 } }
        if scenario == "out" { o.optOutByDefault = true }
        if scenario == "off" {
          o.attachLogs = false
          o.attachScreenshot = false
        }
        if scenario == "drop" { o.beforeSend = { _ in nil } }
        if scenario == "changed" { o.noScreenshotOn = ["Cart"] }
        let next = Duckpanel.initialize(projectKey: "a+b", options: o)
        await next.saved()
        let count =
          ["keep", "main"].contains(scenario)
          ? 2 : (["excluded", "hidden", "changed"].contains(scenario) ? 1 : 0)
        precondition(next.heldCount == count && !fm.fileExists(atPath: dir.path))
        reply.signal()
        await next.flush()
        next.close()
        let events = try server.events().filter { $0["event"] as? String == "$error" }
        precondition(events.count == (["out", "withdraw", "drop"].contains(scenario) ? 0 : 1))
        let list = (events.first?["props"] as? Report)?["$attachments"] as? [Report] ?? []
        precondition(list.count == count)
        if count == 1 { precondition(list.first?["kind"] as? String == "log") }
      }
    }
  }
#endif
