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
    static var foreground: Notification.Name? {
      if #available(watchOS 9, *) { return WKApplication.willEnterForegroundNotification }
      return nil
    }
    static var background: Notification.Name? {
      if #available(watchOS 9, *) { return WKApplication.didEnterBackgroundNotification }
      return nil
    }
  #elseif canImport(UIKit)
    static let active: Notification.Name? = UIApplication.didBecomeActiveNotification
    static let resign: Notification.Name? = UIApplication.willResignActiveNotification
    static let foreground: Notification.Name? = UIApplication.willEnterForegroundNotification
    static let background: Notification.Name? = UIApplication.didEnterBackgroundNotification
  #else
    static let active: Notification.Name? = NSApplication.didBecomeActiveNotification
    static let resign: Notification.Name? = NSApplication.didResignActiveNotification
    static let foreground: Notification.Name? = NSApplication.didUnhideNotification
    static let background: Notification.Name? = nil
  #endif

  struct Launch: Sendable {
    let candidate: Bool
    let prewarmed: Bool
    let start: Double?
  }

  nonisolated static func processStart() -> Double? {
    var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    var info = kinfo_proc()
    var size = MemoryLayout.size(ofValue: info)
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size else {
      return nil
    }
    let time = info.kp_proc.p_starttime
    guard time.tv_sec > 0 else { return nil }
    return Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000
  }

  private static func coldCandidate() -> Bool {
    #if os(watchOS)
      if #available(watchOS 9, *), Bundle.main.bundleURL.pathExtension == "app" {
        return WKApplication.shared().applicationState == .inactive
      }
      return false
    #elseif canImport(UIKit)
      return Bundle.main.bundleURL.pathExtension == "app"
        && UIApplication.shared.applicationState == .inactive
    #else
      return NSApp?.isActive == false
    #endif
  }

  private static var recordedCold = false
  private var appEnabled = false
  private var cold: Double?
  private var warm: Double?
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
    factory: Factory?, launch: Launch? = nil
  ) {
    self.client = client
    self.center = center
    self.clock = clock
    self.factory = factory
    if let launch {
      if launch.candidate && !launch.prewarmed { cold = launch.start }
    } else if factory == nil, Self.coldCandidate(),
      ProcessInfo.processInfo.environment["ActivePrewarm"] != "1", let start = Self.processStart()
    {
      let age = Date().timeIntervalSince1970 - start
      if age >= 0 { cold = clock() - age * 1000 }
    }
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
    let screens = kinds.contains(.screenLoad)
    let starts = kinds.contains(.appStart)
    guard screens || starts, let active = initiallyActive ?? hostActive() else {
      close()
      return
    }
    guard enabled != screens || appEnabled != starts else { return }
    enabled = screens
    appEnabled = starts
    if !starts {
      cold = nil
      warm = nil
    }
    isActive = initiallyActive ?? (factory != nil && cold != nil ? false : active)
    if !screens || !isActive { pending = nil }
    if observers.isEmpty {
      for name in [Self.active, Self.resign, Self.background, Self.foreground].compactMap({ $0 }) {
        observers.append(
          center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            onMain { [weak self] in self?.transition(name) }
          })
      }
    }
    updateTicks()
  }

  private func transition(_ name: Notification.Name) {
    guard enabled == true || appEnabled else { return }
    if name == Self.foreground {
      guard appEnabled else { return }
      cold = nil
      warm = clock()
    } else {
      isActive = name == Self.active
      if !isActive { cancel() }
    }
    updateTicks()
  }

  func screen(_ start: Double) {
    if enabled == nil {
      pending = start
      return
    }
    guard enabled == true, isActive else { return }
    pending = start
    updateTicks()
  }

  private func updateTicks() {
    guard isActive, pending != nil || cold != nil || warm != nil else {
      source?.stop()
      source = nil
      return
    }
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
    guard source != nil else { return }
    let now = clock()
    if let cold, factory != nil || !Self.recordedCold {
      if factory == nil { Self.recordedCold = true }
      client?.recordAppStart(ms: now - cold, kind: "cold")
    }
    if let warm { client?.recordAppStart(ms: now - warm, kind: "warm") }
    if let pending { client?.recordScreenLoad(now - pending) }
    cancel()
  }

  private func cancel() {
    cold = nil
    warm = nil
    pending = nil
    source?.stop()
    source = nil
  }

  func close() {
    enabled = false
    appEnabled = false
    cancel()
    for observer in observers { center.removeObserver(observer) }
    observers.removeAll()
  }
}
