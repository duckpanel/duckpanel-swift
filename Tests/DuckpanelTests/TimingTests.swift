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
  for key in ["plan", "$locale", "$screen", "$environment"] { #expect(p[key] == nil) }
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
