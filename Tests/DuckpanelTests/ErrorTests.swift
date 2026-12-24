import Foundation
import Testing

@testable import Duckpanel

private typealias Props = [String: Any]

@Test func durableReport() async throws {
  enum Failure: Error { case missing }
  let s = try Server()
  defer { s.stop() }
  var o = s.options
  o.release = "1"
  o.debugID = "debug"
  o.updateID = "update"
  o.environment = "development"
  o.captureErrors = false
  o.ttl = ["days": 3]
  let callLine: Int
  do {
    let c = Duckpanel.initialize(projectKey: "a+b", options: o)
    c.register(["tier": "basic"])
    c.track("step", properties: ["index": 2])
    c.identify("user")
    callLine = #line + 1
    c.captureError(Failure.missing, context: ["nested": ["a": ["b": [1]]]])
    let box = try Outbox.load(Outbox.file(directory: s.directory, key: "a+b"))
    #expect(box.rows.last?.object["event"] as? String == "$error")
  }
  let next = Duckpanel.initialize(projectKey: "a+b", options: o)
  await next.flush()
  let row = try #require(s.events().last)
  #expect(row["ttl_days"] as? Int == 3)
  let p = try #require(row["props"] as? Props)
  for (k, v) in [
    "$mechanism": "exception", "$error_type": "Failure", "$error_message": "missing",
    "$environment": "development",
    "$release": "1", "$debug_id": "debug", "$update_id": "update", "tier": "basic",
  ] {
    #expect(p[k] as? String == v)
  }
  #expect(p["$handled"] as? Bool == true && p["$fatal"] as? Bool == false)
  #expect(p["$platform"] != nil && p["$session_id"] != nil && p["$context"] != nil)
  let f = try #require((p["$frames"] as? [Props])?.first)
  #expect(f["in_app"] as? Bool == true)
  #expect(f["line"] as? Int == callLine)
  #expect(f["column"] as? Int == 18)  // Opening parenthesis of c.captureError.
  #expect(f["function"] != nil && f["file"] != nil)
  let crumb = try #require((p["$trail"] as? [Props])?.first)
  #expect(crumb["message"] as? String == "step" && crumb["kind"] as? String == "event")
  #expect(crumb["t"] is Int && crumb["data"] as? [String: Int] == ["index": 2])
  #expect((p["$trail"] as? [Props])?.last?["message"] as? String == "$identify")
}

@Test func unknownColumn() async throws {
  let s = try Server()
  defer { s.stop() }
  let c = Duckpanel.initialize(projectKey: "a+b", options: s.options)
  c.captureError(CancellationError(), column: 0)
  await c.flush()
  let props = try #require(s.events().last?["props"] as? Props)
  let frame = try #require((props["$frames"] as? [Props])?.first)
  #expect(frame["column"] == nil)
}

@Test func reportLimits() async throws {
  let s = try Server()
  defer { s.stop() }
  var o = s.options
  let long = String(repeating: "界", count: 3000)
  o.beforeSend = { report in
    var p = report
    p["$frames"] =
      [["function": long, "in_app": true]] + Array(repeating: ["file": "x"], count: 101)
    return p
  }
  let c = Duckpanel.initialize(projectKey: "a+b", options: o)
  c.track("large", properties: ["data": String(repeating: "x", count: 3000)])
  c.register(
    Dictionary(
      uniqueKeysWithValues: (0..<9).map { ("k\($0)", String(repeating: "a", count: 8000)) }))
  c.captureError(long, context: ["big": long])
  c.captureError("second", context: ["big": String(repeating: "a", count: 70000)])
  await c.flush()
  let rows = try s.events()
  let p = try #require(rows.dropFirst().first?["props"] as? Props)
  #expect(p["k0"] == nil && p["$context"] != nil)
  #expect(try JSONSerialization.data(withJSONObject: p).count <= 65536)
  #expect(p["$error_message"] as? String == String(long.prefix(2730)))
  let frames = try #require(p["$frames"] as? [Props])
  #expect(frames.count == 100 && frames.first?["function"] as? String == String(long.prefix(341)))
  let crumb = try #require((p["$trail"] as? [Props])?.first)
  #expect(crumb["data"] == nil)
  let last = try #require(rows.last?["props"] as? Props)
  #expect(last["$context"] == nil && rows.count == 3)
}

@Test func hookAndConsent() async throws {
  let s = try Server()
  defer { s.stop() }
  var o = s.options
  o.beforeSend = { report in
    #expect(report["$mechanism"] as? String == "exception")
    let message = report["$error_message"] as? String
    #expect(message != "private")
    guard message != "discard" else { return nil }
    var p = report
    p["$error_message"] = "discard"
    return p
  }
  let c = Duckpanel.initialize(projectKey: "a+b", options: o)
  c.track("old")
  c.optOut()
  c.captureError("private")
  c.optIn()
  c.captureError("discard")
  c.captureError("first")
  c.track("old")
  c.reset()
  for i in 0..<6 { c.captureError(String(i)) }
  await c.flush()
  let reports = try s.events().filter { $0["event"] as? String == "$error" }
  #expect(reports.count == 5)
  for row in reports {
    let p = try #require(row["props"] as? Props)
    #expect(p["$mechanism"] as? String == "exception")
    #expect(p["$error_message"] as? String == "discard")
    #expect((p["$trail"] as? [Props])?.isEmpty == true)
  }
}

@Test func slidingLimitAndEviction() {
  var limiter = ErrorLimiter()
  func admit(_ i: Int, _ time: Int64 = 0) -> Int? {
    limiter.admit(["$error_message": String(i)], at: time)
  }
  for i in 0..<5 { #expect(admit(0, Int64(i)) == 0) }
  for i in 1..<1000 { #expect(admit(i, 5) == 0) }
  #expect(admit(0, 6) == nil)
  #expect(admit(1000, 7) == 0)
  #expect(limiter.count == 1000)
  #expect(admit(0, 59999) == nil)
  #expect(admit(0, 60000) == 2)
  #expect(admit(0, 60000) == nil)
  #expect(admit(0, 60001) == 1)
}

@Test func recentEventCrumbs() throws {
  var reports = ErrorReports()
  for i in 0...100 { reports.track(String(i), props: [:], time: Int64(i)) }
  #expect(reports.trail.count == 100)
  #expect(reports.trail.first?["message"] as? String == "1")
  reports.track(String(repeating: "界", count: 900), props: [:], time: 101)
  let crumb = try #require(reports.trail.last)
  #expect(try JSONSerialization.data(withJSONObject: crumb).count <= 2048)
  let message = try #require(crumb["message"] as? String)
  #expect(!message.isEmpty && message.allSatisfy { $0 == "界" })
}

@Test func firstAppFrameLimit() {
  var limiter = ErrorLimiter()
  func report(_ system: Int, _ app: Int) -> Props {
    [
      "$mechanism": "exception", "$error_type": "Failure", "$error_message": "missing",
      "$frames": [
        ["in_app": false, "line": system], ["in_app": true, "line": app],
      ],
    ]
  }
  for i in 0..<5 { #expect(limiter.admit(report(i, 1), at: 0) == 0) }
  #expect(limiter.admit(report(5, 1), at: 0) == nil)
  #expect(limiter.admit(report(5, 2), at: 0) == 0)
}

@Test func eventNetworkData() throws {
  var reports = ErrorReports()
  reports.track(
    "request",
    props: [
      "url": "/path?token=secret", "headers": ["key": "secret"], "body": "secret", "status": 404,
    ], time: 1)
  let data = try #require(reports.trail.last?["data"] as? Props)
  #expect(data["url"] as? String == "/path" && data["status"] as? Int == 404)
  #expect(data["headers"] == nil && data["body"] == nil)
}

@Test func screenRoutes() {
  for (path, expected) in [
    ("/orders/8841", "/orders/*"), ("/orders/8841?tab=items", "/orders/*"),
    ("/docs/v1/intro#top", "/docs/v1/intro"), ("/settings/profile", "/settings/profile"),
    ("/u/3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f/edit", "/u/*/edit"),
    ("/blog/2024/12/my-post", "/blog/*/*/my-post"), ("/level_1", "/level_1"), ("/", "/"),
    // An empty route, once the query and fragment are dropped, is /.
    ("", "/"), ("?a=1", "/"), ("#x", "/"),
    ("/abc123abcdef/long_token-12345/abcdefghijklmnop", "/*/*/abcdefghijklmnop"),
    // IDs are ASCII digits only, as in the other SDKs.
    ("/orders/\u{661}\u{662}\u{663}", "/orders/\u{661}\u{662}\u{663}"),
  ] {
    #expect(Duckpanel.routeName(path) == expected)
  }
}

@Test func screenReports() async throws {
  let s = try Server()
  defer { s.stop() }
  var o = s.options
  o.beforeSend = { report in
    var edited = report
    edited["$context"] = ["seen": report["$screen_name"] as? String ?? "none"]
    return edited
  }
  let c = Duckpanel.initialize(projectKey: "a+b", options: o)
  c.captureError("before")
  c.screen("Order 8841")
  c.captureError("literal")
  c.screen(path: "/orders/8841?tab=2")
  c.captureError("route")
  await c.flush()
  c.reset()
  c.optOut()
  // While opted out, screen still sets the current screen, without a crumb.
  c.screen("Settings")
  c.optIn()
  c.captureError("after")
  await c.flush()
  let reports = try s.events().compactMap { $0["props"] as? Props }
  try #require(reports.count == 4)
  #expect(reports[0]["$screen_name"] == nil)
  for (i, name) in [(1, "Order 8841"), (2, "/orders/*"), (3, "Settings")] {
    #expect(reports[i]["$screen_name"] as? String == name)
    #expect((reports[i]["$context"] as? Props)?["seen"] as? String == name)
    let trail = try #require(reports[i]["$trail"] as? [Props])
    if i == 3 {
      #expect(trail.isEmpty)
    } else {
      #expect(trail.last?["kind"] as? String == "screen")
      #expect(trail.last?["message"] as? String == name)
    }
  }
}

@Test func screenLimits() async throws {
  let s = try Server()
  defer { s.stop() }
  let c = Duckpanel.initialize(projectKey: "a+b", options: s.options)
  let limit = String(repeating: "e\u{301}", count: 100)
  c.screen(path: "?empty")
  c.screen(limit + "a")
  c.screen("")
  c.screen(path: limit + "b")
  c.captureError("limits")
  await c.flush()
  let props = try #require(s.events().last?["props"] as? Props)
  #expect(props["$screen_name"] as? String == limit)
  let trail = try #require(props["$trail"] as? [Props])
  #expect(trail.compactMap { $0["message"] as? String } == ["/", limit, limit])
  #expect(s.messages.count == 3)
}
