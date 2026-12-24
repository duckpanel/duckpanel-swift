#if os(macOS)
  import CryptoKit
  import ExceptionHook
  import Foundation
  import Testing
  @testable import Duckpanel

  private final class Symbols {
    let token = UUID().uuidString
    var calls = [Date]()
    var state: String?
    var worker = true
    var limited = 0
    var uploads = [Data]()
    var fingerprint = ""

    func handle(_ header: String, _ body: Data?) -> (Int, String)? {
      guard header.components(separatedBy: "\r\n").contains("Authorization: Bearer \(token)") else {
        return (401, #"{"reason":"bad token"}"#)
      }
      calls.removeAll { $0.timeIntervalSinceNow < -60 }
      if calls.count >= 30 {
        limited += 1
        return (429, #"{"reason":"slow down"}"#)
      }
      if header.hasPrefix("GET ") {
        calls.append(Date())
        #expect(header.hasPrefix("GET /v1/symbols/check?fingerprint=\(fingerprint) "))
        guard let state else { return (404, "") }
        return (
          200,
          #"{"id":"1","state":"\#(state)","reason":null,"debug_ids":[],"fingerprint":"\#(fingerprint)"}"#
        )
      }
      guard worker else {
        calls.append(Date())
        return (503, #"{"reason":"worker missing"}"#)
      }
      guard let body else { return nil }
      calls.append(Date())
      #expect(header.hasPrefix("PUT /v1/symbols?name=Test%20App&fingerprint=\(fingerprint) "))
      #expect(header.contains("Content-Encoding: gzip"))
      guard let data = try? gunzip(body) else { return (409, "") }
      uploads.append(data)
      defer { state = "pending" }
      return (state == nil ? 202 : 200, "")
    }
  }

  @Test func uploadSymbols() throws {
    let fake = Symbols()
    let server = try Server(route: fake.handle)
    defer { server.stop() }
    let root = server.directory
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(
        "tools/upload-symbols.sh")
    func run(_ exe: URL, _ args: [String], token: String = "") throws -> String {
      let process = Process()
      process.executableURL = exe
      process.arguments = args
      process.currentDirectoryURL = root
      process.environment = [
        "PATH": "/usr/bin:/bin", "DUCKPANEL_URL": "http://[::1]:\(server.listener.port!.rawValue)",
        "NO_PROXY": "*", "DUCKPANEL_UPLOAD_TOKEN": token, "DWARF_DSYM_FOLDER_PATH": root.path,
        "DEVELOPER_DIR": ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? "",
      ]
      let pipe = Pipe()
      process.standardOutput = pipe
      process.standardError = pipe
      try process.run()
      let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      process.waitUntilExit()
      try #require(process.terminationStatus == 0)
      #expect(!output.contains(fake.token))
      return output
    }
    func upload(_ token: String? = nil) throws -> String {
      try run(script, [], token: token ?? fake.token)
    }
    #expect(try upload("") == "duckpanel: no DUCKPANEL_UPLOAD_TOKEN; no symbols uploaded\n")
    #expect(try upload().split(separator: "\n").count == 1)
    #expect(server.queue.sync { fake.calls.isEmpty })
    let tool = URL(fileURLWithPath: "/usr/bin/xcrun")
    try "int sample(void){return 42;}".write(
      to: root.appendingPathComponent("test.c"), atomically: false, encoding: .utf8)
    _ = try run(tool, ["clang", "-dynamiclib", "-g", "test.c", "-o", "Test App"])
    _ = try run(tool, ["dsymutil", "Test App"])
    let dwarf = root.appendingPathComponent("Test App.dSYM/Contents/Resources/DWARF/Test App")
    let bytes = try Data(contentsOf: dwarf)
    server.queue.sync {
      fake.fingerprint = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    let uuid = try run(tool, ["dwarfdump", "--uuid", dwarf.path]).split(separator: " ")[1]
      .lowercased()
    DPImagesStart()
    let handle = try #require(dlopen(root.appendingPathComponent("Test App").path, RTLD_NOW))
    defer { dlclose(handle) }
    let address = try #require(dlsym(handle, "sample"))
    #expect(
      NativeStack.report(addresses: [UInt(bitPattern: address)]).modules.first?["debug_id"]
        as? String == uuid)
    #expect(try upload().contains("uploaded"))
    #expect(try upload().contains("already there (pending)"))
    server.queue.sync {
      #expect(fake.calls.count == 3)
      #expect(fake.uploads == [bytes])
      fake.state = "too_large"
    }
    #expect(try upload().contains("warning: duckpanel:"))
    server.queue.sync {
      fake.state = nil
      fake.calls = Array(repeating: Date(), count: 29)
    }
    #expect(try upload() == "warning: duckpanel: slow down\n")
    #expect(server.queue.sync { fake.limited == 2 })
    try fm.copyItem(
      at: root.appendingPathComponent("Test App.dSYM"),
      to: root.appendingPathComponent("Other.dSYM"))
    server.queue.sync {
      fake.state = nil
      fake.worker = false
      fake.calls = []
    }
    #expect(try upload("invalid") == "warning: duckpanel: bad token\n")
    #expect(try upload() == "warning: duckpanel: worker missing\n")
    #expect(server.queue.sync { fake.calls.count == 2 })
    let file = try FileHandle(forWritingTo: dwarf)
    defer { try? file.close() }
    try file.truncate(atOffset: 2_147_483_649)
    server.queue.sync { fake.state = "ready" }
    #expect(try upload().contains("warning: duckpanel: symbol file exceeds 2 GiB"))
    #expect(server.queue.sync { fake.calls.count == 3 })
  }
#endif
