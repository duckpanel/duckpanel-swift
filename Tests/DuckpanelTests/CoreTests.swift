import Foundation
import Testing

@testable import Duckpanel

private typealias Object = [String: Any]
private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent()
  .appendingPathComponent(".cache/sdk-contract-v1.2.0/fixtures")

@Test func requestBodies() throws {
  let urls = try FileManager.default.contentsOfDirectory(
    at: fixtures.appendingPathComponent("requests"), includingPropertiesForKeys: nil
  ).filter { $0.pathExtension == "json" }
  #expect(urls.count >= 6)
  for url in urls {
    var expected = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Object)
    #expect(expected["_url"] as? String == Wire.path(key: "test"))
    expected = expected.filter { !$0.key.hasPrefix("_") }
    var sdk = try #require(expected["sdk"] as? Object)
    sdk["name"] = SDK.name
    sdk["version"] = SDK.version
    expected["sdk"] = sdk
    let id = try #require(UUID(uuidString: expected["batch_id"] as? String ?? ""))
    let rows = try #require(expected["events"] as? [Object])
    let events = try rows.map { row in
      let name = try #require(row["event"] as? String)
      let time = try #require(row["time"] as? Int64)
      let distinct = try #require(row["distinct_id"] as? String)
      let props = try #require(row["props"] as? Object)
      return try #require(
        WireEvent(
          name: name, time: time, distinctID: distinct, props: props,
          ttlDays: row["ttl_days"] as? Int, errorCapture: name == "$error",
          warn: { Issue.record(Comment(rawValue: $0)) }))
    }
    let body = try #require(Wire.batch(events, id: id, dropped: sdk["dropped"] as? Int ?? 0))
    let decoded = try JSONSerialization.jsonObject(with: body)
    let actual = try JSONSerialization.data(withJSONObject: decoded, options: .sortedKeys)
    let wanted = try JSONSerialization.data(withJSONObject: expected, options: .sortedKeys)
    #expect(actual == wanted)
  }
}

@Test func boundaries() throws {
  func accepts(
    _ name: String = "open", _ props: Object = [:], distinct: String = "id", ttl: Int? = nil
  ) -> Bool {
    var messages = [String]()
    let event = WireEvent(
      name: name, time: 0, distinctID: distinct, props: props, ttlDays: ttl,
      warn: { messages.append($0) })
    #expect(messages.count == (event == nil ? 1 : 0))
    #expect(messages.allSatisfy { $0.hasPrefix("duckpanel: ") })
    return event != nil
  }
  let name = String(repeating: "😀", count: 255)
  #expect(accepts(name))
  #expect(!accepts(name + "x"))
  #expect(!accepts(""))
  #expect(!accepts("$error"))
  #expect(accepts("$timing", ["$name": "load", "$duration_ms": 10]))
  #expect(!accepts(distinct: ""))
  #expect(!accepts(ttl: 0))
  #expect(!accepts(ttl: 3651))
  var props: Object = Dictionary(uniqueKeysWithValues: (0..<255).map { (String($0), $0 as Any) })
  #expect(accepts("x", props))
  props["extra"] = true
  #expect(!accepts("x", props))
  let value = String(repeating: "é", count: 4095)
  #expect(accepts("x", ["a": value]))
  #expect(!accepts("x", ["a": value + "!"]))
  #expect(accepts("x", ["a": [["b": [1]]]]))
  #expect(!accepts("x", ["a": [["b": [[1]]]]]))
  for bad: Any in [Double.nan, Double.infinity, -Double.infinity, Date()] as [Any] {
    #expect(!accepts("x", ["a": [bad]]))
  }
  let event = try #require(
    WireEvent(name: "x", time: 0, distinctID: "id", props: [:], warn: { _ in }))
  #expect(Wire.batch([]) == nil)
  #expect(Wire.batch(Array(repeating: event, count: 500)) != nil)
  #expect(Wire.batch(Array(repeating: event, count: 501)) == nil)
  #expect(Wire.batch([event], dropped: -1) == nil)
  #expect(Wire.path(key: "a+b&c") == "/v1/batch?key=a%2Bb%26c")
}

@Test func calendarCases() throws {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = try #require(TimeZone(identifier: "Pacific/Auckland"))
  let data = try Data(contentsOf: fixtures.appendingPathComponent("ttl-cases.json"))
  let cases = try #require(JSONSerialization.jsonObject(with: data) as? [Object])
  #expect(cases.count == 8)
  for row in cases {
    let time = try #require(row["time_ms"] as? Int64)
    let days = try #require(row["days"] as? Int)
    let ttl = try #require(TTL(parts: row["ttl"]))
    #expect(ttl.days(at: time, calendar: calendar) == days)
    #expect(ttl.eventDays(at: time) == (row["event_days"] as? Int ?? days))
    var warnings = [String]()
    let valid = TTL.validate(row["ttl"], now: time, warn: { warnings.append($0) })
    let accepted = row["init_valid"] as? Bool ?? true
    #expect((valid != nil) == accepted)
    #expect(warnings.count == (accepted ? 0 : 1))
  }
  // Late on January 31 UTC, already February in Auckland.
  let month = try #require(TTL(parts: ["months": 1]))
  #expect(month.days(at: 1_769_817_600_000 + 82_800_000, calendar: calendar) == 28)
}

@Test func lifetimeWarnings() {
  let invalid: [Any] = [
    1, NSNull(), [:], ["hours": 1], ["days": true], ["days": "1"], ["days": 1.2],
    ["days": Double.nan], ["days": Int.max], ["weeks": 1, "days": -1], ["days": 0], ["days": 3651],
  ]
  for value in invalid {
    var messages = [String]()
    let result = TTL.validate(value, now: 0, warn: { messages.append($0) })
    #expect(result == nil)
    #expect(
      messages == [
        "duckpanel: ttl must be { months, weeks, days } in whole numbers, adding up to 1 to 3650 days; ignored"
      ])
  }
  let warn: (String) -> Void = { _ in Issue.record("unexpected warning") }
  #expect(TTL.validate(nil, now: 0, warn: warn) == nil)
  #expect(TTL.validate(["days": 3650], now: 0, warn: warn) != nil)
  #expect(TTL.validate(["days": 1], now: 0, warn: warn) != nil)
}
