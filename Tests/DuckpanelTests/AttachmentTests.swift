import Foundation
import Testing

@testable import Duckpanel

private final class Source: ScreenshotSource, @unchecked Sendable {
  var blockedCalls = 0
  var masks = [Bool]()
  var steps = [Int]()
  var reads = 0
  var hidden = false
  var available = true
  var sizes = [42]
  var onCapture: (() -> Void)?
  func blocked(deadline: DispatchTime) -> Bool {
    blockedCalls += 1
    return hidden
  }
  func capture(mask: Bool, deadline: DispatchTime) -> Picture? {
    masks.append(mask)
    onCapture?()
    guard available else { return nil }
    return Picture(contentType: "image/jpeg") { step in
      self.steps.append(step)
      return Data(count: self.sizes[step])
    }
  }
}

@Suite(.serialized) struct AttachmentTests {
  nonisolated(unsafe) private static var now = 0.0
  private let source = Source()
  private func options() -> DuckpanelOptions {
    var o = DuckpanelOptions(endpoint: "http://127.0.0.1:0")
    o.captureErrors = false
    o.flushInterval = 600
    o.screenshotSource = source
    o.logSource = { [source] in
      source.reads += 1
      return ["raw"]
    }
    o.monotonicClock = { Self.now }
    return o
  }
  private func run(_ options: DuckpanelOptions, screen: String? = nil, count: Int = 1) throws
    -> [Report]
  {
    try reports(options) { c in
      if let screen { c.screen(screen) }
      for i in 0..<count { c.captureError(String(i / 6)) }
    }.flatMap { $0["$attachments"] as? [Report] ?? [] }
  }

  private func reports(_ options: DuckpanelOptions, capture: (DuckpanelClient) -> Void) throws
    -> [Report]
  {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    var o = options
    o.storageDirectory = dir
    let c = Duckpanel.initialize(projectKey: "key", options: o)
    defer { c.close() }
    capture(c)
    let box = try Outbox.load(Outbox.file(directory: dir, key: "key"))
    return box.rows.compactMap { $0.object["props"] as? Report }
  }

  @Test func resetDuringCapture() throws {
    Self.now += 2000
    var o = options()
    o.attachOn = .all
    o.attachScreenshot = true
    let rows = try reports(o) { client in
      source.onCapture = { client.reset() }
      client.captureError("during reset")
    }
    #expect(source.masks.count == 1)
    #expect(rows.count == 1)
    #expect(rows.first?["$error_message"] as? String == "during reset")
    #expect(rows.first?["$attachments"] == nil)
  }

  @Test func limiterStopsBothSources() throws {
    var o = options()
    o.attachOn = .all
    o.attachScreenshot = true
    o.attachLogs = true
    // Leave room for another item so the holding cap cannot hide a limiter failure.
    o.beforeAttachment = { $0.kind == .screenshot }
    let rows = try reports(o) { client in
      for _ in 0..<5 {
        Self.now += 2000
        client.captureError("same")
      }
      #expect(source.reads == 5 && source.masks.count == 5)
      Self.now += 2000
      client.captureError("same")
      #expect(source.reads == 5 && source.masks.count == 5)
    }
    #expect(rows.count == 5)
  }

  @Test func byteLimitDuringCollection() throws {
    Self.now += 2000
    var o = options()
    o.attachOn = .all
    o.attachScreenshot = true
    o.attachLogs = true
    let sources = try #require(Attachments(o))
    let items = sources.collect([:], count: 1, bytes: 5_242_879)
    #expect(source.masks.count == 1 && source.reads == 1)
    #expect(items.isEmpty)
  }

  @Test func byteLimitAtCommit() throws {
    Self.now += 2000
    var o = options()
    o.attachOn = .all
    o.attachScreenshot = true
    let sources = try #require(Attachments(o))
    let bytes = 5_242_880 - 42
    let first = sources.collect([:], count: 1, bytes: bytes)
    Self.now += 2000
    let second = sources.collect([:], count: 1, bytes: bytes)
    #expect(first.count == 1 && second.count == 1)
    let accepted = Attachments.accepted(first, count: 1, bytes: bytes)
    let item = try #require(accepted.first)
    #expect(Attachments.accepted(second, count: 2, bytes: bytes + item.data.count).isEmpty)
  }

  @Test func eligibility() throws {
    var o = options()
    #expect(try run(o).isEmpty)
    o.attachScreenshot = true
    o.attachLogs = true
    #expect(try run(o).isEmpty)
    o.attachOn = .all
    o.beforeSend = { _ in nil }
    #expect(try run(o).isEmpty)
    #expect(source.blockedCalls == 0 && source.reads == 0)
    o.beforeSend = nil
    o.attachScreenshot = false
    #expect(try run(o, count: 6).count == 5)
    #expect(source.reads == 5)
    #expect(try run(o, count: 14).count == 10)
    #expect(source.reads == 15)
    #expect(!Attachments.hasRoom(count: 1, bytes: 5_242_880))
  }
  @Test func screens() throws {
    var o = options()
    o.attachOn = .all
    o.attachScreenshot = true
    o.noScreenshotOn = ["Checkout", "/settings/*"]
    let cases: [(String?, Bool)] = [
      (nil, false), ("Checkout", false), ("checkout", true), ("Checkout2", true),
      ("/settings/profile", false), ("/settings/a/b", false), ("/settings/", false),
      ("/settings", true), ("Home", true),
    ]
    for (screen, shot) in cases {
      Self.now += 2000
      #expect(try run(o, screen: screen).count == (shot ? 1 : 0))
    }
    #expect(source.masks.count == 4)
  }
  @Test func veto() throws {
    Self.now += 2000
    var o = options()
    o.attachOn = .all
    o.attachScreenshot = true
    source.hidden = true
    #expect(try run(o).isEmpty)
    source.hidden = false
    o.beforeAttachment = { _ in false }
    #expect(try run(o).isEmpty)
    o.beforeAttachment = { _ in throw CancellationError() }
    #expect(try run(o).isEmpty)
    #expect(source.masks.isEmpty)
    o.beforeAttachment = { info in
      #expect(info.kind == .screenshot && info.lines.isEmpty)
      #expect(info.errorType == "Error" && info.screenName == "Home")
      #expect(info.handled && !info.fatal)
      return true
    }
    let item = try #require(run(o, screen: "Home").first)
    #expect(item["kind"] as? String == "screenshot")
    #expect(item["bytes"] as? Int == 42)
    let id = try #require(item["id"] as? String)
    #expect(
      id.range(
        of: "^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$",
        options: .regularExpression) != nil)
    #expect(source.masks == [true])
  }
  @Test func encoding() throws {
    var o = options()
    o.attachOn = .all
    o.attachScreenshot = true
    o.attachLogs = true
    o.beforeAttachment = { info in
      if info.kind == .log {
        #expect(info.lines == ["raw"])
        info.lines = ["edited line"]
      }
      return true
    }
    Self.now += 2000
    source.available = false
    let log = try #require(run(o).first)
    #expect(log["kind"] as? String == "log")
    #expect(log["bytes"] as? Int == gzip(Data("edited line".utf8))?.count)
    source.available = true
    o.mask = false
    o.attachLogs = false
    source.sizes = [409600, 204800]
    #expect(try run(o).first?["bytes"] as? Int == 204800)
    Self.now += 2000
    source.sizes = [409600, 358400]
    #expect(try run(o).isEmpty)
    Self.now += 2000
    source.sizes = [307200]
    #expect(try run(o).first?["bytes"] as? Int == 307200)
    #expect(source.steps == [0, 1, 0, 1, 0])
    #expect(source.masks == [true, false, false, false])
  }
  @Test func sharedWindow() throws {
    Self.now += 2000
    var o = options()
    o.attachOn = .all
    o.attachScreenshot = true
    o.beforeSend = { report in
      var report = report
      report["$trail"] = Array(
        repeating: ["message": String(repeating: "a", count: 900)], count: 100)
      return report
    }
    #expect(try run(o, count: 3).count == 1)
    Self.now += 1999
    #expect(try run(o).isEmpty)
    Self.now += 1
    #expect(try run(o).count == 1)
    #expect(source.masks.count == 2)
  }
  @Test func logLimits() throws {
    let long = String(repeating: "é", count: 3000)
    let lines = (0..<600).map(String.init) + [long]
    let data = try gunzip(#require(Attachments.logData(lines)))
    let result = try #require(String(data: data, encoding: .utf8)).components(separatedBy: "\n")
    #expect(result.count == 500 && result.first == "101")
    #expect(result.last == String(long.prefix(1024)))
    let full = try gunzip(
      #require(Attachments.logData(Array(repeating: long, count: 500) + ["last"])))
    #expect(full.count <= 262144 && full.suffix(4) == Data("last".utf8))
  }
  @MainActor @Test func backgroundCapture() throws {
    Self.now += 2000
    var o = options()
    o.attachOn = .all
    o.attachScreenshot = true
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    o.storageDirectory = dir
    let c = Duckpanel.initialize(projectKey: "key", options: o)
    defer { c.close() }
    let started = DispatchSemaphore(value: 0)
    let tracked = DispatchSemaphore(value: 0)
    let done = DispatchSemaphore(value: 0)
    source.onCapture = {
      started.signal()
      #expect(tracked.wait(timeout: .now() + 2) == .success)
    }
    DispatchQueue.global().async {
      c.captureError("background")
      done.signal()
    }
    #expect(started.wait(timeout: .now() + 2) == .success)
    c.track("main")
    tracked.signal()
    #expect(done.wait(timeout: .now() + 2) == .success)
  }
}
