import Foundation
import Testing

@testable import Duckpanel

@Test(arguments: [("2.1", "3.0"), ("2.1", nil), (nil, nil)])
func applicationVersion(bundleVersion: String?, explicit: String?) async throws {
  let server = try Server()
  defer { server.stop() }
  var options = server.options
  let url = try #require(options.storageDirectory).appendingPathComponent("Test.bundle")
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  var info = ["CFBundleIdentifier": "test." + UUID().uuidString]
  info["CFBundleShortVersionString"] = bundleVersion
  try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    .write(to: url.appendingPathComponent("Info.plist"))
  options.bundle = try #require(Bundle(url: url))
  options.appVersion = explicit
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  client.track("open")
  await client.flush()
  let props = try #require(server.events().first?["props"] as? [String: Any])
  #expect(props["$app_version"] as? String == (explicit ?? bundleVersion))
  #if os(macOS)
    #expect((props["$device_model"] as? String)?.isEmpty == false)
  #endif
}

@Test @MainActor func screenPoints() async throws {
  let server = try Server()
  defer { server.stop() }
  var options = server.options
  options.screenSize = { CGSize(width: 390, height: 844) }
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  client.track("open")
  await client.flush()
  let props = try #require(server.events().first?["props"] as? [String: Any])
  #expect(props["$screen"] as? String == "390x844")
}

@Test func simulatorEnvironment() throws {
  let server = try Server()
  defer { server.stop() }
  var options = server.options
  options.isSimulator = false
  #expect(options.environment == "production")
  options.isSimulator = true
  #expect(options.environment == "development")
  options.environment = "production"
  #expect(options.environment == "production")
}
