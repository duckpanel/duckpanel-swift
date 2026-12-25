import Foundation
import Testing

@testable import Duckpanel

extension Server {
  func events() throws -> [[String: Any]] {
    try requests.flatMap { try #require(unpack($0)["events"] as? [[String: Any]]) }
  }
}

@Test func identityAndUpdates() async throws {
  let s = try Server()
  defer { s.stop() }
  let c = DuckpanelClient(logger: s.options.logger)
  c.track("early")
  await c.flush()
  c.initialize(projectKey: "a+b", options: s.options)
  c.initialize(projectKey: "ignored", options: s.options)
  let id = await c.distinctID
  let uuid = try #require(UUID(uuidString: id))
  #expect(uuid.uuid.6 >> 4 == 4)
  c.register(["tier": "base", "$platform": "wrong", "$session_id": "wrong"])
  c.track("first", properties: ["tier": "custom", "$session_id": "custom"])
  c.identify("")
  c.identify("user")
  c.identify("user")
  c.setUserProperties(["a": 1])
  c.setOnce(["b": 2])
  c.increment("count")
  c.reset()
  c.track("new")
  await c.flush()
  let rows = try s.events()
  #expect(
    rows.compactMap { $0["event"] as? String } == [
      "first", "$identify", "$set", "$set_once", "$add", "new",
    ])
  try #require(rows.count == 6)
  let p = try #require(rows.map { $0["props"] } as? [[String: Any]])
  #expect(p[0]["tier"] as? String == "custom")
  #expect(p[0]["$session_id"] as? String == "custom")
  #expect(p[1]["$anon_distinct_id"] as? String == id)
  #expect(rows[1]["distinct_id"] as? String == "user")
  #expect(p[1]["tier"] as? String == "base")
  #if os(macOS)
    #expect(p[1]["$platform"] as? String == "macos")
    #expect(p[1]["$os"] as? String == "macos")
  #endif
  #expect(p[1]["$os_version"] != nil)
  #expect((p[1]["$locale"] as? String)?.contains("_") == false)
  #expect(p[2]["$set"] as? [String: Int] == ["a": 1])
  #expect(p[3]["$set_once"] as? [String: Int] == ["b": 2])
  #expect(p[4]["$add"] as? [String: Int] == ["count": 1])
  #expect(p[5]["tier"] == nil)
  #expect(p[5]["$session_id"] as? String != p[1]["$session_id"] as? String)
  #expect(await c.distinctID != id)
  #expect(s.messages.count == 4)
}

@Test func sessionsAndLifetime() async throws {
  let s = try Server()
  defer { s.stop() }
  var o = s.options
  o.ttl = ["months": 1]
  let start: Int64 = 1_738_281_600_000
  o.clock = { start }
  var c: DuckpanelClient? = Duckpanel.initialize(projectKey: "a+b", options: o)
  let id = await c?.distinctID
  c?.track("start", at: start)
  c?.track("boundary", at: start + 1_800_000, ttl: ["days": 2])
  c?.track("$internal", at: start + 3_600_001, ttl: ["days": 1])
  c?.track("march", at: start + 30 * 86_400_000)
  await c?.saved()
  c = nil
  let next = Duckpanel.initialize(projectKey: "a+b", options: s.options)
  #expect(await next.distinctID == id)
  next.track("restart")
  await next.flush()
  let rows = try s.events()
  #expect(rows.compactMap { $0["ttl_days"] as? Int } == [28, 2, 28, 31])
  let ids = rows.compactMap { ($0["props"] as? [String: Any])?["$session_id"] as? String }
  try #require(ids.count == 5)
  #expect(ids[0] == ids[1])
  #expect(ids[1] != ids[2])
  #expect(ids[3] != ids[4])
}

@Test func consentAcrossLaunches() async throws {
  let s = try Server()
  defer { s.stop() }
  var o = s.options
  var c: DuckpanelClient? = Duckpanel.initialize(projectKey: "a+b", options: o)
  c?.identify("known")
  await c?.saved()
  c = nil
  o.optOutByDefault = true
  c = Duckpanel.initialize(projectKey: "a+b", options: o)
  #expect(await c?.hasOptedOut == true)
  #expect(await c?.distinctID == "known")
  c?.optOut()
  await c?.saved()
  c = nil
  o.optOutByDefault = false
  c = Duckpanel.initialize(projectKey: "a+b", options: o)
  #expect(await c?.hasOptedOut == true)
  c?.reset()
  let id = await c?.distinctID
  #expect(id != "known")
  c?.track("", ttl: 0)
  c?.identify("ignored")
  c?.register(["ignored": true])
  c?.increment("ignored")
  await c?.flush()
  c?.optIn()
  await c?.saved()
  c = nil
  o.optOutByDefault = true
  let next = Duckpanel.initialize(projectKey: "a+b", options: o)
  #expect(await next.hasOptedOut == false)
  #expect(await next.distinctID == id)
  next.track("ok")
  await next.flush()
  let rows = try s.events()
  #expect(rows.compactMap { $0["event"] as? String } == ["ok"])
  #expect((rows.first?["props"] as? [String: Any])?["ignored"] == nil)
  #expect(s.messages.isEmpty)
}

@Test func discardDuringSend() async throws {
  let s = try Server([0])
  defer { s.stop() }
  var o = s.options
  o.requestTimeout = 0.5
  o.flushAt = 2
  let c = Duckpanel.initialize(projectKey: "a+b", options: o)
  for _ in 0..<5 { c.track("old") }
  await c.saved()
  c.optOut()
  c.optIn()
  c.track("new")
  await c.flush()
  let state = try Outbox.load(Outbox.file(directory: s.directory, key: "a+b"))
  #expect(state.batches.isEmpty && state.rows.isEmpty && state.dropped == 0)
  #expect(try s.events().compactMap { $0["event"] as? String } == ["old", "old", "new"])
}

@Test @MainActor func mergedPropertyLimit() async throws {
  let s = try Server()
  defer { s.stop() }
  var options = s.options
  options.environment = "production"
  options.release = "2.1 (1)"
  options.appVersion = "2.1"
  options.screenSize = { CGSize(width: 390, height: 844) }
  let c = Duckpanel.initialize(projectKey: "a+b", options: options)
  c.register(["tier": "base"])
  var caller = Dictionary(uniqueKeysWithValues: (0..<244).map { ("key\($0)", $0) })
  c.track("atLimit", properties: caller)
  caller["extra"] = 1
  caller["another"] = 2
  c.track("overLimit", properties: caller)
  await c.flush()

  let rows = try s.events()
  #expect(rows.compactMap { $0["event"] as? String } == ["atLimit"])
  let props = try #require(rows.first?["props"] as? [String: Any])
  #expect(props.count == 255)
  for key in [
    "$platform", "$os", "$os_version", "$locale", "$session_id", "tier", "$app_version", "$screen",
    "$device_model",
  ] {
    #expect(props[key] != nil)
  }
  #expect(s.messages == ["duckpanel: more than 255 properties"])
}

@Test func trackRefusesReservedNames() async throws {
  let s = try Server()
  defer { s.stop() }
  let c = DuckpanelClient(logger: s.options.logger)
  c.initialize(projectKey: "a+b", options: s.options)
  let names = [
    "$error", "$timing", "$app_start", "$screen_load", "$web_vitals", "$hang", "$frame_stats",
    "$network_stats", "$group_set",
  ]
  for name in names { c.track(name) }
  c.track("open")
  await c.flush()
  #expect(s.messages.first == "duckpanel: $error is reserved for error capture")
  #expect(s.messages.count == names.count)
  for (message, name) in zip(s.messages, names) {
    #expect(message.hasPrefix("duckpanel: " + name))
  }
  let events = try s.events()
  #expect(events.map { $0["event"] as? String } == ["open"])
}

@Test func sessionStart() async throws {
  let s = try Server()
  defer { s.stop() }
  let c = Duckpanel.initialize(projectKey: "a+b", options: s.options)
  c.track("")
  c.track("first", at: 0)
  c.track("second", at: 1)
  c.track("idle", at: 1_800_002)
  c.reset()
  c.track("reset")
  await c.flush()
  let props = try s.events().compactMap { $0["props"] as? Report }
  #expect(props.map { $0["$session_start"] as? Bool } == [true, nil, true, true])
}

@Test func reservedProperties() async throws {
  let s = try Server()
  defer { s.stop() }
  let c = Duckpanel.initialize(projectKey: "a+b", options: s.options)
  let keys = [
    "$session_start", "$groups", "$referrer_host", "$utm_source", "$utm_medium", "$utm_campaign",
    "$utm_term", "$utm_content",
  ]
  let reserved = Dictionary(uniqueKeysWithValues: keys.map { ($0, "x") })
  c.register(reserved)
  c.track("first")
  c.track("second", properties: reserved)
  c.setUserProperties(reserved)
  await c.flush()
  let props = try s.events().compactMap { $0["props"] as? Report }
  try #require(props.count == 3)
  #expect(props[0]["$session_start"] as? Bool == true)
  #expect(keys.dropFirst().allSatisfy { props[0][$0] == nil })
  #expect(keys.allSatisfy { props[1][$0] == nil && props[2][$0] == nil })
  #expect(props[2]["$set"] as? [String: String] == reserved)
  #expect(s.messages.count == 2)
}

@Test func screenOnEvents() async throws {
  let s = try Server()
  defer { s.stop() }
  let c = Duckpanel.initialize(projectKey: "a+b", options: s.options)
  c.track("a")
  c.register(["$screen_name": "Default"])
  c.screen("Shop")
  c.track("b")
  c.screen("Cart")
  c.track("c")
  c.identify("user")
  c.track("d", properties: ["$screen_name": "Override"])
  c.captureError("failure")
  c.recordAppStart(ms: 10, kind: "warm")
  await c.flush()
  let rows = try s.events()
  #expect(
    rows.map { $0["event"] as? String } == [
      "a", "b", "c", "$identify", "d", "$error", "$app_start",
    ])
  let props = rows.compactMap { $0["props"] as? Report }
  #expect(
    props.map { $0["$screen_name"] as? String } == [
      nil, "Shop", "Cart", "Cart", "Override", "Cart", nil,
    ])
}

@Test @MainActor func markedEventOverLimitLeavesMark() async throws {
  let s = try Server()
  defer { s.stop() }
  var options = s.options
  options.environment = "production"
  options.release = "2.1 (1)"
  options.appVersion = "2.1"
  options.screenSize = { CGSize(width: 390, height: 844) }
  let c = Duckpanel.initialize(projectKey: "a+b", options: options)
  // Nine automatic properties including the session ID and release, before the start mark.
  let caller = Dictionary(uniqueKeysWithValues: (0..<(255 - 9)).map { ("key\($0)", $0) })
  c.track("overLimit", properties: caller)
  c.track("next")
  c.track("atLimit", properties: caller)
  await c.flush()
  let rows = try s.events()
  #expect(rows.map { $0["event"] as? String } == ["next", "atLimit"])
  #expect((rows.first?["props"] as? Report)?["$session_start"] as? Bool == true)
  #expect((rows.last?["props"] as? Report)?.count == 255)
  #expect(s.messages == ["duckpanel: more than 255 properties"])
}

@Test func groupMembership() async throws {
  let s = try Server()
  defer { s.stop() }
  let first = Duckpanel.initialize(projectKey: "a+b", options: s.options)
  first.group("team", id: "gone")
  first.group("team", id: nil)
  first.screen("Home")
  first.register(["tier": "base"])
  first.group("company", id: "acme", properties: ["plan": "pro"])
  await first.flush()
  let groupsFile = Outbox.file(directory: s.directory, key: "a+b")
    .deletingPathExtension().appendingPathExtension("groups")
  #expect(FileManager.default.fileExists(atPath: groupsFile.path))
  first.close()
  let c = Duckpanel.initialize(projectKey: "a+b", options: s.options)
  c.optOut()
  c.group("company", id: "ignored")
  c.group("Invalid", id: "")
  c.optIn()
  c.track("open")
  c.captureError("failure")
  c.recordAppStart(ms: 10, kind: "warm")
  c.time("work")
  c.timeEnd("work")
  await c.saved()
  #expect(FileManager.default.fileExists(atPath: groupsFile.path))
  c.reset()
  c.track("reset")
  await c.flush()
  #expect(!FileManager.default.fileExists(atPath: groupsFile.path))
  #expect(s.messages.isEmpty)
  let rows = try s.events()
  #expect(
    rows.map { $0["event"] as? String } == [
      "$group_set", "open", "$error", "$app_start", "$timing", "reset",
    ])
  let props = rows.compactMap { $0["props"] as? Report }
  let set = try #require(props.first)
  #expect(set["$groups"] as? [String: String] == ["company": "acme"])
  #expect(set["$group_type"] as? String == "company")
  #expect(set["$group_id"] as? String == "acme")
  #expect(set["$set"] as? [String: String] == ["plan": "pro"])
  #expect(set["tier"] as? String == "base")
  #expect(set["$screen_name"] as? String == "Home")
  for p in props.dropFirst().prefix(2) {
    #expect(p["$groups"] as? [String: String] == ["company": "acme"])
  }
  for p in props.dropFirst(3) { #expect(p["$groups"] == nil) }
}

@Test func groupLimits() async throws {
  let s = try Server()
  defer { s.stop() }
  let c = Duckpanel.initialize(projectKey: "a+b", options: s.options)
  let groups = ["a": "1", "b": "2", "c": "3", "d": "4", "e": "5"]
  c.group("Company", id: "x", properties: [:])
  for (type, id) in groups { c.group(type, id: id) }
  c.group("a", id: "1")
  c.group("a", id: "", properties: [:])
  c.group("a", id: String(repeating: "x", count: 256), properties: [:])
  c.group("sixth", id: "x", properties: [:])
  c.group("a", id: "x", rawProperties: [])
  c.group("a", id: "x", properties: ["deep": [[[1]]]])
  c.group("a", id: "x", properties: ["big": String(repeating: "x", count: 8192)])
  c.track("check")
  await c.flush()
  #expect(s.messages.count == 7)
  let rows = try s.events()
  #expect(rows.count == 1)
  let props = rows.first?["props"] as? Report
  #expect(props?["$groups"] as? [String: String] == groups)
}

@Test func refusedGroupSet() async throws {
  let s = try Server()
  defer { s.stop() }
  let c = Duckpanel.initialize(projectKey: "a+b", options: s.options)
  defer { c.close() }
  c.group("team", id: "old")
  c.track("first")
  await c.flush()
  let first = try #require(try s.events().first?["props"] as? Report)
  c.register(Dictionary(uniqueKeysWithValues: (0..<(255 - first.count)).map { ("p\($0)", 1) }))
  c.group("team", id: "new", properties: ["plan": "pro"])
  c.track("next")
  await c.flush()
  #expect(s.messages.contains { $0.contains("255") })
  let rows = try s.events()
  #expect(rows.compactMap { $0["event"] as? String } == ["first", "next"])
  let props = rows.last?["props"] as? Report
  #expect(props?["$groups"] as? [String: String] == ["team": "old"])
}
