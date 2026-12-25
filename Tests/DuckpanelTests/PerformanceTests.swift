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
  let c = Duckpanel.initialize(projectKey: "a+b", options: o)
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
  #expect(props.first?["$session_start"] as? Bool == true)
  #expect(props.dropFirst().allSatisfy { $0["$session_start"] == nil })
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
  let c = Duckpanel.initialize(projectKey: "a+b", options: o)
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
    let c = Duckpanel.initialize(projectKey: "a+b", options: o)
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

@Test func endpointNames() {
  let cases = [
    ("https://api.example.com/users/8841/orders", "api.example.com/users/*/orders"),
    ("https://API.Example.com/v1/users", "api.example.com/v1/users"),
    ("https://api.example.com:443/a", "api.example.com/a"),
    ("http://localhost:8080/items/42?x=1#f", "localhost:8080/items/*"),
    ("http://localhost:80/items", "localhost/items"),
    ("https://u:p@api.example.com/x", "api.example.com/x"),
    (
      "https://api.example.com/orders/3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f",
      "api.example.com/orders/*"
    ),
    (
      "https://api.example.com/commits/9fceb02d0ae598e95dc970b74767f19372d61af8",
      "api.example.com/commits/*"
    ),
    ("https://api.example.com/files/deadbeefcafe", "api.example.com/files/deadbeefcafe"),
    ("https://api.example.com/tokens/abcDEF123456ghiJKL", "api.example.com/tokens/*"),
    ("https://api.example.com/v2/report-2024", "api.example.com/v2/report-2024"),
    ("https://api.example.com", "api.example.com/"),
    ("https://api.example.com/search?q=1", "api.example.com/search"),
  ]
  for (url, name) in cases { #expect(Duckpanel.endpointName(url) == name) }
  for url in ["data:x", "ftp://h/x", "not a url", "http:///x"] {
    #expect(Duckpanel.endpointName(url) == nil)
  }
}

@Test func requestSummaries() async throws {
  let s = try Server()
  defer { s.stop() }
  let clock = PerformanceClock()
  var o = s.options
  o.monotonicClock = clock.read
  let privateURL = "https://u:p@h/x/8841?token=s#f"
  o.networkName = { url, method, name in
    #expect(method == "GET")
    switch url {
    case privateURL:
      #expect(name == "h/x/*")
      return name
    case "https://h/drop": return nil
    case "https://h/rename": return "renamed"
    case "https://h/empty": return ""
    default:
      Issue.record("Unexpected URL passed to networkName")
      return name
    }
  }
  let c = Duckpanel.initialize(projectKey: "a+b", options: o)
  defer { c.close() }
  func record(_ url: String, _ status: Int? = nil) {
    c.recordRequest(url: url, method: "get", ms: 10, status: status)
  }
  record(privateURL)
  record("https://h/drop")
  record("https://h/rename", 503)
  record("https://h/empty", 404)
  record("https://h/empty", 404)
  record("data:x")
  await c.saved()
  clock.advance(60000)
  c.checkDue()
  await c.flush()
  let rows = try s.events().compactMap { $0["props"] as? Report }
  #expect(rows.count == 3)
  for (name, failed) in ["h/x/*": 1, "renamed": 1, "h/empty": 0] {
    let row = try #require(rows.first { $0["$endpoint"] as? String == name })
    #expect(row["$failed"] as? Int == failed)
    #expect(row["$method"] as? String == "GET")
  }
  #expect(s.messages.count == 1)
  #expect(s.messages.first?.hasPrefix("duckpanel: ") == true)
  let batches = try s.requests.map(unpack)
  let body = String(decoding: try JSONSerialization.data(withJSONObject: batches), as: UTF8.self)
  for secret in ["u:p", "token", "#f"] { #expect(!body.contains(secret)) }
}

@Test func requestBaseBoundary() async throws {
  let s = try Server()
  defer { s.stop() }
  let clock = PerformanceClock()
  let base = "https://host.example"
  var o = s.options
  o.endpoint = URL(string: base)
  o.monotonicClock = clock.read
  let c = Duckpanel.initialize(projectKey: "a+b", options: o)
  defer { c.close() }
  for suffix in ["", "/v1/batch?key=k", "?x", "#f", ".evil/x"] {
    c.recordRequest(url: base + suffix, method: "get", ms: 10, status: 200)
  }
  await c.saved()
  clock.advance(60000)
  c.checkDue()
  await c.saved()
  let file = Outbox.file(directory: o.storageDirectory, key: "a+b")
  var box = try Outbox.load(file)
  try box.replay(file, warn: o.logger)
  #expect(box.rows.count == 1)
  let props = try #require(box.rows.first?.object["props"] as? Report)
  #expect(props["$endpoint"] as? String == "host.example.evil/x")
  c.optOut()
}

@Test func disabledRequestNaming() throws {
  let s = try Server()
  defer { s.stop() }
  for mode in 0...2 {
    var o = s.options
    o.networkName = { _, _, _ in
      Issue.record("Unexpected networkName call")
      return nil
    }
    if mode == 0 { o.performance.network = false }
    if mode == 1 { o.performanceSampleRate = 0 }
    let c = Duckpanel.initialize(projectKey: "a+b", options: o)
    if mode == 2 { c.optOut() }
    c.recordRequest(url: "https://h/x", method: "get", ms: 1, status: nil)
    c.close()
  }
}
