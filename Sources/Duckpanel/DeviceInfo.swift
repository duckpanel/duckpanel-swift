import Foundation

#if os(watchOS)
  import WatchKit
#elseif canImport(AppKit)
  import AppKit
#elseif canImport(UIKit)
  import UIKit
#endif

enum DeviceInfo {
  #if targetEnvironment(simulator)
    static let isSimulator = true
  #else
    static let isSimulator = false
  #endif

  static var model: String? {
    #if os(macOS)
      let key = "hw.model"
    #else
      let key = "hw.machine"
    #endif
    var count = 0
    guard sysctlbyname(key, nil, &count, nil, 0) == 0, count > 1 else { return nil }
    var bytes = [UInt8](repeating: 0, count: count)
    guard sysctlbyname(key, &bytes, &count, nil, 0) == 0 else { return nil }
    return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
  }

  @MainActor static func screenSize() -> CGSize? {
    #if os(watchOS)
      WKInterfaceDevice.current().screenBounds.size
    #elseif os(visionOS)
      // Spatial windows have no shared main screen.
      nil
    #elseif canImport(AppKit)
      NSScreen.main?.frame.size
    #elseif canImport(UIKit)
      UIScreen.main.bounds.size
    #else
      nil
    #endif
  }
}
