import Foundation

#if os(watchOS)
  import WatchKit
#elseif canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

func onMain(_ work: @escaping @MainActor @Sendable () -> Void) {
  if Thread.isMainThread {
    MainActor.assumeIsolated { work() }
  } else {
    DispatchQueue.main.async(execute: work)
  }
}

@MainActor protocol TickSource: AnyObject {
  func start(_ tick: @escaping () -> Void)
  func stop()
}

@MainActor final class NextTurn: TickSource {
  private var callback: (() -> Void)?
  func start(_ tick: @escaping () -> Void) {
    callback = tick
    DispatchQueue.main.async { [weak self] in self?.callback?() }
  }
  func stop() { callback = nil }
}

#if !os(watchOS)
  @available(macOS 14, *)
  @MainActor final class DisplayTicks: NSObject, TickSource {
    private var link: CADisplayLink?
    private var callback: (() -> Void)?
    private let fallback = NextTurn()
    private final class Proxy: NSObject {
      weak var owner: DisplayTicks?
      @MainActor @objc func tick() { owner?.callback?() }
    }
    func start(_ tick: @escaping () -> Void) {
      let target = Proxy()
      target.owner = self
      #if canImport(UIKit)
        link = CADisplayLink(target: target, selector: #selector(Proxy.tick))
      #else
        link = NSScreen.main?.displayLink(target: target, selector: #selector(Proxy.tick))
      #endif
      guard let link else {
        fallback.start(tick)
        return
      }
      callback = tick
      link.add(to: .main, forMode: .common)
    }
    func stop() {
      fallback.stop()
      link?.invalidate()
      link = nil
      callback = nil
    }
  }
#endif

@MainActor final class Measuring {
  typealias Factory = @MainActor @Sendable () -> TickSource
  #if os(watchOS)
    static var active: Notification.Name? {
      if #available(watchOS 9, *) { return WKApplication.didBecomeActiveNotification }
      return nil
    }
    static var resign: Notification.Name? {
      if #available(watchOS 9, *) { return WKApplication.willResignActiveNotification }
      return nil
    }
    static var background: Notification.Name? {
      if #available(watchOS 9, *) { return WKApplication.didEnterBackgroundNotification }
      return nil
    }
  #elseif canImport(UIKit)
    static let active: Notification.Name? = UIApplication.didBecomeActiveNotification
    static let resign: Notification.Name? = UIApplication.willResignActiveNotification
    static let background: Notification.Name? = UIApplication.didEnterBackgroundNotification
  #else
    static let active: Notification.Name? = NSApplication.didBecomeActiveNotification
    static let resign: Notification.Name? = NSApplication.didResignActiveNotification
    static let background: Notification.Name? = nil
  #endif

  private weak var client: DuckpanelClient?
  private let center: NotificationCenter
  private let clock: @Sendable () -> Double
  private let factory: Factory?
  private(set) var observers: [NSObjectProtocol] = []
  private(set) var source: TickSource?
  private var isActive = false
  private var enabled: Bool?
  private var pending: Double?

  init(
    client: DuckpanelClient, center: NotificationCenter, clock: @escaping @Sendable () -> Double,
    factory: Factory?
  ) {
    self.client = client
    self.center = center
    self.clock = clock
    self.factory = factory
  }

  private func hostActive() -> Bool? {
    if factory != nil { return true }
    #if os(watchOS)
      if #available(watchOS 9, *), Bundle.main.bundleURL.pathExtension == "app" {
        return WKApplication.shared().applicationState == .active
      }
      return nil
    #elseif canImport(UIKit)
      guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
      return UIApplication.shared.applicationState == .active
    #else
      return NSApp?.isActive ?? (Bundle.main.bundleURL.pathExtension == "app" ? false : nil)
    #endif
  }

  func update(_ kinds: Set<DuckpanelClient.PerformanceKind>, initiallyActive: Bool? = nil) {
    guard kinds.contains(.screenLoad), let active = initiallyActive ?? hostActive() else {
      close()
      return
    }
    guard enabled != true else { return }
    enabled = true
    isActive = active
    for name in [Self.active, Self.resign, Self.background].compactMap({ $0 }) {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
          onMain { [weak self] in
            guard let self, enabled == true else { return }
            isActive = name == Self.active
            if !isActive { cancel() }
          }
        })
    }
    if let pending {
      self.pending = nil
      screen(pending)
    }
  }

  func screen(_ start: Double) {
    if enabled == nil {
      pending = start
      return
    }
    guard enabled == true, isActive else { return }
    pending = start
    guard source == nil else { return }
    if let factory {
      source = factory()
    } else {
      #if !os(watchOS)
        if #available(macOS 14, *) { source = DisplayTicks() }
      #endif
      if source == nil { source = NextTurn() }
    }
    source?.start { [weak self] in self?.tick() }
  }

  private func tick() {
    guard let pending else { return }
    let duration = clock() - pending
    cancel()
    client?.recordScreenLoad(duration)
  }

  private func cancel() {
    pending = nil
    source?.stop()
    source = nil
  }

  func close() {
    enabled = false
    cancel()
    for observer in observers { center.removeObserver(observer) }
    observers.removeAll()
  }
}
