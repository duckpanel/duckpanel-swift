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
    var putStatus: Int?
    var limited = 0
    var uploads = [Data]()
    var releases = [Int]()
    var fingerprint = ""

    func handle(_ header: String, _ body: Data?) -> (Int, String)? {
      guard header.components(separatedBy: "\r\n").contains("Authorization: Bearer \(token)") else {
        return (401, #"{"reason":"bad token"}"#)
      }
      if header.hasPrefix("PUT /v1/releases/") {
        guard let body else { return nil }
        #expect(header.hasPrefix("PUT /v1/releases/1.4.0%20%28212%29 "))
        #expect(header.contains("Content-Type: application/json"))
        #expect(body == Data("{}".utf8))
        releases.append(calls.count)
        return (releases.count == 1 ? 201 : 500, "")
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
      if putStatus == 503 {
        calls.append(Date())
        return (503, #"{"reason":"worker missing"}"#)
      }
      guard let body else { return nil }
      calls.append(Date())
      #expect(header.hasPrefix("PUT /v1/symbols?name=Test%20App&fingerprint=\(fingerprint) "))
      #expect(header.contains("Content-Encoding: gzip"))
      guard let data = try? gunzip(body) else { return (409, "") }
      let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
      guard header.hasPrefix("PUT /v1/symbols?name=Test%20App&fingerprint=\(digest) ") else {
        return (409, "")
      }
      if let putStatus { return (putStatus, "") }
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
    var settings = [String: String]()
    func run(_ exe: URL, _ args: [String], token: String = "") throws -> String {
      let process = Process()
      process.executableURL = exe
      process.arguments = args
      process.currentDirectoryURL = root
      process.environment = [
        "PATH": "\(root.path):/usr/bin:/bin",
        "DUCKPANEL_CONTRACT": ProcessInfo.processInfo.environment["DUCKPANEL_CONTRACT"] ?? "",
        "DUCKPANEL_URL": "http://[::1]:\(server.listener.port!.rawValue)",
        "NO_PROXY": "*", "DUCKPANEL_UPLOAD_TOKEN": token, "DWARF_DSYM_FOLDER_PATH": root.path,
        "DEVELOPER_DIR": ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? "",
      ]
      process.environment?.merge(settings) { _, new in new }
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
    settings = ["DUCKPANEL_RELEASE": "test"]
    #expect(try upload("") == "duckpanel: no DUCKPANEL_UPLOAD_TOKEN; no symbols uploaded\n")
    settings = [:]
    let skipped = "duckpanel: no release to register\n"
    #expect(try upload() == skipped + "duckpanel: no dSYMs found\n")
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
    let plist = try PropertyListSerialization.data(
      fromPropertyList: ["CFBundleShortVersionString": "1.4.0", "CFBundleVersion": "212"],
      format: .binary, options: 0)
    try plist.write(to: root.appendingPathComponent("Info.plist"))
    settings = [
      "TARGET_BUILD_DIR": root.path, "INFOPLIST_PATH": "Info.plist", "MARKETING_VERSION": "wrong",
    ]
    #expect(try upload() == "duckpanel: release 1.4.0 (212) registered\nduckpanel: uploaded\n")
    server.queue.sync { fake.state = nil }
    let failed = try upload()
    #expect(failed.hasPrefix("warning: duckpanel:"))
    #expect(failed.contains("500)\nduckpanel: uploaded\n"))
    server.queue.sync {
      #expect(fake.releases == [0, 2])
      #expect(fake.uploads == [bytes, bytes])
      fake.calls = []
      fake.uploads = []
      fake.state = nil
    }
    settings = [:]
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
    #expect(try upload() == skipped + "warning: duckpanel: slow down\n")
    #expect(server.queue.sync { fake.limited == 2 })
    func stub(_ name: String, _ source: String) throws {
      let url = root.appendingPathComponent(name)
      try ("#!/bin/bash\n" + source).write(to: url, atomically: false, encoding: .utf8)
      try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
    try stub("sleep", #"echo "sleep $1""#)
    try stub(
      "curl",
      """
      [[ " $* " == *" --connect-timeout 20 --max-time 600 "* ]] || exit 2
      [[ -f put ]] || exit 28
      if [[ " $* " == *" -X PUT "* ]]; then
        cat >/dev/null
        exit 28
      fi
      echo 404
      """)
    #expect(try upload() == skipped + "warning: duckpanel: symbol check failed (curl exit 28)\n")
    try stub("put", "")
    #expect(try upload() == skipped + "warning: duckpanel: symbol upload failed (curl exit 28)\n")
    try stub("gzip", "exit 7")
    try stub("curl", "cat >/dev/null; echo 404")
    #expect(try upload() == skipped + "warning: duckpanel: symbol upload failed (gzip exit 7)\n")
    try fm.removeItem(at: root.appendingPathComponent("gzip"))
    for delay in ["999", "invalid"] {
      try stub(
        "curl",
        """
        while [[ $1 != -D && $# -gt 0 ]]; do shift; done
        echo "Retry-After: \(delay)" > "$2"
        echo 429
        """)
      #expect(try upload() == skipped + "sleep 60\nwarning: duckpanel: HTTP 429\n")
    }
    try fm.removeItem(at: root.appendingPathComponent("curl"))
    server.queue.sync {
      fake.calls = []
      fake.putStatus = 200
    }
    #expect(try upload() == skipped + "duckpanel: uploaded\n")
    try fm.copyItem(
      at: root.appendingPathComponent("Test App.dSYM"),
      to: root.appendingPathComponent("Other.dSYM"))
    server.queue.sync {
      fake.state = nil
      fake.putStatus = 413
      fake.calls = []
    }
    #expect(try upload() == skipped + String(repeating: "warning: duckpanel: HTTP 413\n", count: 2))
    #expect(server.queue.sync { fake.calls.count == 4 })
    server.queue.sync {
      fake.putStatus = 409
      fake.calls = []
    }
    #expect(try upload() == skipped + "warning: duckpanel: HTTP 409\n")
    #expect(server.queue.sync { fake.calls.count == 2 })
    server.queue.sync {
      fake.putStatus = 503
      fake.calls = []
    }
    #expect(try upload("invalid") == skipped + "warning: duckpanel: bad token\n")
    #expect(try upload() == skipped + "warning: duckpanel: worker missing\n")
    #expect(server.queue.sync { fake.calls.count == 2 })
    let file = try FileHandle(forWritingTo: dwarf)
    defer { try? file.close() }
    try file.truncate(atOffset: 2_147_483_649)
    server.queue.sync { fake.state = "ready" }
    #expect(try upload().contains("warning: duckpanel: symbol file exceeds 2 GiB"))
    #expect(server.queue.sync { fake.calls.count == 3 })
  }
#endif
