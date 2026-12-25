import Duckpanel
import Foundation
import Testing

@Test func sdkIdentity() {
  #expect(SDK.name == "swift")
  #expect(SDK.version == "0.1.0")
}

#if os(macOS)
  @Test func releaseVersionsMatchSDK() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let changelog = try String(
      contentsOf: root.appendingPathComponent("CHANGELOG.md"), encoding: .utf8)
    let readme = try String(
      contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
    let version = SDK.version
    #expect(readme.contains(".upToNextMinor(from: \"\(version)\")"))
    #expect(changelog.hasPrefix("# Changelog\n\n## \(version) ("))
  }
#endif
