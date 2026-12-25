import Foundation
import Testing

@testable import Duckpanel

@MainActor private final class Ticks: TickSource {
  let repeats = true
  var fire: (() -> Void)?
  var starts = 0
  func start(_ tick: @escaping () -> Void) {
    starts += 1
    fire = tick
  }
  func stop() { fire = nil }
}

final class TestTime: @unchecked Sendable {
  let lock = NSLock()
  private var value = 1000.0
  func set(_ time: Double) { lock.withLock { value = time } }
  func read() -> Double { lock.withLock { value } }
}

@MainActor private func settle(_ client: DuckpanelClient) async {
  await client.saved()
  await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() }
  }
}

@MainActor @Test(arguments: [false, true]) func nextScreenTick(replace: Bool) async throws {
  let server = try Server()
  defer { server.stop() }
  let ticks = Ticks()
  let time = TestTime()
  var options = server.options
  options.performance.frames = false
  options.performance.hangs = false
  options.tickSource = { ticks }
  options.notificationCenter = NotificationCenter()
  options.monotonicClock = { time.read() }
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  defer { client.close() }
  await settle(client)
  client.screen("")
  await settle(client)
  #expect(ticks.starts == 0)
  if replace {
    client.screen("First")
    time.set(1100)
  }
  client.screen("Home")
  await settle(client)
  time.set(replace ? 1340 : 1240)
  ticks.fire?()
  #expect(ticks.fire == nil)
  if let resign = Measuring.resign {
    options.notificationCenter.post(name: resign, object: nil)
    client.screen("Inactive")
    await settle(client)
    #expect(ticks.starts == 1)
  }
  await client.flush()
  let rows = try server.events()
  #expect(rows.count == 1)
  #expect(rows.first?["event"] as? String == "$screen_load")
  let props = rows.first?["props"] as? Report
  #expect(props?["$screen_name"] as? String == "Home")
  #expect(props?["$duration_ms"] as? Int == 240)
}

@MainActor @Test(arguments: ["off", "rate", "switch", "consent", "close"]) func idleScreenHooks(
  mode: String
) async throws {
  let server = try Server()
  defer { server.stop() }
  let ticks = Ticks()
  var options = server.options
  options.notificationCenter = NotificationCenter()
  options.tickSource = { ticks }
  switch mode {
  case "off":
    options.performance = .init(
      appStart: false, screenLoad: false, hangs: false, frames: false, network: false)
  case "rate": options.performanceSampleRate = 0
  case "switch":
    options.performance.hangs = false
    options.performance.frames = false
    options.performance.screenLoad = false
    options.performance.appStart = false
  case "consent": options.optOutByDefault = true
  default: break
  }
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  defer { client.close() }
  await settle(client)
  let measuring = try #require(client.measuring)
  if mode == "close" {
    client.screen("Pending")
    await settle(client)
    #expect(ticks.fire != nil)
    client.close()
    await settle(client)
  }
  if let active = Measuring.active { options.notificationCenter.post(name: active, object: nil) }
  client.screen("Off")
  await settle(client)
  #expect(ticks.starts == (mode == "close" ? 1 : 0))
  #expect(ticks.fire == nil)
  #expect(measuring.source == nil)
  if mode == "rate" {
    #expect(client.measures(.appStart))
    #expect(!client.measures(.screenLoad))
  } else {
    #expect(measuring.observers.isEmpty)
  }
  if mode == "consent" {
    client.optIn()
    await settle(client)
    client.screen("On")
    await settle(client)
    #expect(ticks.fire != nil)
    client.optOut()
    await settle(client)
    #expect(ticks.fire == nil)
    #expect(measuring.observers.isEmpty)
  }
}

@MainActor @Test func blockedScreenQueue() async throws {
  let server = try Server()
  defer { server.stop() }
  let ticks = Ticks()
  let release = DispatchSemaphore(value: 0)
  let (entered, signal) = AsyncStream<Void>.makeStream()
  var options = server.options
  options.performance.frames = false
  options.performance.hangs = false
  options.tickSource = { ticks }
  options.beforeSend = { _ in
    signal.yield(())
    release.wait()
    return nil
  }
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  defer { client.close() }
  await settle(client)
  DispatchQueue.global().async { client.captureError("blocked") }
  var iterator = entered.makeAsyncIterator()
  _ = await iterator.next()
  client.screen("Home")
  #expect(ticks.starts == 0)
  release.signal()
  await settle(client)
  DispatchQueue.global().async { client.captureError("blocked tick") }
  _ = await iterator.next()
  ticks.fire?()
  release.signal()
  await client.flush()
  #expect(try server.events().compactMap { $0["event"] as? String } == ["$screen_load"])
}

@MainActor private func checkSource(_ source: @escaping @MainActor @Sendable () -> TickSource)
  async throws
{
  let server = try Server()
  defer { server.stop() }
  var options = server.options
  options.performance.frames = false
  options.performance.hangs = false
  options.tickSource = source
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  defer { client.close() }
  await settle(client)
  client.screen("Home")
  await settle(client)
  let deadline = DispatchTime.now() + 10
  while client.measuring?.source != nil && DispatchTime.now() < deadline {
    try await Task.sleep(nanoseconds: 10_000_000)
  }
  await client.flush()
  #expect(try server.events().compactMap { $0["event"] as? String } == ["$screen_load"])
}

@MainActor @Test func nextTurnLoad() async throws { try await checkSource { NextTurn() } }
#if canImport(UIKit) && !os(watchOS)
  @MainActor @Test func displayLinkLoad() async throws { try await checkSource { DisplayTicks() } }
#endif

@MainActor @Test func rejectedScreenDoesNotStartTicks() async throws {
  let server = try Server()
  defer { server.stop() }
  var options = server.options
  let ticks = Ticks()
  options.tickSource = { ticks }
  options.optOutByDefault = true
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  defer { client.close() }
  await settle(client)
  // Keep the hook live to isolate the client's acceptance check.
  client.measuring?.update([.screenLoad])
  client.screen("Rejected")
  await settle(client)
  #expect(ticks.starts == 0)
}

#if os(macOS)
  @MainActor @Test func screenBeforeAppActivation() throws {
    let center = NotificationCenter()
    let ticks = Ticks()
    let client = DuckpanelClient()
    let measuring = Measuring(client: client, center: center, clock: { 0 }, factory: { ticks })
    defer { measuring.close() }
    measuring.update([.screenLoad], initiallyActive: false)
    measuring.screen(0)
    #expect(ticks.starts == 0)
    center.post(name: try #require(Measuring.active), object: nil)
    measuring.screen(1)
    #expect(ticks.starts == 1)
  }
#endif

@MainActor @Test(arguments: ["cold", "prewarm", "late", "missing", "off"])
func appStarts(mode: String) async throws {
  guard let active = Measuring.active, let resign = Measuring.resign,
    let foreground = Measuring.foreground
  else { return }
  let server = try Server()
  defer { server.stop() }
  let ticks = Ticks()
  let time = TestTime()
  let center = NotificationCenter()
  var options = server.options
  options.notificationCenter = center
  options.performance.frames = false
  options.tickSource = { ticks }
  options.monotonicClock = { time.read() }
  options.launch = .init(
    candidate: mode != "late", prewarmed: mode == "prewarm", start: mode == "missing" ? nil : 100)
  options.performance.screenLoad = false
  options.performance.hangs = false
  options.performance.appStart = mode != "off"
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  defer { client.close() }
  await settle(client)
  let measuring = try #require(client.measuring)
  #expect(ticks.starts == 0)
  center.post(name: active, object: nil)
  time.set(912)
  let tick = ticks.fire
  tick?()
  tick?()
  center.post(name: resign, object: nil)
  center.post(name: active, object: nil)
  #expect(ticks.starts == (mode == "cold" ? 1 : 0))
  center.post(name: resign, object: nil)
  if let background = Measuring.background { center.post(name: background, object: nil) }
  time.set(5000)
  center.post(name: foreground, object: nil)
  #expect(ticks.fire == nil)
  center.post(name: active, object: nil)
  if mode == "off" {
    #expect(ticks.starts == 0)
    #expect(measuring.observers.isEmpty)
    return
  }
  time.set(5300)
  ticks.fire?()
  #expect(measuring.source == nil)
  await client.flush()
  let rows = try server.events()
  let props = rows.compactMap { $0["props"] as? Report }
  #expect(rows.allSatisfy { $0["event"] as? String == "$app_start" })
  #expect(
    props.compactMap { $0["$start_kind"] as? String }
      == (mode == "cold" ? ["cold", "warm"] : ["warm"]))
  #expect(props.compactMap { $0["$duration_ms"] as? Int } == (mode == "cold" ? [812, 300] : [300]))
  client.optOut()
  await settle(client)
  #expect(measuring.observers.isEmpty)
}

@Test func processStartSanity() throws {
  let start = try #require(Measuring.processStart())
  let now = Date().timeIntervalSince1970
  #expect(start < now)
  #expect(start > now - 86400)
}

@MainActor @Test func frameTicks() async throws {
  let server = try Server()
  defer { server.stop() }
  let ticks = Ticks()
  let time = TestTime()
  let center = NotificationCenter()
  var options = server.options
  options.performance.screenLoad = false
  options.performance.hangs = false
  options.performance.appStart = false
  options.notificationCenter = center
  options.tickSource = { ticks }
  options.monotonicClock = { time.read() }
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  defer { client.close() }
  await settle(client)
  #if os(watchOS)
    #expect(ticks.starts == 0)
  #else
    guard #available(macOS 14, *) else {
      #expect(ticks.starts == 0)
      return
    }
    #expect(ticks.starts == 1)
    client.group("company", id: "acme")
    for ms in [0.0, 3, 7, 23, 724] {
      time.set(ms)
      ticks.fire?()
    }
    center.post(name: try #require(Measuring.resign), object: nil)
    #expect(ticks.fire == nil)
    center.post(name: try #require(Measuring.active), object: nil)
    #expect(ticks.starts == 2)
    time.set(2000)
    ticks.fire?()
    await client.saved()
    time.set(62001)
    client.checkDue()
    await client.flush()
    let rows = try server.events()
    #expect(rows.count == 1)
    #expect(rows.first?["event"] as? String == "$frame_stats")
    let props = rows.first?["props"] as? Report
    #expect(props?["$groups"] == nil)
    #expect(props?["$scene"] as? String == "unknown")
    #expect(props?["$buckets"] as? [Int] == [2, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0])
    client.close()
    await settle(client)
    #expect(ticks.fire == nil)
  #endif
}

#if canImport(UIKit) && !os(watchOS)
  @MainActor @Test func displayLinkFrames() async throws {
    let server = try Server()
    defer { server.stop() }
    let time = TestTime()
    var options = server.options
    options.tickSource = { DisplayTicks() }
    options.monotonicClock = { time.read() }
    let client = Duckpanel.initialize(projectKey: "a+b", options: options)
    defer { client.close() }
    await settle(client)
    let deadline = DispatchTime.now() + 10
    while DispatchTime.now() < deadline {
      try await Task.sleep(nanoseconds: 100_000_000)
      time.set(time.read() + 60001)
      client.checkDue()
      await client.flush()
      if try server.events().contains(where: { $0["event"] as? String == "$frame_stats" }) {
        return
      }
    }
    Issue.record("No frame summary from display link")
  }
#endif

@MainActor @Test(arguments: ["on", "disabled", "off", "saved"]) func hangHooks(mode: String)
  async throws
{
  guard let active = Measuring.active, let resign = Measuring.resign else { return }
  let server = try Server()
  defer { server.stop() }
  let ticks = PostedTicks()
  let time = TestTime()
  var options = server.options
  let center = NotificationCenter()
  options.notificationCenter = center
  options.monotonicClock = { time.read() }
  options.performance = .init(
    appStart: false, screenLoad: mode == "disabled", hangs: mode == "on" || mode == "saved",
    frames: false, network: false)
  if mode == "saved" {
    let first = Duckpanel.initialize(projectKey: "a+b", options: options)
    first.optOut()
    await settle(first)
    first.close()
  }
  options.watchdogPost = ticks.post
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  defer { client.close() }
  await settle(client)
  let measuring = try #require(client.measuring)
  if mode != "on" {
    center.post(name: active, object: nil)
    #expect(measuring.watchdog == nil)
    #expect(ticks.count == 0)
    if mode != "disabled" { #expect(measuring.observers.isEmpty) }
    return
  }
  let old = try #require(measuring.watchdog)
  center.post(name: resign, object: nil)
  #expect(measuring.watchdog == nil)
  time.set(1600)
  ticks.drain()
  _ = old.check()
  #expect(ticks.count == 0)
  client.screen("Home")
  await settle(client)
  center.post(name: active, object: nil)
  #expect(ticks.count == 1)
  time.set(2400)
  ticks.drain()
  await client.flush()
  let rows = try server.events()
  #expect(rows.compactMap { $0["event"] as? String } == ["$hang"])
  let props = rows.first?["props"] as? Report
  #expect(props?["$duration_ms"] as? Int == 800)
  #expect(props?["$screen_name"] as? String == "Home")
  if let background = Measuring.background {
    center.post(name: background, object: nil)
    #expect(measuring.watchdog == nil)
    center.post(name: active, object: nil)
    #expect(measuring.watchdog != nil)
  }
  client.optOut()
  await settle(client)
  #expect(measuring.watchdog == nil)
  client.optIn()
  await settle(client)
  #expect(measuring.watchdog != nil)
  client.close()
  await settle(client)
  #expect(measuring.watchdog == nil)
}

// A screen named while the app is still launching (as a SwiftUI onAppear does) is timed to the
// first frame after the app becomes active; a prewarmed launch times nothing.
@MainActor @Test(arguments: [false, true]) func screenDuringLaunch(prewarmed: Bool) async throws {
  guard let active = Measuring.active else { return }
  let server = try Server()
  defer { server.stop() }
  let ticks = Ticks()
  let time = TestTime()
  let center = NotificationCenter()
  var options = server.options
  options.notificationCenter = center
  options.performance.frames = false
  options.performance.hangs = false
  options.tickSource = { ticks }
  options.monotonicClock = { time.read() }
  options.launch = .init(candidate: true, prewarmed: prewarmed, start: 100)
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  defer { client.close() }
  await settle(client)
  client.screen("Launch")
  await settle(client)
  #expect(ticks.starts == 0)
  center.post(name: active, object: nil)
  time.set(1250)
  ticks.fire?()
  await client.flush()
  let loads = try server.events().filter { $0["event"] as? String == "$screen_load" }
  let props = loads.compactMap { $0["props"] as? Report }
  #expect(props.compactMap { $0["$screen_name"] as? String } == (prewarmed ? [] : ["Launch"]))
  #expect(props.compactMap { $0["$duration_ms"] as? Int } == (prewarmed ? [] : [250]))
}

// Turning measuring off during launch ends the launch window: a later screen while inactive is not
// held until the app becomes active.
@MainActor @Test func closeEndsLaunchWindow() throws {
  guard let active = Measuring.active else { return }
  let center = NotificationCenter()
  let ticks = Ticks()
  let client = DuckpanelClient()
  let measuring = Measuring(
    client: client, center: center, clock: { 0 }, factory: { ticks },
    launch: .init(candidate: true, prewarmed: false, start: nil))
  defer { measuring.close() }
  measuring.update([.screenLoad])
  measuring.update([])
  measuring.update([.screenLoad], initiallyActive: false)
  measuring.screen(0)
  center.post(name: active, object: nil)
  #expect(ticks.starts == 0)
}

#if os(macOS)
  // Launch Services makes a launched app active before it draws, so activity alone cannot
  // tell a launch from a late initialization. A visible window means a frame was drawn already.
  @Test func macLaunchCandidate() {
    #expect(Measuring.macColdCandidate(appExists: true, hidden: false, windowShown: false))
    #expect(!Measuring.macColdCandidate(appExists: true, hidden: false, windowShown: true))
    #expect(!Measuring.macColdCandidate(appExists: true, hidden: true, windowShown: false))
    #expect(!Measuring.macColdCandidate(appExists: false, hidden: false, windowShown: false))
  }
#endif

#if os(macOS)
  @inline(never) private func blockForHang() { Thread.sleep(forTimeInterval: 2.5) }

  @Test func mainThreadHang() async {
    await #expect(processExitsWith: .success) {
      let server = try Server()
      defer { server.stop() }
      var o = server.options
      o.watchdogPost = { DispatchQueue.main.async(execute: $0) }
      let client = Duckpanel.initialize(projectKey: "a+b", options: o)
      defer { client.close() }
      await settle(client)
      await MainActor.run { blockForHang() }
      await settle(client)
      await client.flush()
      let errors = try server.events().filter { $0["event"] as? String == "$error" }
      guard errors.count == 1, let props = errors.first?["props"] as? Report,
        props["$error_type"] as? String == "Hang", let frames = props["$frames"] as? [Report],
        frames.contains(where: { frame in
          guard let addr = frame["addr"] as? String, let pc = UInt(addr.dropFirst(2), radix: 16)
          else { return false }
          return NativeStack.function(at: pc)?.contains("blockForHang") == true
        })
      else { exit(1) }
    }
  }
#endif
