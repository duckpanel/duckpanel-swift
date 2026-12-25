import Foundation
import Testing

@testable import Duckpanel

private final class TimerClock: @unchecked Sendable {
  private let lock = NSLock()
  private var now = 0.0
  func read() -> Double { lock.withLock { now } }
  func advance(_ ms: Double) { lock.withLock { now += ms } }
}

@Test func timingProperties() async throws {
  let s = try Server()
  defer { s.stop() }
  let clock = TimerClock()
  let wall = TimerClock()
  var o = s.options
  o.monotonicClock = clock.read
  o.clock = { Int64(wall.read()) }
  o.environment = "development"
  o.release = "r1"
  let c = Duckpanel.initialize(projectKey: "a+b", options: o)
  c.register(["plan": "pro", "$platform": "super"])
  c.time("checkout")
  _ = await c.distinctID
  clock.advance(1234)
  wall.advance(99999)
  c.timeEnd("checkout", properties: ["cart": 3])
  for key in ["$x", "$name", "$duration_ms"] {
    c.time("bad")
    c.timeEnd("bad", properties: [key: 1])
  }
  c.captureError(NSError(domain: "test", code: 1))
  await c.flush()
  let rows = try s.events()
  #expect(rows.compactMap { $0["event"] as? String } == ["$timing", "$error"])
  let p = try #require(rows.first?["props"] as? [String: Any])
  #expect(p["$name"] as? String == "checkout")
  #expect(p["$duration_ms"] as? Int == 1234)
  #expect(p["cart"] as? Int == 3)
  #expect(p["$session_id"] != nil)
  #expect(try #require(p["$platform"] as? String) != "super")
  for key in ["plan", "$locale", "$screen"] { #expect(p[key] == nil) }
  #expect(p["$environment"] as? String == "development")
  #expect(p["$release"] as? String == "r1")
  let error = try #require(rows.last?["props"] as? [String: Any])
  #expect((error["$trail"] as? [Any])?.isEmpty == true)
  #expect(s.messages.count == 3)
}

@Test func timingLimits() async throws {
  let s = try Server()
  defer { s.stop() }
  let clock = TimerClock()
  var o = s.options
  o.monotonicClock = clock.read
  let c = Duckpanel.initialize(projectKey: "a+b", options: o)
  c.time("")
  c.time(String(repeating: "e\u{301}", count: 128))
  for i in 0..<100 { c.time(String(i)) }
  c.time("extra")
  c.timeEnd("extra")
  _ = await c.distinctID
  #expect(s.messages.count == 4)
  clock.advance(10)
  c.time("0")
  _ = await c.distinctID
  clock.advance(1.6)
  c.timeEnd("0")
  c.time("after-full")
  _ = await c.distinctID
  clock.advance(25)
  c.timeEnd("after-full")
  _ = await c.distinctID
  clock.advance(86_400_000)
  c.timeEnd("1")
  await c.flush()
  let rows = try s.events()
  try #require(rows.count == 2)
  let p = try #require(rows.first?["props"] as? [String: Any])
  #expect(p["$duration_ms"] as? Int == 2)
  #expect(rows[1]["event"] as? String == "$timing")
  let second = try #require(rows[1]["props"] as? [String: Any])
  #expect(second["$name"] as? String == "after-full")
  #expect(second["$duration_ms"] as? Int == 25)
  #expect(s.messages.count == 6)
}

@Test func timingConsent() async throws {
  let s = try Server()
  defer { s.stop() }
  let c = DuckpanelClient(logger: s.options.logger)
  c.time("early")
  c.timeEnd("early")
  c.initialize(projectKey: "a+b", options: s.options)
  c.time("active")
  c.optOut()
  c.time("")
  c.time("ignored")
  c.timeEnd("missing")
  _ = await c.distinctID
  #expect(s.messages.count == 2)
  c.optIn()
  c.timeEnd("active")
  c.timeEnd("ignored")
  await c.flush()
  #expect(s.messages.count == 4)
  #expect(s.requests.isEmpty)
}

@Test func summaryLadders() {
  #expect(Histogram.frame == [4, 8, 12, 17, 25, 33, 50, 75, 100, 150, 250, 400, 700, 1000, 2000])
  #expect(
    Histogram.call == [
      10, 25, 50, 100, 150, 250, 400, 600, 1000, 1500, 2500, 4000, 6000, 10000, 30000,
    ])
  for ladder in [Histogram.frame, Histogram.call] {
    for (i, bound) in ladder.enumerated() {
      #expect(Histogram.bucket(ladder, bound) == i)
      #expect(Histogram.bucket(ladder, bound + 1) == i + 1)
    }
  }
}

@Test func summaryWindow() async throws {
  let s = try Server()
  defer { s.stop() }
  let clock = TimerClock()
  let wall = TimerClock()
  var o = s.options
  o.monotonicClock = clock.read
  o.clock = { Int64(wall.read()) }
  let c = Duckpanel.initialize(projectKey: "a+b", options: o)
  c.track("before")
  await c.saved()
  wall.advance(1_000_000)
  clock.advance(10000)
  for ms in [3.0, 4, 5, 16, 17, 18, 700, 701, 2001, -1, .nan] { c.recordFrame(ms) }
  c.screen("Cart")
  c.recordFrame(4.5)
  c.recordCall(endpoint: "items", method: "get", ms: 10, status: 404)
  c.recordCall(endpoint: "items", method: "GET", ms: 11, status: 500)
  c.recordCall(endpoint: "items", method: "GET", ms: 30001, status: nil)
  c.recordCall(endpoint: "items", method: "post", ms: 5, status: 600)
  c.recordCall(endpoint: "items", method: "post", ms: .infinity, status: nil)
  await c.saved()
  clock.advance(59999)
  c.checkDue()
  await c.flush()
  #expect(try s.events().count == 1)
  clock.advance(1)
  c.checkDue()
  await c.saved()
  wall.advance(1_000_000)
  c.track("after")
  await c.flush()
  let rows = try s.events()
  let props = rows.compactMap { $0["props"] as? Report }
  try #require(props.count == 6)
  #expect(props.first?["$session_id"] as? String != props.last?["$session_id"] as? String)
  #expect(rows.filter { $0["event"] as? String == "$frame_stats" }.count == 2)
  #expect(rows.filter { $0["event"] as? String == "$network_stats" }.count == 2)
  for p in props.dropFirst().dropLast() { #expect(p["$session_id"] == nil) }
  let scenes = props.filter { $0["$scene"] != nil }
  #expect(
    scenes.first { $0["$scene"] as? String == "unknown" }?["$buckets"] as? [Int] == [
      2, 1, 0, 2, 1, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 1,
    ])
  #expect(
    scenes.first { $0["$scene"] as? String == "Cart" }?["$buckets"] as? [Int] == [0, 1]
      + Array(repeating: 0, count: 14))
  let calls = props.filter { $0["$endpoint"] as? String == "items" }
  let get = try #require(calls.first { $0["$method"] as? String == "GET" })
  let post = try #require(calls.first { $0["$method"] as? String == "POST" })
  #expect(get["$failed"] as? Int == 2)
  #expect(post["$failed"] as? Int == 0)
  #expect(get["$buckets"] as? [Int] == [1, 1] + Array(repeating: 0, count: 13) + [1])
  #expect(post["$buckets"] as? [Int] == [1] + Array(repeating: 0, count: 15))
  #expect(s.messages.count == 3)
}

@Test func summaryCloseAndLimits() async throws {
  let s = try Server()
  defer { s.stop() }
  var o = s.options
  o.release = "r1"
  o.flushAt = 1
  let c = Duckpanel.initialize(projectKey: "a+b", options: o)
  for i in 0...10 {
    c.screen(String(i))
    c.recordFrame(5)
  }
  for i in 0...50 { c.recordCall(endpoint: String(i), method: "get", ms: 5, status: 200) }
  c.close()
  #expect(s.requests.isEmpty)
  let next = Duckpanel.initialize(projectKey: "a+b", options: o)
  await next.flush()
  let props = try s.events().compactMap { $0["props"] as? Report }
  #expect(props.count == 62)
  #expect(props.allSatisfy { $0["$session_start"] == nil })
  #expect(props.allSatisfy { $0["$release"] as? String == "r1" })
  #expect(
    Set(props.compactMap { $0["$scene"] as? String }) == Set((0..<10).map(String.init) + ["other"]))
  #expect(
    Set(props.compactMap { $0["$endpoint"] as? String })
      == Set((0..<50).map(String.init) + ["other"]))
  #expect(props.first { $0["$endpoint"] as? String == "other" }?["$method"] as? String == "OTHER")
}

@Test(arguments: ["off", "sample", "consent"])
func summaryDisabled(_ mode: String) async throws {
  let s = try Server()
  defer { s.stop() }
  var o = s.options
  if mode == "off" { o.performance = .init(frames: false, network: false) }
  if mode == "sample" { o.performanceSampleRate = 0 }
  let c = Duckpanel.initialize(projectKey: "a+b", options: o)
  c.recordFrame(1)
  c.recordCall(endpoint: "items", method: "get", ms: 1, status: nil)
  if mode == "consent" { c.optOut() }
  c.recordFrame(.nan)
  c.recordCall(endpoint: "items", method: "get", ms: 1, status: nil)
  c.optIn()
  c.close()
  let next = Duckpanel.initialize(projectKey: "a+b", options: o)
  await next.flush()
  #expect(s.requests.isEmpty)
  #expect(s.messages.isEmpty)
}
