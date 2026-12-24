import Foundation
import Testing

@testable import Duckpanel

@Test func performanceSwitches() throws {
  let s = try Server()
  defer { s.stop() }
  var o = s.options
  func enabled() -> [Bool] {
    let c = Duckpanel.initialize(projectKey: "key", options: o)
    defer { c.close() }
    return [
      c.measures(.appStart), c.measures(.screenLoad), c.measures(.hangs), c.measures(.frames),
      c.measures(.network),
    ]
  }
  #expect(o.performanceSampleRate == 1)
  #expect(enabled() == [true, true, true, true, true])
  o.performance = .init(frames: false)
  #expect(enabled() == [true, true, true, false, true])
  o.performance = .init()
  o.performanceSampleRate = 0
  #expect(enabled() == [true, false, true, false, false])
  o.performance = .init(appStart: false, hangs: false)
  #expect(enabled() == [false, false, false, false, false])
  #expect(s.messages.isEmpty)
}

@Test func performanceRates() throws {
  let s = try Server()
  defer { s.stop() }
  var o = s.options
  for rate in [1.5, -1, Double.nan, Double.infinity, -Double.infinity] {
    o.performanceSampleRate = rate
    let c = Duckpanel.initialize(projectKey: "key", options: o)
    #expect(c.measures(.frames) == (rate != -1))
    c.close()
  }
  #expect(s.messages.count == 5)
  #expect(
    s.messages.allSatisfy { $0.hasPrefix("duckpanel: ") && $0.contains("performanceSampleRate") })
}

@Test func performanceSample() async throws {
  let s = try Server()
  defer { s.stop() }
  var o = s.options
  let file = Outbox.file(directory: o.storageDirectory, key: "key")
  func state() throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
  }
  let c = Duckpanel.initialize(projectKey: "key", options: o)
  _ = await c.distinctID
  let draw = try #require(state()["sample"] as? Double)
  #expect((0..<1).contains(draw))
  c.reset()
  c.optOut()
  c.close()
  #expect(try state()["sample"] as? Double == draw)
  o.performanceSampleRate = draw
  let next = Duckpanel.initialize(projectKey: "key", options: o)
  next.optIn()
  #expect(!next.measures(.network))
  let id = await next.distinctID
  next.close()
  var legacy = try state()
  #expect(legacy.removeValue(forKey: "sample") as? Double == draw)
  try JSONSerialization.data(withJSONObject: legacy).write(to: file)
  let migrated = Duckpanel.initialize(projectKey: "key", options: o)
  #expect(await migrated.distinctID == id)
  migrated.close()
  #expect(try state()["sample"] != nil)
}

private final class PerformanceClock: @unchecked Sendable {
  private let lock = NSLock()
  private var now = 0.0
  func read() -> Double { lock.withLock { now } }
  func advance(_ ms: Double) { lock.withLock { now += ms } }
}

@Test func firstFrames() async throws {
  let s = try Server()
  defer { s.stop() }
  let clock = PerformanceClock()
  var o = s.options
  o.monotonicClock = clock.read
  o.flushAt = 500
  let c = Duckpanel.initialize(projectKey: "key", options: o)
  defer { c.close() }
  c.register(["plan": "pro"])
  c.recordAppStart(ms: 812.4, kind: "cold")
  c.recordAppStart(ms: 60001, kind: "warm")
  c.recordScreenLoad(1)
  c.screen("Home")
  c.recordScreenLoad(60001)
  _ = await c.distinctID
  #expect(s.messages.isEmpty)
  c.recordAppStart(ms: -1, kind: "cold")
  c.recordAppStart(ms: .nan, kind: "warm")
  c.recordAppStart(ms: 1, kind: "other")
  c.recordScreenLoad(-1)
  for _ in 0..<61 { c.recordScreenLoad(240) }
  clock.advance(60000)
  c.recordScreenLoad(250)
  await c.flush()
  let rows = try s.events()
  #expect(
    rows.compactMap { $0["event"] as? String } == ["$app_start"]
      + Array(repeating: "$screen_load", count: 61))
  let props = rows.compactMap { $0["props"] as? Report }
  #expect(
    props.compactMap { $0["$duration_ms"] as? Int } == [812] + Array(repeating: 240, count: 60) + [
      250
    ])
  #expect(props.first?["$start_kind"] as? String == "cold")
  #expect(props.dropFirst().allSatisfy { $0["$screen_name"] as? String == "Home" })
  #expect(props.allSatisfy { $0["$session_id"] != nil && $0["plan"] == nil })
  #expect(s.messages.count == 4)
  #expect(s.messages.allSatisfy { $0.hasPrefix("duckpanel: ") })
}

@Test func hangLimits() async throws {
  let s = try Server()
  defer { s.stop() }
  let clock = PerformanceClock()
  var o = s.options
  #expect(o.hangThresholdMs == 500)
  o.monotonicClock = clock.read
  let c = Duckpanel.initialize(projectKey: "key", options: o)
  defer { c.close() }
  c.recordHang(-5)
  c.recordHang(499)
  c.screen("Feed")
  c.recordHang(600)
  c.recordHang(600)
  clock.advance(10000)
  c.recordHang(700)
  await c.flush()
  let rows = try s.events()
  #expect(rows.compactMap { $0["event"] as? String } == ["$hang", "$hang"])
  let props = rows.compactMap { $0["props"] as? Report }
  #expect(props.compactMap { $0["$duration_ms"] as? Int } == [600, 700])
  #expect(props.allSatisfy { $0["$session_id"] != nil && $0["$screen_name"] as? String == "Feed" })
  #expect(s.messages.count == 1)
  #expect(s.messages.first?.hasPrefix("duckpanel: ") == true)
}

@Test func recorderSwitches() async throws {
  for mode in ["disabled", "out", "sampledOut"] {
    let s = try Server()
    defer { s.stop() }
    var o = s.options
    o.monotonicClock = { 0 }
    o.hangThresholdMs = 100
    if mode == "disabled" {
      o.performance = .init(appStart: false, screenLoad: false, hangs: false)
    }
    if mode == "sampledOut" { o.performanceSampleRate = 0 }
    let c = Duckpanel.initialize(projectKey: "key", options: o)
    defer { c.close() }
    if mode == "out" { c.optOut() }
    c.recordHang(249)
    c.recordHang(250)
    c.recordAppStart(ms: 10, kind: "warm")
    c.screen("Home")
    c.recordScreenLoad(10)
    await c.flush()
    let rows = try s.events()
    #expect(s.messages.count == 1)
    #expect(s.messages.first?.contains("hangThresholdMs") == true)
    if mode == "sampledOut" {
      #expect(rows.compactMap { $0["event"] as? String } == ["$hang", "$app_start"])
      let hang = try #require(rows.first?["props"] as? Report)
      #expect(hang["$duration_ms"] as? Int == 250)
      #expect(hang["$screen_name"] == nil)
    } else {
      #expect(rows.isEmpty)
    }
  }
}
