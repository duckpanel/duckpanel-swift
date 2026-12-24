import Foundation
import Testing

@testable import Duckpanel

final class PostedTicks: @unchecked Sendable {
  private let lock = NSLock()
  private var ticks: [@Sendable () -> Void] = []
  func post(_ tick: @escaping @Sendable () -> Void) { lock.withLock { ticks.append(tick) } }
  var count: Int { lock.withLock { ticks.count } }
  func drain() {
    let work = lock.withLock {
      let work = ticks
      ticks.removeAll()
      return work
    }
    for tick in work { tick() }
  }
}

@Test func watchdogRounds() {
  let ticks = PostedTicks()
  let time = TestTime()
  let reports = TestTime()
  let dog = HangWatchdog(clock: { time.read() }, post: ticks.post, report: reports.set)
  for lag in [600.0, 249, 250] {
    reports.set(0)
    #expect(dog.check() == 0.1)
    _ = dog.check()
    #expect(ticks.count == 1)
    time.set(time.read() + lag)
    ticks.drain()
    #expect(reports.read() == (lag == 249 ? 0 : lag))
  }
}

@Test func watchdogExits() async throws {
  let dog = HangWatchdog(clock: { 0 }, post: { _ in }, report: { _ in })
  let thread = dog.start()
  dog.stop()
  for _ in 0..<500 where !thread.isFinished { try await Task.sleep(nanoseconds: 10_000_000) }
  #expect(thread.isFinished)
}

@Test func samplePendingTickOnce() {
  let time = TestTime()
  let ticks = PostedTicks()
  let samples = TestTime()
  samples.set(0)
  let dog = HangWatchdog(
    clock: time.read, post: ticks.post, errorMs: 2000, sample: { samples.set(samples.read() + 1) },
    report: { _ in })
  for i in 0..<2 {
    _ = dog.check()
    time.set(time.read() + 1999)
    _ = dog.check()
    #expect(samples.read() == Double(i))
    time.set(time.read() + 1)
    _ = dog.check()
    _ = dog.check()
    #expect(samples.read() == Double(i + 1))
    ticks.drain()
  }
}
