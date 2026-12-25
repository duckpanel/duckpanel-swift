import Foundation

struct Frustration {
  struct Burst {
    let firstX, firstY: Double
    let x, y: Int
    let target: String
    var last: Double
    var count = 1
  }

  private var current: Burst?
  // A distant click can start another burst before the previous one is due.
  private var pending: [Burst] = []

  var deadline: Double? { (pending.first ?? current).map { $0.last + 1000 } }

  mutating func click(x: Double, y: Double, viewport: CGSize, target: String, now: Double) {
    guard viewport.width > 0, viewport.height > 0, x.isFinite, y.isFinite else { return }
    if var burst = current {
      if now - burst.last <= 1000 && hypot(x - burst.firstX, y - burst.firstY) <= 30 {
        burst.last = now
        burst.count = min(50, burst.count + 1)
        current = burst
        return
      }
      if burst.count >= 3 { pending.append(burst) }
    }
    func scale(_ value: Double, _ size: CGFloat) -> Int {
      Int((min(1, max(0, value / Double(size))) * 1000).rounded())
    }
    current = Burst(
      firstX: x, firstY: y, x: scale(x, viewport.width), y: scale(y, viewport.height),
      target: String(target.prefix(120)), last: now)
  }

  mutating func due(_ now: Double) -> [Burst] {
    var result: [Burst] = []
    while let first = pending.first, now - first.last >= 1000 {
      result.append(pending.removeFirst())
    }
    if let current, now - current.last >= 1000 {
      if current.count >= 3 { result.append(current) }
      self.current = nil
    }
    return result
  }
}
