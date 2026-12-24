import ExceptionHook
import Foundation

final class HangWatchdog: @unchecked Sendable {
  typealias Post = @Sendable (@escaping @Sendable () -> Void) -> Void
  private let clock: @Sendable () -> Double
  private let post: Post
  private let report: @Sendable (Double) -> Void
  private let lock = NSLock()
  private var pending: Double?
  private var sampled = false
  private let errorMs: Int
  private let sample: @Sendable () -> Void
  private var stopped = false

  init(
    clock: @escaping @Sendable () -> Double, post: @escaping Post,
    errorMs: Int = 0, sample: @escaping @Sendable () -> Void = {},
    report: @escaping @Sendable (Double) -> Void
  ) {
    self.errorMs = errorMs
    self.sample = sample
    self.clock = clock
    self.post = post
    self.report = report
  }

  @discardableResult func start() -> Thread {
    let interval = check()
    let thread = Thread { [weak self] in
      var delay = interval
      while delay > 0 {
        Thread.sleep(forTimeInterval: delay)
        delay = self?.check() ?? 0
      }
    }
    thread.name = "duckpanel-watchdog"
    thread.start()
    return thread
  }

  func stop() { lock.withLock { stopped = true } }

  func check() -> TimeInterval {
    let interval = 0.1
    lock.lock()
    defer { lock.unlock() }
    if stopped { return 0 }
    if let pending {
      if !sampled && errorMs > 0 && clock() - pending >= Double(errorMs) {
        sampled = true
        sample()
      }
      return interval
    }
    let postedAt = clock()
    pending = postedAt
    sampled = false
    post { [weak self] in
      guard let self else { return }
      #if !os(watchOS)
        if self.errorMs > 0 { DPMainCapture() }
      #endif
      let lag = self.clock() - postedAt
      let active = self.lock.withLock {
        self.pending = nil
        return !self.stopped
      }
      if active && lag >= 250 { self.report(lag) }
    }
    return interval
  }
}
