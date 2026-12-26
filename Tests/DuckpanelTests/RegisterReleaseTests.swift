#if os(macOS)
  import Foundation
  import Testing

  private func register(
    _ settings: [String: String], status: Int = 200, suffix: String = ""
  ) throws -> (output: String, paths: [String]) {
    let server = try Server(uploadStatuses: [status])
    defer { server.stop() }
    let process = Process()
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(
        "tools/upload-symbols.sh")
    // Process normalizes environment strings to decomposed Unicode on macOS.
    // Pass the exact fixture bytes through stdin before exporting the override.
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = [
      "-c", #"IFS= read -r -d '' DUCKPANEL_RELEASE; export DUCKPANEL_RELEASE; exec "$0""#,
      script.path,
    ]
    let input = Pipe()
    process.standardInput = input
    process.environment = [
      "PATH": "/usr/bin:/bin", "NO_PROXY": "*", "DUCKPANEL_UPLOAD_TOKEN": "secret-token",
      "DUCKPANEL_URL": "http://[::1]:\(server.listener.port!.rawValue)\(suffix)",
    ].merging(settings.filter { $0.key != "DUCKPANEL_RELEASE" }) { _, new in new }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    input.fileHandleForWriting.write(Data((settings["DUCKPANEL_RELEASE"] ?? "").utf8))
    try input.fileHandleForWriting.close()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    if status == 0 {
      let request = try #require(server.puts.first)
      #expect(request.time.duration(to: .now) < .seconds(2))
    }
    #expect(process.terminationStatus == 0)
    #expect(!output.contains("secret-token"))
    return (output, server.puts.map { String($0.header.split(separator: " ")[1]) })
  }

  @Test func registerRelease() throws {
    let release = ["DUCKPANEL_RELEASE": "secret-token"]
    let success = try register(release, status: 204, suffix: "/base///")
    #expect(success.paths == ["/base/v1/releases/secret-token"])
    #expect(success.output.contains("release [redacted] registered"))
    let fallback = try register([
      "MARKETING_VERSION": "2", "CURRENT_PROJECT_VERSION": "3",
      "TARGET_BUILD_DIR": "missing", "INFOPLIST_PATH": "Info.plist",
    ])
    #expect(fallback.paths == ["/v1/releases/2%20%283%29"])
    #expect(try register(["MARKETING_VERSION": "2"]).paths == ["/v1/releases/2"])
    for configuration in ["Debug", "debug", "DeBuG"] {
      let result = try register(["DUCKPANEL_RELEASE": "app", "CONFIGURATION": configuration])
      #expect(result.paths.isEmpty)
      #expect(
        result.output
          == "duckpanel: debug build; release not registered\nduckpanel: no dSYMs found\n")
    }
    for suffix in ["?query", "#fragment"] {
      let result = try register(release, suffix: suffix)
      #expect(result.paths.isEmpty)
      #expect(result.output.hasPrefix("warning: duckpanel:"))
      #expect(result.output.split(separator: "\n").count == 1)
    }
    for status in [401, 429, 500, 302] {
      let result = try register(release, status: status)
      #expect(result.paths == ["/v1/releases/secret-token"])
      #expect(result.output.hasPrefix("warning: duckpanel:"))
      #expect(result.output.contains("\(status)"))
      #expect(result.output.split(separator: "\n").count == 2)
    }
    let timeout = try register(
      ["DUCKPANEL_RELEASE": "app", "DUCKPANEL_TEST_TIMEOUT": "0.3"], status: 0)
    #expect(timeout.paths == ["/v1/releases/app"])
    #expect(timeout.output.contains("curl exit 28"))
  }

  private let casesFile = ProcessInfo.processInfo.environment["DUCKPANEL_CONTRACT"].map {
    URL(fileURLWithPath: $0).appendingPathComponent("fixtures/release-cases.json")
  }

  @Test(.enabled(if: casesFile.map { FileManager.default.fileExists(atPath: $0.path) } ?? false))
  func registerReleaseCases() throws {
    struct Cases: Decodable {
      struct Path: Decodable { let release, path: String }
      struct Name: Decodable {
        let length: Int
        let character: String?
        let registered: Bool
      }
      let paths: [Path]
      let names: [Name]
    }
    let cases = try JSONDecoder().decode(Cases.self, from: Data(contentsOf: #require(casesFile)))
    for item in cases.paths {
      let result = try register(["DUCKPANEL_RELEASE": item.release])
      #expect(result.paths == [item.path], "\(result.output)")
    }
    for item in cases.names {
      let name = String(repeating: item.character ?? "a", count: item.length)
      let result = try register(["DUCKPANEL_RELEASE": name])
      #expect(
        result.paths.count == (item.registered ? 1 : 0), "\(item.character ?? "a") \(result.output)"
      )
      #expect(result.output.hasPrefix("warning: duckpanel:") == (item.length > 200))
      #expect(result.output.split(separator: "\n").count == 2)
    }
  }
#endif
