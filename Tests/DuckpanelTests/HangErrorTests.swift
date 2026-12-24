#if os(macOS) && DEBUG
  import Testing
  import Foundation
  import ExceptionHook
  @testable import Duckpanel

  private final class Helper: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let done = DispatchSemaphore(value: 0)
    var target: thread_t = 0
    var high: UInt = 0
    var low: UInt = 0
    @inline(never) func a() { b() }
    @inline(never) func b() { c() }
    @inline(never) func c() {
      let t = pthread_self()
      target = pthread_mach_thread_np(t)
      high = UInt(bitPattern: pthread_get_stackaddr_np(t))
      low = high - UInt(pthread_get_stacksize_np(t))
      ready.signal()
      release.wait()
    }
    func start() {
      Thread.detachNewThread {
        self.a()
        self.done.signal()
      }
      ready.wait()
    }
    func sample() -> [UInt] {
      var buffer = [UInt](repeating: 0, count: 100)
      let count = DPSample(target, low, high, &buffer, 100)
      return Array(buffer.prefix(Int(count)))
    }
  }
  private func suspendCount(_ port: thread_t) -> Int32 {
    var info = thread_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
    let result = withUnsafeMutablePointer(to: &info) { ptr in
      ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        thread_info(port, UInt32(THREAD_BASIC_INFO), $0, &count)
      }
    }
    return result == KERN_SUCCESS ? info.suspend_count : -1
  }

  @Test @MainActor func interruptedSample() {
    let helper = Helper()
    helper.start()
    DPTestInterruptSample()
    let frames = helper.sample()
    let count = suspendCount(helper.target)
    #expect(count == 0)
    #expect(frames.count == 0)
    if count > 0 { thread_resume(helper.target) }
    helper.release.signal()
  }

  @Test @MainActor func sampleHelper() {
    let helper = Helper()
    helper.start()
    let names = helper.sample().compactMap(NativeStack.function)
    var it = names.makeIterator()
    for name in ["1c", "1b", "1a"] {
      var match = false
      while let next = it.next() {
        if next.contains(name + "yyF") {
          match = true
          break
        }
      }
      #expect(match)
    }
    DPTestSampleFailure(true)
    #expect(helper.sample().isEmpty)
    DPTestSampleFailure(false)
    #expect(suspendCount(helper.target) == 0)
    helper.release.signal()
    #expect(helper.done.wait(timeout: .now() + 2) == .success)
  }

  nonisolated(unsafe) private var port: thread_t = 0
  private func previousSampleHandler(_ sig: Int32) {
    if suspendCount(port) == 0 {
      var marker: UInt8 = 1
      _ = write(STDOUT_FILENO, &marker, 1)
      _exit(0)
    }
    _exit(1)
  }

  @Test func samplerFault() async {
    await #expect(processExitsWith: .success) {
      let helper = Helper()
      helper.start()
      port = helper.target
      signal(SIGSEGV, previousSampleHandler)
      DPSignalsStart()
      DPTestSampleFault()
      _ = helper.sample()
      _exit(2)
    }
  }

  @Test func samplerGuards() async {
    await #expect(processExitsWith: .success) {
      var buffer = [UInt](repeating: 0, count: 100)
      guard DPSampleMain(&buffer, 100) == 0 else { exit(1) }
      await MainActor.run { DPMainCapture() }
      let helper = Helper()
      helper.start()
      DPTestSampleFlags(true, false)
      guard helper.sample().isEmpty else { exit(2) }
      DPTestSampleFlags(false, true)
      guard helper.sample().isEmpty else { exit(3) }
      helper.release.signal()
    }
  }

  private func stackAddress() -> UInt {
    UInt(
      bitPattern: unsafeBitCast(
        previousSampleHandler as @convention(c) (Int32) -> Void, to: UnsafeRawPointer.self))
  }

  @Test func closeHeldHang() async throws {
    let server = try Server()
    defer { server.stop() }
    var o = server.options
    o.performance = .init(
      appStart: false, screenLoad: false, hangs: true, frames: false, network: false)
    o.hangErrorMs = 2000
    let client = Duckpanel.initialize(projectKey: "a+b", options: o)
    client.holdHang([stackAddress()])
    await client.saved()
    let file = Outbox.file(directory: server.directory, key: "a+b")
    let path = file.deletingPathExtension().appendingPathExtension("hang")
    #expect(FileManager.default.fileExists(atPath: path.path))
    client.close()
    #expect(!FileManager.default.fileExists(atPath: path.path))
    let next = Duckpanel.initialize(projectKey: "a+b", options: o)
    defer { next.close() }
    await next.flush()
    let rows = try server.events()
    #expect(!rows.contains { ($0["props"] as? Report)?["$error_type"] as? String == "Hang" })
  }

  @Test(arguments: [
    "long", "short", "fatal", "crash", "clamp", "zero", "negative", "disabled", "noErrors",
  ])
  func hangDelivery(_ mode: String) async throws {
    let server = try Server()
    defer { server.stop() }
    var o = server.options
    o.performance = .init(
      appStart: false, screenLoad: false, hangs: mode != "disabled", frames: false, network: false)
    o.captureErrors = mode != "noErrors"
    o.hangErrorMs = ["zero": 0, "negative": -1, "clamp": 100][mode] ?? 2000
    var client = Duckpanel.initialize(projectKey: "a+b", options: o)
    defer { client.close() }
    client.screen("Home")
    client.holdHang([stackAddress()])
    await client.saved()
    let file = Outbox.file(directory: server.directory, key: "a+b")
    let path = file.deletingPathExtension().appendingPathExtension("hang")
    let enabled = !["zero", "negative", "disabled", "noErrors"].contains(mode)
    #expect(FileManager.default.fileExists(atPath: path.path) == enabled)
    if mode == "clamp" { #expect(server.messages.contains("duckpanel: clamped hangErrorMs")) }
    let restart = mode == "fatal" || mode == "crash"
    if restart {
      // Restore the on-disk state a killed process would leave behind.
      let hang = try Data(contentsOf: path)
      client.close()
      try hang.write(to: path, options: .atomic)
      if mode == "crash" {
        try Data("{}\nFailure\0message\0".utf8).write(to: FatalWriter.path(file))
      }
      client = Duckpanel.initialize(projectKey: "a+b", options: o)
    } else {
      client.recordHang(mode == "short" ? 1999 : mode == "clamp" ? 500 : 2500)
    }
    await client.flush()
    #expect(!FileManager.default.fileExists(atPath: path.path))
    let rows = try server.events()
    #expect(
      rows.filter { $0["event"] as? String == "$hang" }.count
        == (restart || mode == "disabled" ? 0 : 1))
    let errors = rows.filter { $0["event"] as? String == "$error" }
    #expect(errors.count == (enabled && mode != "short" ? 1 : 0))
    guard let props = errors.first?["props"] as? Report else { return }
    if mode == "crash" {
      #expect(props["$error_type"] as? String == "Failure")
      return
    }
    #expect(props["$error_type"] as? String == "Hang")
    #expect(props["$screen_name"] as? String == "Home")
    #expect(props["$handled"] as? Bool == false)
    #expect(props["$fatal"] as? Bool == restart)
    #expect(props["$mechanism"] as? String == "hang")
    #expect(props["$attachments"] == nil)
    #expect((props["$frames"] as? [Report])?.isEmpty == false)
    #expect((props["$modules"] as? [Report])?.isEmpty == false)
  }
#endif
