import Foundation
import Testing

@testable import Duckpanel

@Test func privacyManifest() throws {
  let url = try #require(Bundle.module.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
  let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
  let manifest = try #require(plist as? [String: Any])
  #expect(manifest["NSPrivacyTracking"] as? Bool == false)
  #expect(manifest["NSPrivacyTrackingDomains"] as? [String] == [])
  let apis = try #require(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
  #expect(
    apis.contains {
      $0["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategorySystemBootTime"
        && ($0["NSPrivacyAccessedAPITypeReasons"] as? [String])?.contains("35F9.1") == true
    })

  let entries = try #require(manifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
  let expected = [
    "NSPrivacyCollectedDataTypeProductInteraction",
    "NSPrivacyCollectedDataTypeCrashData",
    "NSPrivacyCollectedDataTypePerformanceData",
    "NSPrivacyCollectedDataTypeDeviceID",
    "NSPrivacyCollectedDataTypeUserID",
    "NSPrivacyCollectedDataTypeOtherDiagnosticData",
  ]
  let types = try entries.map { try #require($0["NSPrivacyCollectedDataType"] as? String) }
  #expect(types.sorted() == expected.sorted())
  for entry in entries {
    #expect(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool == true)
    #expect(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool == false)
    #expect(
      entry["NSPrivacyCollectedDataTypePurposes"] as? [String] == [
        "NSPrivacyCollectedDataTypePurposeAnalytics"
      ])
  }
}
