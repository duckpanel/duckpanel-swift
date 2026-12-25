import Foundation
import Testing

@testable import Duckpanel

@Test(
  arguments: [
    ("2.1", "3.0", "42", nil, "3.0 (42)"),
    ("2.1", nil, "42", nil, "2.1 (42)"),
    ("2.1", nil, "42", "custom", "custom"),
    ("2.1", nil, nil, nil, nil),
    (nil, nil, "42", nil, nil),
  ] as [(String?, String?, String?, String?, String?)])
func applicationVersion(
  bundleVersion: String?, explicit: String?, build: String?, release: String?, expected: String?
) async throws {
  let server = try Server()
  defer { server.stop() }
  var options = server.options
  let url = try #require(options.storageDirectory).appendingPathComponent("Test.bundle")
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  var info = ["CFBundleIdentifier": "test." + UUID().uuidString]
  info["CFBundleShortVersionString"] = bundleVersion
  info["CFBundleVersion"] = build
  options.release = release
  try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    .write(to: url.appendingPathComponent("Info.plist"))
  options.bundle = try #require(Bundle(url: url))
  options.appVersion = explicit
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  client.track("open")
  await client.flush()
  let props = try #require(server.events().first?["props"] as? [String: Any])
  #expect(props["$app_version"] as? String == (explicit ?? bundleVersion))
  #expect(props["$release"] as? String == expected)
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

@Test(arguments: ["staging", "production"])
func releaseFields(_ environment: String) async throws {
  let server = try Server()
  defer { server.stop() }
  var options = server.options
  options.environment = environment
  options.release = "r1"
  options.updateID = "u1"
  options.debugID = "d1"
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  client.register(["$release": "super"])
  client.track("open")
  client.track("override", properties: ["$release": "caller"])
  client.captureError(NSError(domain: "test", code: 1))
  await client.flush()
  let props = try server.events().compactMap { $0["props"] as? Report }
  try #require(props.count == 3)
  #expect(props[0]["$release"] as? String == "r1")
  #expect(props[0]["$environment"] as? String == (environment == "production" ? nil : environment))
  #expect(props[0]["$update_id"] as? String == "u1")
  #expect(props[0]["$debug_id"] == nil)
  #expect(props[1]["$release"] as? String == "caller")
  #expect(props[2]["$environment"] as? String == environment)
  #expect(props[2]["$debug_id"] as? String == "d1")
  #expect(props[2]["$release"] as? String == "r1")
}
