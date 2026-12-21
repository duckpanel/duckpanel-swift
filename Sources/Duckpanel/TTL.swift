import Foundation

package struct TTL {
  static let warning =
    "duckpanel: ttl must be { months, weeks, days } in whole numbers, adding up to 1 to 3650 days; ignored"
  private let months: Int
  private let extraDays: Int

  package init?(parts: Any?) {
    guard let parts = parts as? [String: Any], !parts.isEmpty else { return nil }
    var values = [String: Int]()
    for (key, value) in parts {
      guard ["months", "weeks", "days"].contains(key),
        let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
        let whole = Int(exactly: number.doubleValue), (0...3650).contains(whole)
      else { return nil }
      values[key] = whole
    }
    months = values["months", default: 0]
    extraDays = 7 * values["weeks", default: 0] + values["days", default: 0]
  }

  static func validate(_ value: Any?, now: Int64, warn: (String) -> Void) -> TTL? {
    guard let value else { return nil }
    guard let ttl = TTL(parts: value), (1...3650).contains(ttl.days(at: now)) else {
      warn(warning)
      return nil
    }
    return ttl
  }

  package func days(at time: Int64, calendar: Calendar = Calendar(identifier: .gregorian)) -> Int {
    var calendar = calendar
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let start = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(time) / 1000))
    guard let end = calendar.date(byAdding: .month, value: months, to: start),
      let delta = calendar.dateComponents([.day], from: start, to: end).day
    else { return 0 }
    return delta + extraDays
  }

  func eventDays(at time: Int64) -> Int {
    min(3650, max(1, days(at: time)))
  }
}
