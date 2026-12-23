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
