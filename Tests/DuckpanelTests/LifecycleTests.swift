#if os(macOS)
  import AppKit
  private let notifications = [
    NSApplication.didResignActiveNotification, NSApplication.willTerminateNotification,
  ]
#elseif canImport(UIKit) && !os(watchOS)
  import UIKit
  private let notifications = [UIApplication.didEnterBackgroundNotification]
#endif

#if os(macOS) || (canImport(UIKit) && !os(watchOS))
  import Testing

  @testable import Duckpanel

  @MainActor
  @Test(arguments: notifications)
  func lifecycleSaveAndFlush(_ name: Notification.Name) async throws {
    let server = try Server([503])
    defer { server.stop() }
    let center = NotificationCenter()
    var options = server.options
    options.notificationCenter = center
    let client = Duckpanel.initialize(projectKey: "a+b", options: options)
    let file = Outbox.file(directory: server.directory, key: "a+b")
    client.track("pending")
    await client.saved()
    try FileManager.default.removeItem(at: file)
    center.post(name: name, object: nil)
    let saved = try Outbox.load(file)
    #expect(saved.rows.count + saved.batches.count == 1)
    for _ in 0..<100 where server.requests.isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(server.requests.count == 1)
    client.close()
    try FileManager.default.removeItem(at: file)
    center.post(name: name, object: nil)
    await client.saved()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(server.requests.count == 1)
  }
#endif

#if os(macOS) || (canImport(UIKit) && !os(watchOS))
  @MainActor @Test func summaryBackground() async throws {
    let s = try Server()
    defer { s.stop() }
    var o = s.options
    o.notificationCenter = NotificationCenter()
    let c = Duckpanel.initialize(projectKey: "a+b", options: o)
    c.recordFrame(1)
    o.notificationCenter.post(name: notifications[0], object: nil)
    await c.flush()
    #expect(try s.events().first?["event"] as? String == "$frame_stats")
  }
#endif
