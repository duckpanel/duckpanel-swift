#if os(macOS)
  import ExceptionHook
  import Foundation
  import MachO
  import Testing
  @testable import Duckpanel

  @inline(never) func crashHere(_ pointer: UnsafeMutablePointer<Int>) {
    pointer.pointee = 1
    abort()
  }

  nonisolated(unsafe) private var marker: Int32 = -1
  nonisolated(unsafe) private var savedAction = sigaction()
  private func mark(_ sig: Int32) {
    var byte: UInt8 = 1
    _ = write(marker, &byte, 1)
  }
  private func action(_ sig: Int32 = SIGABRT) -> sigaction {
    var result = sigaction()
    sigaction(sig, nil, &result)
    return result
  }

  @Test func tornSignalRecord() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: FatalWriter.path(file)) }
    try (Data("{}\n".utf8) + [0xff] + Data("SIG\0SIGSEGV\0Invalid".utf8)).write(
      to: FatalWriter.path(file))
    let report = try #require(FatalWriter.recover(file))
    #expect(report["$mechanism"] as? String == "signal")
    #expect(report["$error_type"] as? String == "SIGSEGV")
    #expect((report["$frames"] as? [Report])?.isEmpty == true)
    #expect((report["$modules"] as? [Report])?.isEmpty == true)
  }

  @Test func emptyExceptionName() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: FatalWriter.path(file)) }
    try Data("{}\n\0reason\0frame\0".utf8).write(to: FatalWriter.path(file))
    let report = try #require(FatalWriter.recover(file))
    #expect(report["$mechanism"] as? String == "exception")
  }

  @Test func signalAfterReinstall() async {
    await #expect(processExitsWith: .success) {
      let server = try Server()
      defer { server.stop() }
      var options = server.options
      options.captureErrors = true
      signal(SIGABRT, mark)
      for expected in 1...2 {
        let client = Duckpanel.initialize(projectKey: "a+b", options: options)
        await client.saved()
        if expected == 1 {
          marker = open(
            server.directory.appendingPathComponent("marker").path, O_CREAT | O_WRONLY, 0o600)
        }
        // Unlike abort(), raise returns when the earlier handler returns.
        guard marker >= 0 else { _exit(10) }
        guard await MainActor.run(body: { raise(SIGABRT) }) == 0 else { _exit(11) }
        guard lseek(marker, 0, SEEK_CUR) == expected else {
          _exit(Int32(expected))
        }
        client.close()
      }
      close(marker)
    }
  }

  @Test func mainAlternateStack() async {
    await #expect(processExitsWith: .success) {
      let server = try Server()
      defer { server.stop() }
      var options = server.options
      options.captureErrors = true
      await MainActor.run {
        guard pthread_main_np() == 1 else { _exit(10) }
        let client = Duckpanel.initialize(projectKey: "a+b", options: options)
        defer { client.close() }
        var current = stack_t()
        guard sigaltstack(nil, &current) == 0 else { _exit(11) }
        guard current.ss_flags & SS_DISABLE == 0 else { _exit(12) }
      }
    }
  }

  @inline(never) private func recurse(_ depth: Int) -> Int {
    if depth == 0 { return 0 }
    return recurse(depth - 1) + depth
  }

  private enum Scenario: String, CaseIterable {
    case overflow, raised, sentTrap, resetDefault
    case segv, abortOnly, exception, previous, later, laterClosed, chain, reopened, reopenedSegv,
      disabled, out,
      closed,
      two, header
    #if DEBUG
      case fault
    #endif
    #if arch(arm64)
      case trap
    #endif
  }

  @Test(.serialized, arguments: Scenario.allCases)
  private func signalRecovery(_ scenario: Scenario) async throws {
    let server = try Server()
    defer { server.stop() }
    var options = server.options
    options.captureErrors = true
    setenv("DP_SIGNAL_DIR", server.directory.path, 1)
    setenv("DP_SIGNAL_URL", options.endpoint!.absoluteString, 1)
    setenv("DP_SIGNAL_CASE", scenario.rawValue, 1)
    defer { for key in ["DP_SIGNAL_DIR", "DP_SIGNAL_URL", "DP_SIGNAL_CASE"] { unsetenv(key) } }
    let before = Int64(Date().timeIntervalSince1970 * 1000)
    let sig =
      [.segv, .raised, .resetDefault, .reopenedSegv].contains(scenario)
      ? SIGSEGV : ["trap", "sentTrap"].contains(scenario.rawValue) ? SIGTRAP : SIGABRT
    let result = await #expect(
      processExitsWith: scenario == .overflow
        ? .failure
        : scenario == .header
          ? .success : .signal(scenario.rawValue == "fault" ? SIGSEGV : sig)
    ) {
      let env = ProcessInfo.processInfo.environment
      let mode = Scenario(rawValue: env["DP_SIGNAL_CASE"]!)!
      let dir = URL(fileURLWithPath: env["DP_SIGNAL_DIR"]!)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      marker = open(dir.appendingPathComponent("marker").path, O_CREAT | O_WRONLY, 0o600)
      var o = DuckpanelOptions(endpoint: env["DP_SIGNAL_URL"]!)
      o.storageDirectory = dir
      o.captureErrors = mode != .disabled
      o.release = "crashed"
      o.appVersion = "0.9"
      // Fixed far from now, so only the crash's own wall-clock stamp lands in the window.
      if mode == .segv { o.clock = { 1000 } }
      if [.previous, .disabled, .out, .closed].contains(mode) { signal(SIGABRT, mark) }
      if mode == .raised { signal(SIGSEGV, SIG_DFL) }
      if mode == .sentTrap { signal(SIGTRAP, SIG_DFL) }
      if mode == .resetDefault {
        signal(SIGSEGV) { sig in
          mark(sig)
          signal(sig, SIG_DFL)
        }
      }
      if mode == .overflow {
        return await MainActor.run {
          guard pthread_main_np() == 1 else { _exit(10) }
          let client = Duckpanel.initialize(projectKey: "a+b", options: o)
          // Wait for the writer without letting the main queue drain.
          let ready = DispatchSemaphore(value: 0)
          Task.detached {
            await client.saved()
            ready.signal()
          }
          guard ready.wait(timeout: .now() + 10) == .success else { _exit(11) }
          withExtendedLifetime(client) {
            _exit(Int32(truncatingIfNeeded: recurse(10_000_000)))
          }
        }
      }
      let older = mode == .two ? Duckpanel.initialize(projectKey: "old", options: o) : nil
      await older?.saved()
      let client = Duckpanel.initialize(projectKey: "a+b", options: o)
      client.screen("Play")
      await client.saved()
      defer { withExtendedLifetime((older, client)) {} }
      switch mode {
      #if DEBUG
        case .fault:
          alarm(5)
          DPTestFaultStage()
      #endif
      case .raised, .resetDefault:
        _ = await MainActor.run { raise(SIGSEGV) }
        _exit(10)
      case .sentTrap:
        kill(getpid(), SIGTRAP)
        sleep(2)
        _exit(11)
      case .segv: crashHere(UnsafeMutablePointer(bitPattern: 8)!)
      #if arch(arm64)
        case .trap: fatalError("x")
      #endif
      case .exception: NSException(name: .rangeException, reason: "failure").raise()
      case .later, .laterClosed:
        signal(SIGABRT, mark)
        if mode == .laterClosed { client.close() }
      case .chain, .reopened, .reopenedSegv:
        let signalNumber = mode == .reopenedSegv ? SIGSEGV : SIGABRT
        savedAction = action(signalNumber)
        var next = sigaction()
        next.sa_flags = SA_SIGINFO
        next.__sigaction_u.__sa_sigaction = { s, i, u in
          mark(s)
          savedAction.__sigaction_u.__sa_sigaction?(s, i, u)
        }
        sigaction(signalNumber, &next, nil)
        if mode != .chain {
          client.close()
          let reopened = Duckpanel.initialize(projectKey: "a+b", options: o)
          await reopened.saved()
          alarm(5)
          withExtendedLifetime(reopened) {
            if mode == .reopenedSegv { crashHere(UnsafeMutablePointer(bitPattern: 8)!) }
            abort()
          }
        }
      case .out:
        client.optOut()
        await client.saved()
      case .closed: client.close()
      case .header: exit(0)
      default: break
      }
      if [.disabled, .out, .closed, .laterClosed].contains(mode) {
        precondition(
          unsafeBitCast(action().__sigaction_u.__sa_handler, to: UInt.self)
            == unsafeBitCast(mark as @convention(c) (Int32) -> Void, to: UInt.self))
      }
      abort()
    }
    if [
      .resetDefault, .previous, .later, .laterClosed, .chain, .reopened, .reopenedSegv, .disabled,
      .out, .closed,
    ].contains(
      scenario)
    {
      let marker = try Data(contentsOf: server.directory.appendingPathComponent("marker"))
      if scenario == .reopened || scenario == .reopenedSegv {
        #expect(marker.count == 1)
      } else {
        #expect(marker.count > 0)
      }
    }
    if scenario == .two {
      #expect(FatalWriter.recover(Outbox.file(directory: server.directory, key: "old")) == nil)
    }
    var later = options
    later.release = "next"
    later.appVersion = "2.0"
    if scenario == .segv { later.clock = { 2000 } }
    let next = Duckpanel.initialize(projectKey: "a+b", options: later)
    next.track("next-run")
    await next.flush()
    next.close()
    let after = Int64(Date().timeIntervalSince1970 * 1000)
    let errors = try server.events().filter { $0["event"] as? String == "$error" }
    if [.disabled, .out, .closed, .later, .laterClosed, .header].contains(scenario) {
      #expect(errors.isEmpty)
      return
    }
    try #require(errors.count == 1)
    let props = try #require(errors.first?["props"] as? Report)
    if scenario == .exception {
      #expect(props["$mechanism"] as? String == "exception")
      return
    }
    #expect(props["$mechanism"] as? String == "signal")
    #expect(props["$fatal"] as? Bool == true)
    #expect(props["$handled"] as? Bool == false)
    if scenario == .overflow {
      let status = result?.exitStatus
      #expect(status == .signal(SIGSEGV) || status == .signal(SIGBUS))
      #expect(props["$error_type"] as? String == (status == .signal(SIGBUS) ? "SIGBUS" : "SIGSEGV"))
      return
    }
    #expect(
      props["$error_type"] as? String
        == (sig == SIGSEGV ? "SIGSEGV" : sig == SIGTRAP ? "SIGTRAP" : "SIGABRT"))
    #expect(props["$attachments"] == nil)
    let frames = try #require(props["$frames"] as? [Report])
    let modules = try #require(props["$modules"] as? [Report])
    #if DEBUG
      if scenario == .fault {
        #expect(props["$error_message"] as? String == "Abort")
        #expect(frames.isEmpty && modules.isEmpty)
        return
      }
    #endif
    guard scenario == .segv else { return }
    let time = try #require(errors.first?["time"] as? Int64)
    #expect(before <= time && time <= after)
    #expect(props["$error_message"] as? String == "Invalid memory access")
    #expect(props["$screen_name"] as? String == "Play")
    #expect((props["$trail"] as? [Report])?.last?["message"] as? String == "Play")
    #expect(props["$release"] as? String == "crashed")
    #expect(props["$app_version"] as? String == "0.9")
    #if arch(arm64)
      try #require(frames.count >= 3)
      #expect(frames[1]["addr"] as? String != frames[2]["addr"] as? String)
    #endif
    let pointer = unsafeBitCast(
      crashHere as @convention(c) (UnsafeMutablePointer<Int>) -> Void, to: UInt.self)
    let image = try #require(DPImageAt(DPImageFind(pointer))).pointee
    let id = UUID(uuid: image.uuid).uuidString.lowercased()
    let index = try #require(modules.firstIndex { $0["debug_id"] as? String == id })
    let frame = try #require(frames.first { $0["module"] as? Int == index })
    // The test bundle lies outside the runner's main bundle.
    #expect(frame["in_app"] as? Bool == false)
    let module = modules[index]
    #expect(module["debug_id"] as? String == id)
    let address = UInt((frame["addr"] as! String).dropFirst(2), radix: 16)!
    let base = UInt((module["base"] as! String).dropFirst(2), radix: 16)!
    #expect(NativeStack.function(at: image.base + (address - base))?.contains("crashHere") == true)
  }
#endif

#if os(macOS) && DEBUG
  @Test func removedImage() async {
    await #expect(processExitsWith: .success) {
      DPImagesStart()
      let base = UInt(bitPattern: _dyld_get_image_header(0))
      precondition(DPImageFind(base) >= 0)
      DPTestRemoveImage(base)
      precondition(DPImageFind(base) == -1)
    }
  }
#endif
