#if os(macOS)
  import Foundation
  import Testing

  private func register(
    _ settings: [String: String], status: Int = 200, suffix: String = "", shared: Server? = nil,
    profile: String? = nil
  ) throws -> (output: String, paths: [String]) {
    let server = try shared ?? Server(uploadStatuses: [status])
    defer { if shared == nil { server.stop() } }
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
    if let profile {
      process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
      process.arguments = ["-p", profile, "/bin/bash"] + (process.arguments ?? [])
    }
    let input = Pipe()
    process.standardInput = input
    process.environment = [
      "SRCROOT": server.directory.path,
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

  private let casesFile = ProcessInfo.processInfo.environment["DUCKPANEL_CONTRACT"].map {
    URL(fileURLWithPath: $0).appendingPathComponent("fixtures/release-cases.json")
  }

  private typealias Fields = [String: String]

  private let sandboxAvailable: Bool = {
    let probe = Process()
    probe.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
    probe.arguments = ["-p", "(version 1)(allow default)", "/usr/bin/true"]
    guard (try? probe.run()) != nil else { return false }
    probe.waitUntilExit()
    return probe.terminationStatus == 0
  }()

  private func checkCheckout(sandboxed: Bool) throws {
    let server = try Server()
    defer { server.stop() }
    let outer = server.directory.appendingPathComponent("outer")
    let project = outer.appendingPathComponent("project")
    let sub = outer.appendingPathComponent("sub")
    try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let loose = outer.appendingPathComponent("loose")
    try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: true)
    for folder in [sub, loose] {
      try Data().write(to: folder.appendingPathComponent("file"))
    }
    let environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]

    func checkout(_ directory: URL, _ name: String) throws -> String {
      func git(_ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.environment = environment
        process.arguments =
          ["-C", directory.path, "-c", "user.name=test", "-c", "user.email=test@example.com"]
          + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
      }
      _ = try git("init", "-q", "-b", name)
      if directory == outer { _ = try git("add", "sub") }
      _ = try git("commit", "--allow-empty", "-m", name)
      _ = try git("remote", "add", "origin", "git@github.com:acme/\(name).git")
      return try git("rev-parse", "HEAD")
    }

    let outerCommit = try checkout(outer, "outer")
    let appCommit = try checkout(project, "app")
    let path = try #require(realpath(project.path, nil))
    defer { free(path) }
    let root = String(cString: path)
    let profile = """
      (version 1)(allow default)
      (deny file-read* file-write* (subpath "\(root)"))
      (allow file-read* (literal "\(root)"))
      """

    func body(_ source: String, profile: String? = nil, sha: String? = nil) throws -> Fields {
      var settings = environment
      settings["DUCKPANEL_UPLOAD_COMMITS"] = "false"
      settings["SRCROOT"] = source
      settings["DUCKPANEL_RELEASE"] = "app"
      settings["GITHUB_SHA"] = sha
      let trace = outer.appendingPathComponent(UUID().uuidString)
      settings["GIT_TRACE2_EVENT"] = trace.path
      let before = server.puts.count
      let result = try register(settings, shared: server, profile: profile)
      try #require(server.puts.count == before + 1, "\(result.output)")
      // Some Git versions stop at an inaccessible .git instead of searching the parent.
      #expect(FileManager.default.fileExists(atPath: trace.path) == (profile == nil))
      #expect(result.paths.last == "/v1/releases/app")
      return try JSONDecoder().decode(Fields.self, from: server.puts[before].body)
    }

    let sha = String(repeating: "a", count: 40)
    if sandboxed {
      #expect(try body(root, profile: profile) == [:])
      #expect(try body(root, profile: profile, sha: sha) == ["commit": sha])
    } else {
      #expect(
        try body(root)
          == ["commit": appCommit, "branch": "app", "repository": "https://github.com/acme/app"])
      #expect(
        try body(sub.path)
          == [
            "commit": outerCommit, "branch": "outer", "repository": "https://github.com/acme/outer",
          ])
      #expect(try body(loose.path) == [:])
      #expect(try body(loose.path, sha: sha) == ["commit": sha])
    }
  }

  private func metadata(
    _ server: Server, git: Fields?, tracked: Bool = true, env: Fields = [:]
  ) throws -> Fields {
    let root = server.directory
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let stub = root.appendingPathComponent("git")
    let commands = """
      #!/bin/bash
      cd "$2" || exit 1
      shift 2
      case "$*" in
        'rev-parse HEAD:./') exit \(tracked ? 0 : 1) ;;
        'rev-parse HEAD') cat commit ;;
        'branch --show-current') cat branch ;;
        'remote get-url origin') cat repository ;;
        *) exit 1 ;;
      esac
      """
    try (git == nil ? "#!/bin/bash\nexit 127" : commands).write(
      to: stub, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
    for key in ["commit", "branch", "repository"] {
      let file = root.appendingPathComponent(key)
      try? FileManager.default.removeItem(at: file)
      try git?[key]?.write(to: file, atomically: true, encoding: .utf8)
    }
    var settings = env
    settings["DUCKPANEL_UPLOAD_COMMITS"] = "false"
    settings["PATH"] = root.path + ":/usr/bin:/bin"
    settings["SRCROOT"] = root.path
    settings["DUCKPANEL_RELEASE"] = "app"
    settings["DUCKPANEL_UPLOAD_TOKEN"] = "upload-key"
    let before = server.puts.count
    let result = try register(settings, shared: server)
    try #require(server.puts.count == before + 1)
    let request = try #require(server.puts.last)
    let raw = request.header + String(decoding: request.body, as: UTF8.self) + result.output
    #expect(!raw.contains("secret"))
    #expect(!raw.contains("token"))
    let fields = try JSONDecoder().decode(Fields.self, from: request.body)
    #expect(Set(fields.keys).isSubset(of: ["commit", "branch", "repository"]))
    return fields
  }

  @Suite(.serialized)
  struct RegisterReleaseTests {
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
          result.paths.count == (item.registered ? 1 : 0),
          "\(item.character ?? "a") \(result.output)"
        )
        #expect(result.output.hasPrefix("warning: duckpanel:") == (item.length > 200))
        #expect(result.output.split(separator: "\n").count == 2)
      }
    }

    @Test(.enabled(if: casesFile.map { FileManager.default.fileExists(atPath: $0.path) } ?? false))
    func registerReleaseAddressCases() throws {
      struct Cases: Decodable {
        struct Address: Decodable {
          let address: String
          let base: String?
        }
        let addresses: [Address]
      }
      let cases = try JSONDecoder().decode(Cases.self, from: Data(contentsOf: #require(casesFile)))
      let server = try Server()
      defer { server.stop() }
      let root = server.directory
      let fm = FileManager.default
      try fm.createDirectory(at: root, withIntermediateDirectories: true)
      let curl = root.appendingPathComponent("curl")
      try "#!/bin/bash\nprintf '%s\\n' \"$@\" >> \"$LOG\"\nprintf 200\n".write(
        to: curl, atomically: true, encoding: .utf8)
      try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: curl.path)
      try #require(fm.isExecutableFile(atPath: curl.path))
      // An empty variable selects the hosted default.
      for item in cases.addresses where !item.address.isEmpty {
        let log = root.appendingPathComponent(UUID().uuidString)
        let result = try register(
          [
            "PATH": root.path + ":/usr/bin:/bin", "LOG": log.path,
            "DUCKPANEL_URL": item.address, "DUCKPANEL_RELEASE": "app",
          ], shared: server)
        if let base = item.base {
          let args = try String(contentsOf: log, encoding: .utf8)
          #expect(args.hasSuffix("\n--url\n\(base)/v1/releases/app\n"))
          #expect(result.output.contains("release app registered"))
        } else {
          #expect(!fm.fileExists(atPath: log.path), "\(item.address)")
          #expect(result.output.hasPrefix("warning: duckpanel:"))
          #expect(result.output.components(separatedBy: "\n").count == 2)
        }
      }
    }

    @Test(.enabled(if: sandboxAvailable, "sandbox-exec cannot apply a profile"))
    func registerReleaseSandbox() throws {
      try checkCheckout(sandboxed: true)
    }

    @Test func registerReleaseTrackedFolder() throws {
      try checkCheckout(sandboxed: false)
    }

    @Test func registerReleaseMetadata() throws {
      let server = try Server()
      defer { server.stop() }
      #expect(try metadata(server, git: nil) == [:])
      #expect(try metadata(server, git: ["commit": "", "branch": "", "repository": ""]) == [:])
      let branch = ["branch": "\"\\" + String(repeating: "é", count: 498)]
      #expect(try metadata(server, git: branch) == branch)
    }

    @Test(.enabled(if: casesFile.map { FileManager.default.fileExists(atPath: $0.path) } ?? false))
    func registerReleaseMetadataCases() throws {
      struct Cases: Decodable {
        struct Remote: Decodable {
          let remote: String
          let repository: String?
        }
        struct Source: Decodable {
          struct Git: Decodable {
            let tracked: Bool?
            let commit, branch, repository: String?
          }
          let git: Git
          let options, env, expect: Fields
        }
        struct Value: Decodable {
          let text: String?
          init(from decoder: Decoder) throws {
            struct Repetition: Decodable {
              let `repeat`: String
              let times: Int
            }
            let value = try decoder.singleValueContainer()
            if let repeated = try? value.decode(Repetition.self) {
              text = String(repeating: repeated.repeat, count: repeated.times)
            } else {
              text = try? value.decode(String.self)
            }
          }
        }
        struct Body: Decodable { let values, body: [String: Value] }
        let repositories: [Remote]
        let sources: [Source]
        let bodies: [Body]
      }
      let cases = try JSONDecoder().decode(Cases.self, from: Data(contentsOf: #require(casesFile)))
      let server = try Server()
      defer { server.stop() }
      for item in cases.repositories {
        let body = try metadata(server, git: ["repository": item.remote])
        #expect(body["repository"] == item.repository, "\(item.remote)")
      }
      for item in cases.sources {
        let git = item.git
        let fields = ["commit": git.commit, "branch": git.branch, "repository": git.repository]
        let body = try metadata(
          server, git: fields.compactMapValues { $0 }, tracked: git.tracked ?? true, env: item.env)
        for key in ["commit", "branch", "repository"] where (item.options[key] ?? "").isEmpty {
          #expect(body[key] == item.expect[key], "\(key)")
        }
      }
      for item in cases.bodies {
        let body = try metadata(server, git: item.values.compactMapValues(\.text))
        #expect(body == item.body.compactMapValues(\.text).filter { $0.key != "update_id" })
      }
    }
  }

  @Suite(.serialized)
  struct RegisterReleaseCommits {
    typealias Object = [String: Any]
    private func run(_ scenario: String) throws {
      var answer = (200, #"{"commits":[]}"#)
      var response = (201, "")
      func fixture(_ number: String) throws -> (Int, String) {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
          .appendingPathComponent("Fixtures/release-commits")
        let file = try #require(
          FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix(number + "-") && $0.pathExtension == "json" })
        let parts = try String(contentsOf: file, encoding: .utf8).split(
          separator: "\n", maxSplits: 1)
        return (Int(parts[0].split(separator: " ")[1])!, String(parts[1]))
      }
      var calls = [Server.Put]()
      let server = try Server(route: { header, data in
        guard let data else { return nil }
        calls.append(.init(header: header, body: data))
        let reply =
          header.hasPrefix("GET ")
          ? answer : header.contains("Content-Encoding: gzip") ? response : (200, "")
        return reply.0 == 0 ? nil : reply
      })
      defer { server.stop() }
      let root = server.directory.appendingPathComponent("repo")
      let repo = try History(root)
      let base = try repo.git("rev-parse", "HEAD")
      var settings = [
        "SRCROOT": root.path, "DUCKPANEL_RELEASE": "app", "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_CONFIG_NOSYSTEM": "1", "DUCKPANEL_TEST_COMMIT_TIMEOUT": "20",
      ]
      var reason: String?
      var skip = false
      var partial = true
      var count = 1
      var message = "next"
      func known(_ ids: [String]) throws {
        answer.1 = String(
          decoding: try JSONSerialization.data(withJSONObject: ["commits": ids]), as: UTF8.self)
      }
      var files = ["雪.txt"]
      switch scenario {
      case "detached": try repo.git("checkout", "-q", "--detach")
      case "names":
        files += ["f\"q", "a\\b", "\\u0041", "a\tb", "a\nb"]
        for file in files { try Data().write(to: root.appendingPathComponent(file)) }
      case "fileSeparator":
        try Data().write(to: root.appendingPathComponent("a\u{1d}b"))
        reason = "git"
      case "groupSeparator":
        message = "a\u{1d}b"
        reason = "git"
      case "controls":
        message = "a" + String((1...28).map { Character(UnicodeScalar($0)!) }) + "\"\\u000a😀𝄞\\"
      case "crlf": message = "first\r\nsecond\r\n\r\n"
      case "long": message = String(repeating: "😀𝄞", count: 2002)
      case "parser":
        reason = "git"
      case "signature": try repo.git("config", "log.showSignature", "true")
      case "revision":
        files.append("HEAD")
        try Data().write(to: root.appendingPathComponent("HEAD"))
      case "special": message = repo.name
      case "git", "deadline":
        let action = scenario == "deadline" ? "sleep 3" : "exit 2"
        if scenario == "deadline" { settings["DUCKPANEL_TEST_COMMIT_TIMEOUT"] = "2" }
        let stub = server.directory.appendingPathComponent("git")
        try """
        #!/bin/bash
        [[ $* == *" log "* ]] && \(action)
        exec /usr/bin/git "$@"
        """.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        settings["PATH"] = server.directory.path + ":/usr/bin:/bin"
        reason = "git"
      case "field":
        message = "bad\u{1f}field"
        reason = "git"
      case "separator":
        message = "bad\u{1e}record"
        reason = "git"
      case "large":
        try known([base])
        var stream = ""
        for i in 0..<130 {
          let text = (0..<110).map { _ in UUID().uuidString }.joined()
          stream +=
            "commit refs/heads/feature/a\ncommitter test <test@example.com> 1700000000 +0000\ndata \(text.utf8.count)\n\(text)\n"
          if i == 0 { stream += "from \(base)\n" }
          stream += "\n"
        }
        try repo.git("fast-import", "--quiet", input: Data(stream.utf8))
        reason = "too large"
      case "merge":
        try repo.git("checkout", "-qb", "side")
        try repo.commit("side")
        try repo.git("checkout", "-q", "feature/a")
        try repo.git("commit", "--allow-empty", "-qm", "main")
        try repo.git("merge", "-q", "--no-ff", "side", "-m", "merge")
        try known([base])
        partial = false
        count = 4
      case "linear":
        try repo.commit("middle")
        let other = try repo.git("commit-tree", "HEAD^{tree}", "-m", "other")
        try known(["--bad", other, base])
        partial = false
        count = 2
      case "limit": try known(Array(repeating: "invalid", count: 20) + [base])
      case "off":
        settings["DUCKPANEL_UPLOAD_COMMITS"] = "FaLsE"
        skip = true
      case "outside":
        settings["SRCROOT"] = server.directory.path
        skip = true
      case "loose":
        let loose = root.appendingPathComponent("loose")
        try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: true)
        settings["SRCROOT"] = loose.path
        skip = true
      case "missing":
        for tool in ["curl", "mktemp", "rm", "rmdir", "wc", "tr", "plutil", "ls", "grep"] {
          let path = ["/usr/bin/", "/bin/"].map { $0 + tool }.first {
            FileManager.default.isExecutableFile(atPath: $0)
          }!
          try FileManager.default.createSymbolicLink(
            atPath: server.directory.appendingPathComponent(tool).path, withDestinationPath: path)
        }
        settings["PATH"] = server.directory.path
        skip = true
      case "10", "11":
        answer = try fixture(scenario)
        reason = "HTTP \(answer.0)"
      case "12", "13", "15":
        response = try fixture(scenario)
        reason = "HTTP \(response.0)"
      case "get500":
        answer.0 = 500
        reason = "HTTP 500"
      case "put500":
        response.0 = 500
        reason = "HTTP 500"
      case "put429":
        response.0 = 429
        reason = "HTTP 429"
      case "getTimeout", "putTimeout":
        settings["DUCKPANEL_TEST_COMMIT_TIMEOUT"] = "2"
        if scenario == "getTimeout" { answer.0 = 0 } else { response.0 = 0 }
        reason = "no answer"
      case "invalid":
        answer.1 = #"{"commits":[42]}"#
        reason = "no answer"
      case "02", "05", "07", "08", "09", "14": response = try fixture(scenario)
      default: break
      }
      try repo.commit(message)
      if scenario == "bytes" || scenario == "parser" {
        let raw: [UInt8] =
          scenario == "parser" ? [0xf4, 0x90, 0x80, 0x80] : [110, 101, 255, 120, 116]
        try Data(raw).write(to: root.appendingPathComponent(".git/raw"))
        try repo.git(
          "-c", "i18n.commitEncoding=unknown", "commit", "--amend", "-q", "-F", ".git/raw")
      }
      let head = try repo.git("rev-parse", "HEAD")
      if scenario == "head" { try known([head]) }
      if scenario == "shallow" {
        let clone = server.directory.appendingPathComponent("clone")
        try repo.git("clone", "-q", "--depth", "1", root.absoluteString, clone.path)
        settings["SRCROOT"] = clone.path
      }
      let output = try register(settings, shared: server).output
      let requests = server.queue.sync { calls }
      #expect(output.contains("release app registered"))
      #expect(output.contains("no dSYMs found"))
      #expect(!output.contains("test@example.com"))
      let warnings = output.split(separator: "\n").filter { $0.contains("commit list") }.map(
        String.init)
      #expect(
        warnings == (reason.map { ["warning: duckpanel: commit list not sent (\($0))"] } ?? []))
      let gets = requests.filter { $0.header.hasPrefix("GET ") }
      #expect(gets.count == (skip ? 0 : 1))
      if !skip {
        let query = scenario == "detached" ? "" : "?branch=feature%2Fa"
        #expect(gets.first?.header.hasPrefix("GET /v1/release-commits\(query) ") == true)
      }
      for request in requests {
        #expect(request.header.contains("Authorization: Bearer secret-token"))
      }
      let puts = requests.filter { $0.header.hasPrefix("PUT /v1/releases/app ") }
      let plain = skip || reason != nil || scenario == "head"
      let retry = response.0 != 200 && response.0 != 201
      try #require(puts.count == (retry ? 2 : 1))
      if plain {
        let last = puts.last!
        #expect(!last.header.contains("Content-Encoding"))
        let json = try #require(JSONSerialization.jsonObject(with: last.body) as? Object)
        #expect(json["commits"] == nil && json["commits_partial"] == nil)
        if !retry { return }
      }
      try #require(puts[0].header.contains("Content-Encoding: gzip"))
      let body = try unpack(puts[0].body)
      #expect(body["commits_partial"] as? Bool == partial)
      #expect(body["commit"] as? String == head)
      let list = try #require(body["commits"] as? [Object])
      try #require(list.count == count)
      let expected = try repo.git("log", "-n", "\(count)", "--format=%H").components(
        separatedBy: "\n")
      #expect(list.compactMap { $0["id"] as? String } == expected)
      let first = list[0]
      #expect(first["author"] as? Fields == ["name": repo.name, "email": "test@example.com"])
      let expectedMessage = scenario == "crlf" ? "first\r\nsecond" : String(message.prefix(4000))
      #expect(first["message"] as? String == expectedMessage)
      let paths = try #require(first["files"] as? [String])
      #expect(paths.sorted() == files.sorted())
      #expect(first["time"] as? String == "2026-12-28T10:02:11+01:00")
    }
    @Test func realFileNames() throws { try run("names") }
    @Test func fileSeparator() throws { try run("fileSeparator") }
    @Test func groupSeparator() throws { try run("groupSeparator") }
    @Test func parserRejection() throws { try run("parser") }
    @Test func signatureConfig() throws { try run("signature") }
    @Test func revisionFile() throws { try run("revision") }
    @Test func trailingCRLF() throws { try run("crlf") }
    @Test func specialStrings() throws { try run("special") }
    @Test func gitDeadline() throws { try run("deadline") }
    @Test func gitError() throws { try run("git") }
    @Test func fieldSeparator() throws { try run("field") }
    @Test func recordSeparator() throws { try run("separator") }
    @Test func get401() throws { try run("10") }
    @Test func get429() throws { try run("11") }
    @Test func get500() throws { try run("get500") }
    @Test func getTimeout() throws { try run("getTimeout") }
    @Test func put400() throws { try run("13") }
    @Test func put413() throws { try run("12") }
    @Test func put415() throws { try run("15") }
    @Test func put429() throws { try run("put429") }
    @Test func put500() throws { try run("put500") }
    @Test func putTimeout() throws { try run("putTimeout") }
    @Test func tooLarge() throws { try run("large") }
    @Test func missingGit() throws { try run("missing") }
    @Test func outsideRepository() throws { try run("outside") }
    @Test func untrackedFolder() throws { try run("loose") }
    @Test func disabled() throws { try run("off") }
    @Test func malformedAnswer() throws { try run("invalid") }
    @Test(arguments: [
      "02", "05", "07", "08", "09", "14", "linear", "merge", "shallow", "head", "controls", "long",
      "bytes", "limit", "detached",
    ])
    func success(_ scenario: String) throws { try run(scenario) }
  }
#endif
