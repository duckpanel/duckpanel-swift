import Foundation

package enum ExitRecords {
  package enum Record: Sendable {
    case oom, oomProbable, anr
    case exit(String)
  }
  package typealias Source = @Sendable (Run?, Bool) -> (Record, Int64?)?
  package struct Run: Codable, Sendable {
    var version: String
    var build: String
    var os: String
    var boot: String
    var debugger: Bool?
    var foreground = false
    var ended = false
    var screen: String?
    var release: String?
    var appVersion: String?
    var session: String?
    var environment: String?
    var time: Int64?

    static func start(_ bundle: Bundle) -> Run {
      Run(
        version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        os: kernel("kern.osversion"), boot: kernel("kern.bootsessionuuid"), debugger: traced())
    }
    private static func kernel(_ key: String) -> String {
      var bytes = [UInt8](repeating: 0, count: 256)
      var size = bytes.count
      guard sysctlbyname(key, &bytes, &size, nil, 0) == 0 else { return "" }
      return String(bytes: bytes.prefix(size).prefix { $0 != 0 }, encoding: .utf8) ?? ""
    }
    private static func traced() -> Bool? {
      var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
      var info = kinfo_proc()
      var size = MemoryLayout.size(ofValue: info)
      guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout.size(ofValue: info)
      else { return nil }
      return info.kp_proc.p_flag & P_TRACED != 0
    }
  }

  static func deducesOOM(
    _ previous: Run, current: Run, platform: String, simulator: Bool, onMac: Bool, hang: Bool
  ) -> Bool {
    guard ["ios", "tvos", "visionos"].contains(platform), !simulator, !onMac, !hang,
      previous.foreground, !previous.ended, previous.debugger == false
    else { return false }
    return [\Run.version, \.build, \.os, \.boot].allSatisfy {
      !previous[keyPath: $0].isEmpty && previous[keyPath: $0] == current[keyPath: $0]
    }
  }

  static func recover(
    _ previous: Run?, current: Run, platform: String, hang: URL, source: Source?, metadata: Report
  ) -> Report? {
    let hasHang = FileManager.default.fileExists(atPath: hang.path)
    let record: Record
    var recordTime: Int64?
    if let source {
      guard let injected = source(previous, hasHang) else { return nil }
      (record, recordTime) = injected
    } else {
      guard let previous,
        deducesOOM(
          previous, current: current, platform: platform, simulator: DeviceInfo.isSimulator,
          onMac: ProcessInfo.processInfo.isMacCatalystApp || ProcessInfo.processInfo.isiOSAppOnMac,
          hang: hasHang)
      else { return nil }
      record = .oomProbable
    }
    var report = metadata
    switch record {
    case .oom, .oomProbable:
      report["$error_type"] = "OutOfMemory"
      report["$mechanism"] = "oom"
      if case .oomProbable = record { report["$probable"] = true }
    case .anr:
      report["$error_type"] = "ANR"
      report["$mechanism"] = "anr"
    case .exit(let reason):
      report["$error_type"] = reason
      report["$mechanism"] = "exit"
    }
    report["$handled"] = false
    report["$fatal"] = true
    report["$frames"] = [Report]()
    report["$trail"] = [Report]()
    report["$screen_name"] = previous?.screen
    report["$release"] = previous?.release
    report["$app_version"] = previous?.appVersion
    report["$session_id"] = previous?.session
    report["$environment"] = previous?.environment
    report["time"] = recordTime ?? previous?.time
    return report
  }
}
