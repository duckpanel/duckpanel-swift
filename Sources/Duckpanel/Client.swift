import ExceptionHook
import Foundation

#if canImport(UIKit) && !os(watchOS)
  import UIKit
#endif

public struct DuckpanelOptions {
  package var rawEndpoint: Any?
  public var endpoint: URL? {
    get { (rawEndpoint as? String).flatMap { URL(string: $0) } }
    set { rawEndpoint = newValue?.absoluteString }
  }
  public var flushAt = 50
  public var flushInterval: TimeInterval = 10
  public var maxQueuedEvents = 10000
  public var storageDirectory: URL?
  /// Controls automatic hooks on platforms that provide them. Manual capture stays available.
  public var captureErrors = true
  package var exitRecordSource: ExitRecords.Source?
  /// Automatic performance measurements. Each kind is enabled by default.
  public struct Performance: Sendable {
    public var appStart: Bool
    public var screenLoad: Bool
    public var hangs: Bool
    public var frames: Bool
    public var network: Bool

    public init(
      appStart: Bool = true, screenLoad: Bool = true, hangs: Bool = true,
      frames: Bool = true, network: Bool = true
    ) {
      self.appStart = appStart
      self.screenLoad = screenLoad
      self.hangs = hangs
      self.frames = frames
      self.network = network
    }
  }
  /// Collect rage clicks independently of performance sampling. Defaults to true.
  public var frustration = true
  /// Selects which automatic performance measurements to collect.
  public var performance = Performance()
  /// Fraction of installs measuring screen loads, frames and network activity (0 to 1).
  /// The same random draw is reused across launches. Nonfinite rates default to 1.
  public var performanceSampleRate: Double = 1
  /// Minimum unresponsive time in milliseconds. Values below 250 are raised to 250.
  public var hangThresholdMs = 500
  public var hangErrorMs = 2000
  /// Receives the original URL, uppercase method and default name. Return nil to omit a request.
  /// Return only a safe label without credentials, query parameters or fragments.
  public var networkName: (@Sendable (_ url: String, _ method: String, _ name: String) -> String?)?
  public var appVersion: String?
  var bundle = Bundle.main
  var screenSize: @MainActor @Sendable () -> CGSize? = DeviceInfo.screenSize
  var isSimulator = DeviceInfo.isSimulator
  private var explicitEnvironment: String?
  public var environment: String {
    get { explicitEnvironment ?? (isSimulator ? "development" : "production") }
    set { explicitEnvironment = newValue }
  }
  public var release: String?
  public var debugID: String?
  public var updateID: String?
  public var beforeSend: (@Sendable ([String: Any]) -> [String: Any]?)?
  public var attachScreenshot = false
  public var attachLogs = false
  public var attachOn: AttachOn = .unhandled
  public var noScreenshotOn: [String] = []
  public var mask = true
  public var beforeAttachment: (@Sendable (inout AttachmentInfo) throws -> Bool)?
  #if os(watchOS)
    package var screenshotSource: (any ScreenshotSource)?
  #else
    package var screenshotSource: (any ScreenshotSource)? = Screenshot()
  #endif
  package var logSource: (@Sendable () -> [String])? = { readLog() }
  public var optOutByDefault = false
  var launch: Measuring.Launch?
  var watchdogPost: HangWatchdog.Post?
  var tickSource: Measuring.Factory?
  var notificationCenter = NotificationCenter.default
  package var monotonicClock: @Sendable () -> Double = {
    Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000
  }
  var clock: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
  public var ttl: Any?
  public var logger: @Sendable (String) -> Void = {
    FileHandle.standardError.write(Data(($0 + "\n").utf8))
  }
  package var requestTimeout: TimeInterval = 30
  public init(endpoint: URL? = nil) { self.endpoint = endpoint }
  public init(endpoint: String) { rawEndpoint = endpoint }
}

public enum Duckpanel {
  /// For apps that route by URL or deep link. Drops the query and fragment and replaces IDs with *.
  /// A route that is then empty is named /.
  public static func routeName(_ path: String) -> String {
    let id =
      #"^(?:[0-9]+|[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}|(?=.*\d)[0-9A-Fa-f]{12,}|(?=.*\d)[A-Za-z0-9_-]{16,})\z"#
    let route = path.unicodeScalars.prefix { $0 != "?" && $0 != "#" }
    if route.isEmpty { return "/" }
    return route.split(separator: "/", omittingEmptySubsequences: false)
      .map {
        let segment = String($0)
        return segment.range(of: id, options: .regularExpression) == nil ? segment : "*"
      }.joined(separator: "/")
  }

  package static func endpointName(_ url: String) -> String? {
    guard let parts = URLComponents(string: url), let scheme = parts.scheme?.lowercased(),
      scheme == "http" || scheme == "https", var name = parts.host?.lowercased(), !name.isEmpty
    else { return nil }
    if let port = parts.port, port != (scheme == "https" ? 443 : 80) {
      name += ":\(port)"
    }
    return name + routeName(parts.path.isEmpty ? "/" : parts.path)
  }

  public static let defaultEndpoint = "https://ingest.duckpanel.io"

  package static func resolveEndpoint(_ input: Any?, warn: (String) -> Void) -> String? {
    if input == nil || input is NSNull { return defaultEndpoint }
    if let text = input as? String {
      if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return defaultEndpoint }
      if let url = URL(string: text), let scheme = url.scheme?.lowercased(),
        scheme == "http" || scheme == "https", url.host?.isEmpty == false,
        url.query == nil, url.fragment == nil,
        text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
      {
        return text.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
      }
    }
    warn("duckpanel: invalid endpoint; expected an http(s) base URL without query or fragment")
    return nil
  }

  public static func initialize(projectKey: String, options: DuckpanelOptions = .init())
    -> DuckpanelClient
  {
    let client = DuckpanelClient(logger: options.logger)
    client.initialize(projectKey: projectKey, options: options)
    return client
  }
}

private func automaticProperties() -> [String: String] {
  #if os(macOS)
    let platform = "macos"
  #elseif os(watchOS)
    let platform = "watchos"
  #elseif os(tvOS)
    let platform = "tvos"
  #elseif os(visionOS)
    let platform = "visionos"
  #else
    let platform = "ios"
  #endif
  let version = ProcessInfo.processInfo.operatingSystemVersion
  let locale = Locale.preferredLanguages.first ?? Locale.current.identifier
  return [
    "$platform": platform, "$os": platform,
    "$os_version": "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
    "$locale": locale.components(separatedBy: "@")[0].replacingOccurrences(of: "_", with: "-"),
  ]
}

// All mutable state belongs to queue. Only immutable snapshots cross into it.
public final class DuckpanelClient: @unchecked Sendable {
  private let network = NetworkDelegate()
  public var networkDelegate: URLSessionTaskDelegate { network }
  private let queue = DispatchQueue(label: "duckpanel")
  private let queueKey = DispatchSpecificKey<Bool>()
  private var fatalWriter: FatalWriter?
  private struct CallKey: Hashable {
    let endpoint: String
    let method: String
  }
  private var frames: [String: [Int]] = [:]
  private var calls: [CallKey: (buckets: [Int], failed: Int)] = [:]
  private var summaryDeadline: Double?
  private var summaryTimer: DispatchSourceTimer?
  // Publish the clock before asynchronous initialization so callers can timestamp measurements.
  private let clockLock = NSLock()
  @MainActor private(set) var measuring: Measuring?
  private var measurementClock: (@Sendable () -> Double)?
  private var screenLoads: [Double] = []
  private var lastHang: Double?
  private var currentScreen: String? { didSet { publishCrashPlan() } }
  private var errors = ErrorReports()
  private var sessionMarked = false
  private var sessionID = UUID().uuidString {
    didSet {
      if sessionID != oldValue {
        frustrationCount = 0
        sessionMarked = false
        fatalWriter?.updateSession(sessionID)
        run?.session = sessionID
      }
    }
  }
  private var lastEvent: Int64?
  private var timers: [String: Double] = [:]
  private var automatic = automaticProperties()
  private var optedOut = false { didSet { publishCrashPlan() } }
  private var warn: @Sendable (String) -> Void
  private var warnedEmptyNetworkName = false
  private var settings: Settings?
  private var held = [UUID: Attachment]() { didSet { publishCrashPlan() } }
  var heldCount: Int { queue.sync { held.count } }
  private var upload: URLSessionDataTask?
  private var uploadRetry: DispatchWorkItem?
  private var attachmentGeneration = 0
  private var heldBytes: Int { held.values.reduce(0) { $0 + $1.data.count } }
  private func clearAttachments() {
    uploadRetry?.cancel()
    upload?.cancel()
    upload = nil
    attachmentGeneration &+= 1
    held.removeAll()
    if !closed, let settings { CrashCapture.clear(settings.file) }
  }
  private struct Settings: Sendable {
    let attachments: Attachments?
    let performance: DuckpanelOptions.Performance
    let base: String
    let networkName: (@Sendable (String, String, String) -> String?)?
    let hangThresholdMs: Int
    let hangErrorMs: Int
    var groupsFile: URL { file.deletingPathExtension().appendingPathExtension("groups") }
    var runFile: URL { file.deletingPathExtension().appendingPathExtension("run") }
    let bundle: Bundle
    let exitRecordSource: ExitRecords.Source?
    var hangFile: URL { file.deletingPathExtension().appendingPathExtension("hang") }
    let frustration: Bool
    let sampleRate: Double
    let captureErrors: Bool
    let metadata: [String: String]
    let beforeSend: (@Sendable (Report) -> Report?)?
    let ttl: TTL?
    let limit: Int
    let size: Int
    let interval: TimeInterval
    let file: URL
    let request: URLRequest
    let monotonicClock: @Sendable () -> Double
    let clock: @Sendable () -> Int64
  }
  private var session: URLSession?
  private var box = Outbox()
  private var sending = false
  private var run: ExitRecords.Run? {
    didSet {
      guard var run, let settings else { return }
      run.time = settings.clock()
      do { try JSONEncoder().encode(run).write(to: settings.runFile, options: .atomic) } catch {
        try? FileManager.default.removeItem(at: settings.runFile)
      }
    }
  }
  private func saveGroups() {
    guard let settings else { return }
    let file = settings.groupsFile
    if settings.captureErrors && !optedOut && !box.groups.isEmpty,
      let data = try? JSONEncoder().encode(box.groups),
      (try? data.write(to: file, options: .atomic)) != nil
    {
      return
    }
    try? FileManager.default.removeItem(at: file)
  }

  private func beginRun(_ initial: ExitRecords.Run) {
    saveGroups()
    #if !os(watchOS)
      var initial = initial
      initial.environment = settings?.metadata["$environment"]
      initial.release = settings?.metadata["$release"]
      initial.appVersion = automatic["$app_version"]
      initial.session = sessionID
      run = initial
      #if canImport(UIKit)
        onMain { [weak self] in
          let active = UIApplication.shared.applicationState == .active
          self?.queue.async { [weak self] in
            self?.run?.foreground = active
          }
        }
      #endif
    #endif
  }
  private func markEnded() {
    if DispatchQueue.getSpecific(key: queueKey) == nil {
      queue.sync { markEnded() }
      return
    }
    run?.ended = true
  }
  private var lifecycle: Lifecycle?
  private var closed = false
  private var timer: DispatchSourceTimer?
  private var snapshot: DispatchSourceTimer?
  private var storageWarned = false
  private var retry: DispatchWorkItem?
  private var waiters = [(Set<UUID>, CheckedContinuation<Void, Never>)]()

  public init(
    logger: @escaping @Sendable (String) -> Void = {
      FileHandle.standardError.write(Data(($0 + "\n").utf8))
    }
  ) {
    warn = logger
    queue.setSpecific(key: queueKey, value: true)
    network.client = self
  }

  public func initialize(projectKey key: String, options o: DuckpanelOptions = .init()) {
    guard let base = Duckpanel.resolveEndpoint(o.rawEndpoint, warn: o.logger),
      let url = URL(string: base + Wire.path(key: key))
    else { return }
    let appVersion =
      o.appVersion ?? o.bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let screenSize = o.screenSize
    let screen = Thread.isMainThread ? MainActor.assumeIsolated { screenSize() } : nil
    let needsScreen = !Thread.isMainThread
    let logger = o.logger
    let captureErrors = o.captureErrors
    #if !os(tvOS) && !os(watchOS)
      // The writer installs handlers on the client queue. Main may stay busy after launch.
      if captureErrors { DPPrepareMainStack() }
    #endif
    let defaultOut = o.optOutByDefault
    let timeout = o.requestTimeout
    var warnings = [String]()
    func clamp<T: Comparable>(_ value: T, _ range: ClosedRange<T>, _ name: String) -> T {
      if range.contains(value) { return value }
      warnings.append("duckpanel: clamped " + name)
      return value > range.upperBound ? range.upperBound : range.lowerBound
    }
    var post = URLRequest(url: url, timeoutInterval: timeout)
    post.httpMethod = "POST"
    post.setValue("application/json", forHTTPHeaderField: "Content-Type")
    post.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
    var metadata = ["$environment": o.environment]
    metadata["$release"] = o.release
    if o.release == nil, let appVersion, !appVersion.isEmpty,
      let build = o.bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
      !build.isEmpty
    {
      metadata["$release"] = "\(appVersion) (\(build))"
    }
    metadata["$debug_id"] = o.debugID
    metadata["$update_id"] = o.updateID
    let rate = o.performanceSampleRate
    if !rate.isFinite { warnings.append("duckpanel: invalid performanceSampleRate, using 1") }
    let threshold = clamp(o.hangThresholdMs, 250...Int.max, "hangThresholdMs")
    var errorMs = 0
    #if !os(watchOS)
      if o.hangErrorMs > 0 && captureErrors && o.performance.hangs {
        errorMs = clamp(o.hangErrorMs, threshold...Int.max, "hangErrorMs")
        if Thread.isMainThread { DPMainCapture() }
      }
    #endif
    let config = Settings(
      attachments: Attachments(o),
      performance: o.performance, base: base, networkName: o.networkName,
      hangThresholdMs: threshold, hangErrorMs: errorMs, bundle: o.bundle,
      exitRecordSource: o.exitRecordSource,
      frustration: o.frustration,
      sampleRate: rate.isFinite ? clamp(rate, 0...1, "performanceSampleRate") : 1,
      captureErrors: captureErrors, metadata: metadata, beforeSend: o.beforeSend,
      ttl: TTL.validate(o.ttl, now: o.clock()) { warnings.append($0) },
      limit: clamp(o.maxQueuedEvents, 100...100000, "maxQueuedEvents"),
      size: clamp(o.flushAt, 1...500, "flushAt"),
      interval: clamp(o.flushInterval, 1...600, "flushInterval"),
      file: Outbox.file(directory: o.storageDirectory, key: key), request: post,
      monotonicClock: o.monotonicClock, clock: o.clock)
    let lifecycle = Lifecycle(center: o.notificationCenter) { [weak self] event in
      self?.lifecycleEvent(event)
    }
    clockLock.lock()
    defer { clockLock.unlock() }
    if measurementClock == nil {
      measurementClock = config.monotonicClock
      let center = o.notificationCenter
      let factory = o.tickSource
      let watchdogPost = o.watchdogPost
      let launch = o.launch
      onMain { [weak self] in
        guard let self else { return }
        self.measuring = Measuring(
          client: self, center: center, clock: config.monotonicClock, factory: factory,
          launch: launch, watchdogPost: watchdogPost, errorMs: config.hangErrorMs)
        #if os(iOS)
          if config.frustration { self.measuring?.taps = TapObserver(client: self, center: center) }
        #endif
      }
    }
    queue.async { [self, warnings] in
      guard !self.closed, self.settings == nil else {
        self.warn("duckpanel: already initialized")
        return
      }
      self.automatic["$app_version"] = appVersion
      self.automatic["$device_model"] = DeviceInfo.model
      if needsScreen {
        DispatchQueue.main.async { [weak self] in
          let size = screenSize()
          self?.queue.async { [weak self] in self?.setScreen(size) }
        }
      } else {
        self.setScreen(screen)
      }
      self.warn = logger
      warnings.forEach(logger)
      self.lifecycle = lifecycle
      self.settings = config
      self.session = Transport.session(timeout: timeout)
      self.start(config, defaultOut: defaultOut)
    }
  }
  deinit {
    if let measuring { onMain { measuring.close() } }
    snapshot?.cancel()
    timer?.cancel()
    session?.invalidateAndCancel()
  }

  private func installWriter(_ config: Settings) {
    var metadata: Report = config.metadata
    metadata.merge(automatic) { _, new in new }
    metadata["$session_id"] = sessionID
    let capture = config.attachments.map { CrashCapture($0, file: config.file, key: queueKey) }
    fatalWriter = FatalWriter(config.file, metadata: metadata, capture: capture)
    publishCrashPlan()
  }

  private func publishCrashPlan() {
    fatalWriter?.capture?.publish(
      screen: currentScreen, count: held.count, bytes: heldBytes, generation: attachmentGeneration,
      enabled: !optedOut && !closed)
  }

  private func setScreen(_ size: CGSize?) {
    guard let size else { return }
    automatic["$screen"] = "\(Int(size.width))x\(Int(size.height))"
  }

  enum PerformanceKind { case appStart, screenLoad, hangs, frames, network }

  func measures(_ kind: PerformanceKind) -> Bool {
    if DispatchQueue.getSpecific(key: queueKey) == nil {
      return queue.sync { measures(kind) }
    }
    guard let settings, let sample = box.sample, !closed, !optedOut else { return false }
    let enabled = settings.performance
    let sampled = sample < settings.sampleRate
    switch kind {
    case .appStart: return enabled.appStart
    case .screenLoad: return enabled.screenLoad && sampled
    case .hangs: return enabled.hangs
    case .frames: return enabled.frames && sampled
    case .network: return enabled.network && sampled
    }
  }

  private func duration(_ ms: Double, _ kind: PerformanceKind) -> Double? {
    guard measures(kind) else { return nil }
    let value = ms.rounded()
    guard value.isFinite, value >= 0 else {
      warn("duckpanel: invalid performance duration")
      return nil
    }
    return value
  }

  package func recordAppStart(ms: Double, kind: String) {
    queue.async { [self] in
      guard let value = duration(ms, .appStart), value <= 60000 else { return }
      guard kind == "cold" || kind == "warm" else {
        warn("duckpanel: invalid app start kind")
        return
      }
      performance("$app_start", ["$duration_ms": Int(value), "$start_kind": kind])
    }
  }

  package func recordScreenLoad(_ ms: Double) {
    guard let now = clockLock.withLock({ measurementClock })?() else { return }
    queue.async { [self] in
      guard let value = duration(ms, .screenLoad), value <= 60000, let currentScreen else { return }
      screenLoads.removeAll { now - $0 >= 60000 }
      guard screenLoads.count < 60 else { return }
      screenLoads.append(now)
      performance("$screen_load", ["$duration_ms": Int(value), "$screen_name": currentScreen])
    }
  }

  private var heldHang: Report?

  package func sampleMainHang() {
    #if !os(watchOS)
      var addresses = [UInt](repeating: 0, count: 100)
      let count = DPSampleMain(&addresses, 100)
      if count > 0 { holdHang(Array(addresses.prefix(Int(count)))) }
    #endif
  }

  func holdHang(_ addresses: [UInt]) {
    queue.async { [self] in
      guard let settings, settings.hangErrorMs > 0, measures(.hangs) else { return }
      DPImagesStart()
      let stack = NativeStack.report(addresses: addresses)
      guard !stack.frames.isEmpty else { return }
      var report: Report = settings.metadata
      report.merge(automatic) { _, new in new }
      report["$session_id"] = sessionID
      report["$screen_name"] = currentScreen
      report["$trail"] = errors.trail
      report["$error_type"] = "Hang"
      report["$mechanism"] = "hang"
      report["$handled"] = false
      report["$fatal"] = true
      report["$frames"] = stack.frames
      report["$modules"] = stack.modules
      heldHang = report
      report["time"] = settings.clock()
      try? JSONSerialization.data(withJSONObject: report).write(
        to: settings.hangFile, options: .atomic)
    }
  }

  func cancelHang() {
    queue.async { [self] in clearHang() }
  }

  private func clearHang() {
    guard heldHang != nil, let settings else { return }
    heldHang = nil
    try? FileManager.default.removeItem(at: settings.hangFile)
  }

  package func recordHang(_ ms: Double) {
    guard let now = clockLock.withLock({ measurementClock })?() else { return }
    queue.async { [self] in
      let report = heldHang
      clearHang()
      guard let value = duration(ms, .hangs), let settings,
        value >= Double(settings.hangThresholdMs)
      else { return }
      defer {
        if var hang = report, ms >= Double(settings.hangErrorMs) {
          hang["$fatal"] = false
          _ = submit(hang, settings: settings)
        }
      }
      if let lastHang, now - lastHang < 10000 { return }
      lastHang = now
      var fields: Report = ["$duration_ms": value]
      fields["$screen_name"] = currentScreen
      performance("$hang", fields)
    }
  }

  package func recordFrame(_ ms: Double) {
    queue.async { [self] in
      guard let duration = summaryValue(ms, .frames) else { return }
      var scene = currentScreen ?? "unknown"
      if frames.count >= 10 && frames[scene] == nil { scene = "other" }
      frames[scene, default: Array(repeating: 0, count: 16)][
        Histogram.bucket(Histogram.frame, duration)] += 1
    }
  }

  package func recordRequest(url: String, method: String, ms: Double, status: Int?) {
    queue.async { [self] in
      guard measures(.network), let settings else { return }
      let base = settings.base
      guard url != base, !url.hasPrefix(base + "/"), !url.hasPrefix(base + "?"),
        !url.hasPrefix(base + "#"), var name = Duckpanel.endpointName(url)
      else { return }
      let method = method.uppercased()
      if let rename = settings.networkName {
        guard let custom = rename(url, method, name) else { return }
        if !custom.isEmpty {
          name = custom
        } else if !warnedEmptyNetworkName {
          warnedEmptyNetworkName = true
          warn("duckpanel: networkName returned an empty string, using the default name")
        }
      }
      addCall(endpoint: name, method: method, ms: ms, status: status)
    }
  }

  func recordCall(endpoint: String, method: String, ms: Double, status: Int?) {
    queue.async { [self] in
      addCall(endpoint: endpoint, method: method.uppercased(), ms: ms, status: status)
    }
  }

  private func addCall(endpoint: String, method: String, ms: Double, status: Int?) {
    guard let duration = summaryValue(ms, .network) else { return }
    var key = CallKey(endpoint: endpoint, method: method)
    if calls.count >= 50 && calls[key] == nil {
      key = CallKey(endpoint: "other", method: "OTHER")
    }
    let index = Histogram.bucket(Histogram.call, duration)
    calls[key, default: (Array(repeating: 0, count: 16), 0)].buckets[index] += 1
    if status.map({ (500..<600).contains($0) }) ?? true { calls[key]?.failed += 1 }
  }

  private func summaryValue(_ ms: Double, _ kind: PerformanceKind) -> Double? {
    guard let duration = duration(ms, kind), let settings else { return nil }
    let now = settings.monotonicClock()
    if let summaryDeadline, now >= summaryDeadline { endWindow() }
    if summaryDeadline == nil {
      summaryDeadline = now + 60000
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.setEventHandler { [weak self] in self?.checkDue() }
      timer.schedule(deadline: .now() + 60)
      summaryTimer = timer
      timer.activate()
    }
    return duration
  }

  private var clicks = Frustration()
  private var clickTimer: DispatchSourceTimer?
  private var frustrationCount = 0
  private var recentTargets: [String: Double] = [:]

  private func clearClicks() {
    clicks = Frustration()
    clickTimer?.cancel()
    clickTimer = nil
  }

  package func recordClick(x: Double, y: Double, viewport: CGSize, target: String?) {
    guard let target else { return }
    queue.async { [self] in
      guard ready, !optedOut, let settings, settings.frustration else { return }
      clicks.click(x: x, y: y, viewport: viewport, target: target, now: settings.monotonicClock())
      checkClicks(settings)
    }
  }

  private func checkClicks(_ settings: Settings) {
    let now = settings.monotonicClock()
    for burst in clicks.due(now) {
      recentTargets = recentTargets.filter { now - $0.value < 5000 }
      let expired = lastEvent.map { settings.clock() - $0 > 1_800_000 } == true
      guard frustrationCount < 10 || expired, recentTargets[burst.target] == nil else { continue }
      var fields: Report = [
        "$kind": "rage_click", "$target": burst.target, "$count": burst.count,
        "$x": burst.x, "$y": burst.y,
      ]
      fields["$screen_name"] = currentScreen
      performance("$frustration", fields)
      frustrationCount += 1
      recentTargets[burst.target] = now
    }
    guard let deadline = clicks.deadline else {
      clearClicks()
      return
    }
    if clickTimer == nil {
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.setEventHandler { [weak self] in self?.checkDue() }
      clickTimer = timer
      timer.activate()
    }
    clickTimer?.schedule(deadline: .now() + (deadline - now) / 1000)
  }

  package func checkDue() {
    if DispatchQueue.getSpecific(key: queueKey) == nil {
      queue.sync { checkDue() }
      return
    }
    guard let settings else { return }
    if clicks.deadline != nil { checkClicks(settings) }
    guard let summaryDeadline else { return }
    let remaining = summaryDeadline - settings.monotonicClock()
    if remaining > 0 {
      summaryTimer?.schedule(deadline: .now() + remaining / 1000)
    } else {
      endWindow()
    }
  }

  private func endWindow() {
    summaryTimer?.cancel()
    summaryTimer = nil
    summaryDeadline = nil
    let scenes = frames
    let endpoints = calls
    frames.removeAll()
    calls.removeAll()
    guard !optedOut else { return }
    for (scene, buckets) in scenes {
      performance("$frame_stats", ["$scene": scene, "$buckets": buckets])
    }
    for (key, stats) in endpoints {
      performance(
        "$network_stats",
        [
          "$endpoint": key.endpoint, "$method": key.method,
          "$buckets": stats.buckets, "$failed": stats.failed,
        ])
    }
  }

  private func lifecycleEvent(_ event: Lifecycle.Event) {
    if DispatchQueue.getSpecific(key: queueKey) == nil {
      queue.sync { lifecycleEvent(event) }
      return
    }
    guard lifecycle != nil else { return }
    if event == .terminate { run?.ended = true } else { run?.foreground = event == .active }
    if event == .active { return }
    endWindow()
    save()
    Lifecycle.send(self)
  }

  public func close() {
    if DispatchQueue.getSpecific(key: queueKey) == nil {
      queue.sync { close() }
      if Thread.isMainThread { MainActor.assumeIsolated { measuring?.close() } }
      return
    }
    guard !closed else { return }
    run?.ended = true
    run = nil
    closed = true
    clearClicks()
    clearHang()
    clearAttachments()
    DispatchQueue.main.async { [weak self] in self?.measuring?.close() }
    endWindow()
    fatalWriter = nil
    lifecycle = nil
    snapshot?.cancel()
    timer?.cancel()
    retry?.cancel()
    save()
    settings = nil
    session?.invalidateAndCancel()
    session = nil
    for (_, waiter) in waiters { waiter.resume() }
    waiters.removeAll()
  }

  private func start(_ config: Settings, defaultOut: Bool) {
    let file = config.file
    let interval = config.interval
    let size = config.size
    let limit = config.limit
    do {
      box = try Outbox.load(file)
      try box.replay(file, warn: warn)
    } catch {
      warn("duckpanel: could not read storage, starting empty")
    }
    if !Self.reservedProperties.isDisjoint(with: box.properties.keys) {
      box.properties = box.properties.filter { !Self.reservedProperties.contains($0.key) }
      warn("duckpanel: dropped reserved properties")
    }
    if box.sample == nil { box.sample = Double.random(in: 0..<1) }
    optedOut = box.choice ?? defaultOut
    updateMeasuring()
    if optedOut { discard() }
    #if !os(watchOS)
      if config.captureErrors { atexit_b { [weak self] in self?.markEnded() } }
    #endif
    if config.captureErrors && !optedOut {
      let initial = ExitRecords.Run.start(config.bundle)
      let previous = (try? Data(contentsOf: config.runFile)).flatMap {
        try? JSONDecoder().decode(ExitRecords.Run.self, from: $0)
      }
      func recover(_ report: Report) {
        var report = report
        report["$groups"] = nil
        if let data = try? Data(contentsOf: config.groupsFile),
          let groups = try? JSONDecoder().decode([String: String].self, from: data),
          !groups.isEmpty, validGroups(groups)
        {
          report["$groups"] = groups
        }
        let time = report.removeValue(forKey: "time") as? Int64 ?? previous?.time
        _ = submit(report, settings: config, recovered: true, time: time)
      }
      if let report = FatalWriter.recover(file)
        ?? ExitRecords.recover(
          previous, current: initial, platform: automatic["$platform"] ?? "",
          hang: config.hangFile, source: config.exitRecordSource, metadata: config.metadata)
      {
        recover(report)
      } else if config.hangErrorMs > 0, let data = try? Data(contentsOf: config.hangFile),
        let hang = try? JSONSerialization.jsonObject(with: data) as? Report
      {
        recover(hang)
      }
      CrashCapture.clear(file)
      beginRun(initial)
      installWriter(config)
    } else {
      CrashCapture.clear(file)
      saveGroups()
      try? FileManager.default.removeItem(at: config.runFile)
      try? FileManager.default.removeItem(at: FatalWriter.path(file))
    }
    try? FileManager.default.removeItem(at: config.hangFile)
    box.trim(to: limit)
    sweepAttachments()
    if !box.rows.isEmpty { box.build(size: size) }
    save()
    let snapshot = DispatchSource.makeTimerSource(queue: queue)
    snapshot.setEventHandler { [weak self] in self?.save() }
    snapshot.resume()
    self.snapshot = snapshot
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + interval, repeating: interval)
    timer.setEventHandler { [weak self] in self?.buildPending() }
    timer.resume()
    self.timer = timer
    pump()
  }

  private var ready: Bool {
    if settings != nil { return true }
    warn("duckpanel: call initialize first")
    return false
  }

  public var distinctID: String {
    get async {
      await withCheckedContinuation { continuation in
        queue.async {
          continuation.resume(returning: self.ready ? self.box.distinctID : "")
        }
      }
    }
  }
  public var hasOptedOut: Bool {
    get async {
      await withCheckedContinuation { continuation in
        queue.async {
          continuation.resume(returning: self.ready && self.optedOut)
        }
      }
    }
  }

  public func reset() {
    queue.async {
      guard self.ready else { return }
      self.clearAttachments()
      self.clearClicks()
      self.recentTargets.removeAll()
      self.box.anonymous = UUID().uuidString
      self.box.user = nil
      self.box.properties = [:]
      self.box.groups = [:]
      self.saveGroups()
      self.sessionID = UUID().uuidString
      self.errors.clear()
      self.clearHang()
      self.fatalWriter?.clear()
      self.lastEvent = nil
      self.save()
    }
  }
  private func discard() {
    box.rows.removeAll()
    box.batches.removeAll()
    box.dropped = 0
    retry?.cancel()
  }
  public func optOut() { setConsent(true) }
  public func optIn() { setConsent(false) }
  private func setConsent(_ out: Bool) {
    queue.async {
      guard self.ready else { return }
      self.errors.clear()
      self.clearHang()
      self.fatalWriter?.clear()
      self.box.choice = out
      self.optedOut = out
      self.updateMeasuring()
      if out {
        self.clearClicks()
        self.clearAttachments()
        self.endWindow()
        self.timers.removeAll()
        self.discard()
        self.fatalWriter = nil
        if let settings = self.settings {
          self.run = nil
          self.saveGroups()
          try? FileManager.default.removeItem(at: settings.runFile)
          try? FileManager.default.removeItem(at: FatalWriter.path(settings.file))
        }
      } else if let settings = self.settings, settings.captureErrors, self.fatalWriter == nil {
        self.beginRun(.start(settings.bundle))
        self.installWriter(settings)
      }
      self.save()
      self.pump()
    }
  }
  public func identify(_ id: String) {
    queue.async {
      guard self.ready, !self.optedOut else { return }
      guard !id.isEmpty else {
        self.warn("duckpanel: empty user id")
        return
      }
      guard id != self.box.distinctID else { return }
      self.box.user = id
      self.save()
      self.record("$identify", ["$anon_distinct_id": self.box.anonymous])
    }
  }
  public func setUserProperties(_ properties: [String: Any]) {
    track("$set", properties: ["$set": properties])
  }
  public func setOnce(_ properties: [String: Any]) {
    track("$set_once", properties: ["$set_once": properties])
  }
  public func increment(_ key: String, by amount: Double = 1) {
    track("$add", properties: ["$add": [key: amount]])
  }
  /// Remembers an account for this type and sends any supplied account properties.
  /// Pass a nil ID to forget the account.
  public func group(_ type: String, id: String?, properties: [String: Any]? = nil) {
    group(type, id: id, rawProperties: properties)
  }

  package func group(_ type: String, id: String?, rawProperties: Any?) {
    let supplied = rawProperties != nil
    let data = (rawProperties as? Report).flatMap {
      JSONSerialization.isValidJSONObject($0)
        ? try? JSONSerialization.data(withJSONObject: $0) : nil
    }
    queue.async {
      guard self.ready, !self.optedOut else { return }
      var groups = self.box.groups
      groups[type] = id
      guard validGroupType(type), validGroups(groups) else {
        self.warn("duckpanel: invalid group type, id or number of groups")
        return
      }
      var update: Report?
      if supplied {
        guard let data, let props = try? JSONSerialization.jsonObject(with: data) as? Report,
          validationError(name: "$group_set", props: props, errorCapture: false) == nil,
          validationError(name: "$group_set", props: ["$set": props], errorCapture: false) == nil
        else {
          self.warn("duckpanel: invalid group properties")
          return
        }
        if let id { update = ["$group_type": type, "$group_id": id, "$set": props] }
      }
      let previous = self.box.groups
      self.box.groups = groups
      if let update, !self.record("$group_set", update) {
        self.box.groups = previous
        return
      }
      self.saveGroups()
      self.save()
    }
  }

  public func register(_ properties: [String: Any]) { submit(nil, properties, nil, nil) }
  private func updateMeasuring() {
    let kinds = Set(
      [PerformanceKind.appStart, .screenLoad, .frames, .hangs].filter { measures($0) })
    DispatchQueue.main.async { [weak self] in self?.measuring?.update(kinds) }
  }

  /// Sets the current screen. Names are sent as given, so keep IDs out of them.
  public func screen(_ name: String) {
    let start = name.isEmpty ? nil : clockLock.withLock { measurementClock }?()
    queue.async { [self] in
      guard ready, let settings else { return }
      guard !name.isEmpty else {
        warn("duckpanel: empty screen name")
        return
      }
      let screen = String(name.unicodeScalars.prefix(200))
      if screen.utf8.count < name.utf8.count {
        warn("duckpanel: screen name truncated to 200 Unicode scalars")
      }
      currentScreen = screen
      // Opted out keeps the screen for later reports but measures and records nothing.
      if optedOut { return }
      run?.screen = screen
      if let start { DispatchQueue.main.async { [weak self] in self?.measuring?.screen(start) } }
      errors.track(screen, kind: "screen", props: [:], time: settings.clock())
      if let crumb = errors.trail.last { fatalWriter?.append(crumb) }
    }
  }

  /// For apps that route by URL or deep link. Replaces IDs with * and drops the query and fragment.
  public func screen(path: String) {
    screen(Duckpanel.routeName(path))
  }

  /// Starts a named timer, restarting it if already running. Up to 100 timers can run at once.
  public func time(_ name: String) {
    queue.async { [self] in
      guard ready, !optedOut, let settings else { return }
      guard (1...255).contains(name.unicodeScalars.count) else {
        warn("duckpanel: timer name must contain 1 to 255 Unicode scalars")
        return
      }
      if timers[name] != nil {
        warn("duckpanel: restarting running timer")
      } else if timers.count >= 100 {
        warn("duckpanel: already running 100 timers")
        return
      }
      timers[name] = settings.monotonicClock()
    }
  }

  /// Stops a timer and records its elapsed milliseconds. Property keys starting with $ are reserved.
  public func timeEnd(_ name: String, properties: [String: Any] = [:]) {
    let data =
      JSONSerialization.isValidJSONObject(properties)
      ? try? JSONSerialization.data(withJSONObject: properties) : nil
    queue.async { [self] in
      guard ready, !optedOut, let settings else { return }
      guard let start = timers.removeValue(forKey: name) else {
        warn("duckpanel: timer is not running")
        return
      }
      let duration = (settings.monotonicClock() - start).rounded()
      guard (0...86_400_000).contains(duration) else {
        warn("duckpanel: timing outside the 24-hour range")
        return
      }
      guard let data, let props = try? JSONSerialization.jsonObject(with: data) as? Report,
        !props.keys.contains(where: { $0.hasPrefix("$") })
      else {
        warn("duckpanel: invalid timing properties")
        return
      }
      performance("$timing", ["$name": name, "$duration_ms": Int(duration)], properties: props)
    }
  }

  private func performance(_ name: String, _ fields: Report, properties: Report = [:]) {
    var props: Report = [:]
    for key in ["$platform", "$os", "$os_version", "$app_version", "$device_model"] {
      props[key] = automatic[key]
    }
    if name == "$timing" { props.merge(properties) { _, new in new } }
    props.merge(fields) { _, new in new }
    record(name, props, performance: true)
  }

  public func track(_ name: String, properties: [String: Any] = [:], ttl: Any? = nil) {
    submit(name, properties, ttl, nil)
  }
  func track(_ name: String, at time: Int64, ttl: Any? = nil) { submit(name, [:], ttl, time) }

  private static let reservedNames: Set<String> = [
    "$error", "$timing", "$app_start", "$screen_load", "$web_vitals", "$hang", "$frame_stats",
    "$network_stats", "$group_set", "$frustration",
  ]

  private static let reservedProperties: Set<String> = [
    "$session_start", "$groups", "$referrer_host", "$utm_source", "$utm_medium", "$utm_campaign",
    "$utm_term", "$utm_content",
  ]

  private func submit(_ name: String?, _ properties: [String: Any], _ ttl: Any?, _ time: Int64?) {
    let filtered = properties.filter { !Self.reservedProperties.contains($0.key) }
    let dropped = filtered.count != properties.count
    let data =
      JSONSerialization.isValidJSONObject(filtered)
      ? try? JSONSerialization.data(withJSONObject: filtered) : nil
    let parts = TTL(parts: ttl)
    let supplied = ttl != nil
    let enqueue: @Sendable () -> Void = {
      guard self.ready, !self.optedOut else { return }
      if dropped { self.warn("duckpanel: dropped reserved properties") }
      guard let data, let props = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else {
        self.warn("duckpanel: properties cannot be encoded as JSON")
        return
      }
      guard let name else {
        self.box.properties.merge(props) { _, new in new }
        self.save()
        return
      }
      if Self.reservedNames.contains(name) {
        let purpose =
          name == "$error"
          ? "error capture" : name == "$group_set" ? "group updates" : "performance measurement"
        self.warn("duckpanel: \(name) is reserved for \(purpose)")
        return
      }
      self.record(name, props, time: time, parts: parts, supplied: supplied)
    }
    // A logger can call back into the client while the queue is already busy.
    if DispatchQueue.getSpecific(key: queueKey) != nil {
      queue.async(execute: enqueue)
    } else {
      queue.sync(execute: enqueue)
    }
  }

  /// The frame identifies the capture site. Swift errors do not retain a throw stack.
  public func captureError(
    _ error: any Error, context: [String: Any]? = nil,
    function: String = #function, file: String = #fileID, line: Int = #line, column: Int = #column
  ) {
    var frame: Report = ["function": function, "file": file, "line": line, "in_app": true]
    if column >= 1 { frame["column"] = column - 1 }
    capture(
      type: String(describing: type(of: error)), message: String(describing: error),
      context: context, frames: [frame])
  }

  public func captureError(_ message: String, context: [String: Any]? = nil) {
    capture(type: "Error", message: message, context: context, frames: [])
  }

  private func capture(type: String, message: String, context: Report?, frames: [Report]) {
    // A logger or hook may itself try to report an error on this queue.
    guard DispatchQueue.getSpecific(key: queueKey) == nil else { return }
    let work = queue.sync { () -> (() -> Void)? in
      guard ready, !optedOut, let settings else { return nil }
      var report: Report = settings.metadata
      report["$error_type"] = type
      report["$error_message"] = message
      report["$mechanism"] = "exception"
      report["$handled"] = true
      report["$fatal"] = false
      report["$frames"] = frames
      report["$screen_name"] = currentScreen
      report["$trail"] = errors.trail
      report["$context"] = context
      return submit(report, settings: settings, handledCapture: true)
    }
    work?()
  }

  /// A recovered report describes an earlier run: it keeps only the identity that run saved.
  private func submit(
    _ input: Report, settings: Settings, handledCapture: Bool = false, recovered: Bool = false,
    time savedTime: Int64? = nil
  ) -> (() -> Void)? {
    var report = input
    report["$repeats"] = 0
    ErrorReports.normalize(&report)
    if let hook = settings.beforeSend {
      guard let edited = hook(report) else { return nil }
      report = edited
      ErrorReports.normalize(&report)
    }
    guard JSONSerialization.isValidJSONObject(report),
      let data = try? JSONSerialization.data(withJSONObject: report),
      var snapshot = try? JSONSerialization.jsonObject(with: data) as? Report
    else {
      warn("duckpanel: invalid error report")
      return nil
    }
    let now = settings.clock()
    let time = savedTime ?? now
    guard let repeats = errors.limiter.admit(snapshot, at: now) else { return nil }
    snapshot["$repeats"] = repeats
    snapshot["$attachments"] = nil
    guard !closed, let sources = settings.attachments, sources.eligible(snapshot),
      Attachments.hasRoom(count: held.count, bytes: heldBytes)
    else {
      record("$error", snapshot, time: time, errorCapture: true, recovered: recovered)
      return nil
    }
    if !handledCapture {
      let items = CrashCapture.load(
        settings.file, sources: sources, screen: input["$screen_name"] as? String, now: now)
      let accepted = Attachments.accepted(items, count: held.count, bytes: heldBytes)
      if !accepted.isEmpty { snapshot["$attachments"] = accepted.map(\.descriptor) }
      record(
        "$error", snapshot, time: time, errorCapture: true, recovered: recovered,
        attachments: accepted)
      return nil
    }
    let generation = attachmentGeneration
    let count = held.count
    let bytes = heldBytes
    return { [self] in
      let items = sources.collect(snapshot, count: count, bytes: bytes)
      queue.sync {
        let accepted =
          generation == attachmentGeneration
          ? Attachments.accepted(items, count: held.count, bytes: heldBytes) : []
        if !accepted.isEmpty { snapshot["$attachments"] = accepted.map(\.descriptor) }
        record("$error", snapshot, time: time, errorCapture: true, attachments: accepted)
      }
    }
  }

  @discardableResult
  private func record(
    _ name: String, _ properties: [String: Any], time: Int64? = nil, parts: TTL? = nil,
    supplied: Bool = false, errorCapture: Bool = false, performance: Bool = false,
    recovered: Bool = false, attachments: [Attachment] = []
  ) -> Bool {
    guard let settings, !optedOut else { return false }
    let time = time ?? settings.clock()
    var days = settings.ttl?.eventDays(at: time)
    if supplied && !name.hasPrefix("$") {
      if let own = parts?.days(at: time), (1...3650).contains(own) {
        days = min(days ?? own, own)
      } else {
        warn(TTL.warning)
      }
    }
    let session = lastEvent.map { time - $0 > 1_800_000 } == true ? UUID().uuidString : sessionID
    let summary = name == "$frame_stats" || name == "$network_stats"
    var props: Report = errorCapture || performance ? [:] : box.properties
    if !performance {
      for (key, value) in automatic { props[key] = value }
    }
    if !errorCapture && !recovered {
      if !performance, let currentScreen { props["$screen_name"] = currentScreen }
      for key in ["$release", "$update_id"] {
        if let value = settings.metadata[key] { props[key] = value }
      }
      if let environment = settings.metadata["$environment"], environment != "production" {
        props["$environment"] = environment
      }
    }
    if recovered {
      props["$app_version"] = nil
    } else if !summary {
      props["$session_id"] = session
      if !sessionMarked || session != sessionID { props["$session_start"] = true }
    }
    props.merge(properties) { _, new in new }
    if !performance && !recovered && !box.groups.isEmpty { props["$groups"] = box.groups }
    if errorCapture {
      guard let fitted = ErrorReports.budget(props, registered: box.properties) else {
        warn("duckpanel: error report exceeds 64 KiB")
        return false
      }
      props = fitted
    }
    guard
      let row = WireEvent(
        name: name, time: time, distinctID: box.distinctID, props: props, ttlDays: days,
        errorCapture: errorCapture, warn: warn)
    else { return false }
    if !errorCapture && !performance {
      errors.track(name, props: properties, time: time)
      if let crumb = errors.trail.last { fatalWriter?.append(crumb) }
    }
    if !summary && !recovered {
      lastEvent = time
      sessionID = session
      sessionMarked = true
    }
    for item in attachments { held[item.id] = item }
    box.rows.append(row)
    box.trim(to: settings.limit)
    sweepAttachments()
    do {
      try box.appendJournal(row, to: settings.file)
      #if DEBUG || BURST_BENCHMARK
        counts.appends += 1
      #endif
    } catch { storageWarning() }
    if closed { return true }
    if box.rows.count >= settings.size {
      buildPending()
    } else if errorCapture || name == "$identify" {
      save()
    } else {
      snapshot?.schedule(deadline: .now() + .milliseconds(100))
    }
    return true
  }

  // Acknowledge durable storage without waiting for HTTP.
  package func saved() async {
    await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
  }

  public func flush() async {
    await withCheckedContinuation { continuation in
      queue.async {
        guard self.ready else {
          continuation.resume()
          return
        }
        if self.box.rows.isEmpty { self.save() }
        guard !self.optedOut else {
          continuation.resume()
          return
        }
        self.buildPending()
        let ids = Set(self.box.batches.filter { $0.due <= .now() }.map(\.id))
        if ids.isEmpty { continuation.resume() } else { self.waiters.append((ids, continuation)) }
        self.pump()
      }
    }
  }

  #if DEBUG || BURST_BENCHMARK
    private var counts = (calls: 0, writes: 0, appends: 0)
    var saveCounts: (calls: Int, writes: Int, appends: Int) { queue.sync { counts } }
  #endif

  private func storageWarning() {
    guard !storageWarned else { return }
    storageWarned = true
    warn("duckpanel: could not save queued events")
  }

  private func save() {
    snapshot?.schedule(deadline: .distantFuture)
    guard let file = settings?.file else { return }
    do {
      #if DEBUG || BURST_BENCHMARK
        counts.calls += 1
      #endif
      try box.save(file)
      #if DEBUG || BURST_BENCHMARK
        counts.writes += 1
      #endif
    } catch { storageWarning() }
  }

  private func buildPending() {
    guard let size = settings?.size, !optedOut, !box.rows.isEmpty else { return }
    box.build(size: size)
    save()
    pump()
  }

  private func sweepAttachments() {
    guard !held.isEmpty else { return }
    let pending = Set(box.rows.flatMap(\.attachmentIDs) + box.batches.flatMap(\.attachments))
    held = held.filter { $0.value.token != nil || pending.contains($0.key) }
  }

  private func shouldRetry(_ status: Int?) -> Bool {
    guard let status else { return true }
    return status == 429 || (500...599).contains(status)
  }

  private func retryDelay(_ attempts: Int) -> Double {
    Double(min(300, 1 << attempts)) * Double.random(in: 0.8...1.2)
  }

  private func pumpUploads() {
    guard upload == nil, !optedOut, let settings, let session, !held.isEmpty else { return }
    uploadRetry?.cancel()
    let now = settings.clock()
    held = held.filter { $0.value.token == nil || now - $0.value.capturedAt < 86_400_000 }
    guard let item = held.values.filter({ $0.token != nil }).min(by: { $0.due < $1.due }),
      let token = item.token
    else { return }
    if item.due > .now() {
      let work = DispatchWorkItem { [weak self] in self?.pumpUploads() }
      uploadRetry = work
      queue.asyncAfter(deadline: item.due, execute: work)
      return
    }
    let id = item.id
    guard
      let url = settings.request.url?.deletingLastPathComponent().appendingPathComponent(
        "attachments"
      ).appendingPathComponent(id.uuidString.lowercased())
    else { return }
    var put = URLRequest(url: url, timeoutInterval: settings.request.timeoutInterval)
    put.httpMethod = "PUT"
    put.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    put.setValue(item.contentType, forHTTPHeaderField: "Content-Type")
    put.httpBody = item.data
    upload = session.dataTask(with: put) { [weak self] _, response, error in
      let status = error == nil ? (response as? HTTPURLResponse)?.statusCode : nil
      self?.queue.async { [weak self] in
        guard let self, var item = self.held[id] else { return }
        self.upload = nil
        if self.shouldRetry(status), item.attempts < 4 {
          item.due = .now() + self.retryDelay(item.attempts)
          item.attempts += 1
          self.held[id] = item
        } else {
          self.held[id] = nil
        }
        self.pumpUploads()
      }
    }
    upload?.resume()
  }

  private func pump() {
    let active = Set(box.batches.map(\.id))
    waiters.removeAll { ids, continuation in
      guard ids.isDisjoint(with: active) else { return false }
      continuation.resume()
      return true
    }
    guard !sending, !optedOut, let session, let request = settings?.request else { return }
    retry?.cancel()
    guard let batch = box.batches.first(where: { $0.due <= .now() }) else {
      if let due = box.batches.map(\.due).min() {
        let work = DispatchWorkItem { [weak self] in self?.pump() }
        retry = work
        queue.asyncAfter(deadline: due, execute: work)
      }
      return
    }
    sending = true
    var post = request
    post.httpBody = batch.body
    session.dataTask(with: post) { data, response, error in
      let status = error == nil ? (response as? HTTPURLResponse)?.statusCode : nil
      self.queue.async { self.complete(batch.id, status: status, data: data) }
    }.resume()
  }

  private func complete(_ id: UUID, status: Int?, data: Data?) {
    guard !closed else { return }
    sending = false
    if let index = box.batches.firstIndex(where: { $0.id == id }) {
      if shouldRetry(status) {
        let attempts = box.batches[index].attempts
        let delay = retryDelay(attempts)
        box.batches[index].attempts = min(9, attempts + 1)
        box.batches[index].due = .now() + delay
      } else {
        let batch = box.batches.remove(at: index)
        if !batch.attachments.isEmpty, let status, (200...299).contains(status), let data,
          let answer = try? JSONSerialization.jsonObject(with: data) as? Report,
          let entries = answer["attachments"] as? [Report]
        {
          for entry in entries {
            guard let name = entry["id"] as? String, let id = UUID(uuidString: name),
              batch.attachments.contains(id), let token = entry["token"] as? String, !token.isEmpty
            else { continue }
            held[id]?.token = token
          }
        }
      }
      save()
    }
    sweepAttachments()
    pumpUploads()
    for i in waiters.indices { waiters[i].0.remove(id) }
    pump()
  }
}

enum Histogram {
  static let frame: [Double] = [4, 8, 12, 17, 25, 33, 50, 75, 100, 150, 250, 400, 700, 1000, 2000]
  static let call: [Double] = [
    10, 25, 50, 100, 150, 250, 400, 600, 1000, 1500, 2500, 4000, 6000, 10000, 30000,
  ]
  static func bucket(_ ladder: [Double], _ ms: Double) -> Int {
    ladder.firstIndex { ms <= $0 } ?? ladder.count
  }
}
