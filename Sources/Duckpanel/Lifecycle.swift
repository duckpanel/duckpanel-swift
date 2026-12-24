import Foundation

#if os(watchOS)
  import WatchKit
#elseif canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

final class Lifecycle: @unchecked Sendable {
  private let center: NotificationCenter
  private let tokens: [NSObjectProtocol]

  enum Event { case active, inactive, terminate }
  init(center: NotificationCenter, notify: @escaping @Sendable (Event) -> Void) {
    self.center = center
    let names: [(Notification.Name, Event)]
    #if os(watchOS)
      if #available(watchOS 9, *) {
        names = [(WKApplication.didEnterBackgroundNotification, .inactive)]
      } else {
        names = []
      }
    #elseif canImport(UIKit)
      names = [
        (UIApplication.didEnterBackgroundNotification, .inactive),
        (UIApplication.willTerminateNotification, .terminate),
        (UIApplication.willResignActiveNotification, .inactive),
        (UIApplication.didBecomeActiveNotification, .active),
      ]
    #elseif canImport(AppKit)
      names = [
        (NSApplication.didResignActiveNotification, .inactive),
        (NSApplication.willTerminateNotification, .terminate),
        (NSApplication.didBecomeActiveNotification, .active),
      ]
    #else
      names = []
    #endif
    tokens = names.map { name, event in
      center.addObserver(forName: name, object: nil, queue: nil) { _ in notify(event) }
    }
  }

  deinit {
    for token in tokens { center.removeObserver(token) }
  }

  static func send(_ client: DuckpanelClient) {
    #if canImport(UIKit) && !os(watchOS)
      if Thread.isMainThread {
        MainActor.assumeIsolated { BackgroundSend().start(client) }
      } else {
        Task { @MainActor in BackgroundSend().start(client) }
      }
    #elseif os(macOS)
      let activity = ProcessInfo.processInfo.beginActivity(
        options: .background, reason: "Flush events")
      Task {
        await client.flush()
        ProcessInfo.processInfo.endActivity(activity)
      }
    #else
      Task { await client.flush() }
    #endif
  }
}

#if canImport(UIKit) && !os(watchOS)
  @MainActor
  private final class BackgroundSend {
    private var id = UIBackgroundTaskIdentifier.invalid

    func start(_ client: DuckpanelClient) {
      id = UIApplication.shared.beginBackgroundTask { self.finish() }
      Task {
        await client.flush()
        finish()
      }
    }

    private func finish() {
      guard id != .invalid else { return }
      let task = id
      id = .invalid
      UIApplication.shared.endBackgroundTask(task)
    }
  }
#endif
