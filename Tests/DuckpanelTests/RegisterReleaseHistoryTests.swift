#if os(macOS)
  import Foundation
  import Testing

  struct History {
    let root: URL
    let name = "test\"\\\t😀\u{7f}\u{3}\\u0041\u{2028}end"
    init(_ root: URL) throws {
      self.root = root
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try git("init", "-q", "-b", "feature/a")
      try commit("base")
    }
    @discardableResult func git(_ args: String..., input: Data? = nil) throws -> String {
      let p = Process()
      p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
      p.arguments = ["-C", root.path] + args
      var env = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
      for kind in ["AUTHOR", "COMMITTER"] {
        env["GIT_\(kind)_NAME"] = name
        env["GIT_\(kind)_EMAIL"] = "test@example.com"
        env["GIT_\(kind)_DATE"] = "2026-12-28T10:02:11+01:00"
      }
      p.environment = env
      let pipe = Pipe()
      p.standardOutput = pipe
      let stdin = Pipe()
      p.standardInput = stdin
      try p.run()
      if let input { stdin.fileHandleForWriting.write(input) }
      try stdin.fileHandleForWriting.close()
      let data = pipe.fileHandleForReading.readDataToEndOfFile()
      p.waitUntilExit()
      try #require(p.terminationStatus == 0)
      return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }
    func commit(_ message: String) throws {
      try Data(message.utf8).write(to: root.appendingPathComponent("雪.txt"))
      try git("add", ".")
      try git("commit", "-q", "--cleanup=verbatim", "-m", message)
    }
  }

  @Test func registerReleaseHistory() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let repo = try History(root)
    let base = try repo.git("rev-parse", "HEAD")
    try repo.commit("second")
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(
        "tools/upload-symbols.sh")
    let functions = try String(contentsOf: script, encoding: .utf8).components(
      separatedBy: "\nregister_release\n")[0]
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.environment = [
      "PATH": "/usr/bin:/bin", "DUCKPANEL_UPLOAD_TOKEN": "test", "root": root.path, "base": base,
    ]
    p.arguments = ["-c", functions + "\n deadline=$((SECONDS+5)); history_json \"$base\""]
    let pipe = Pipe()
    p.standardOutput = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    try #require(p.terminationStatus == 0)
    let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(body["commits_partial"] as? Bool == false)
    #expect((body["commits"] as? [[String: Any]])?.count == 1)
  }
#endif
